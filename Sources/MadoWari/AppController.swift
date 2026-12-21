import AppKit
import LayoutCore
import MadoWariCore

private let displayCallback: CGDisplayReconfigurationCallBack = { id, flags, context in
    guard let context else { return }
    let controller = Unmanaged<AppController>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async { controller.displayReconfigured(id: id, flags: flags) }
}

@MainActor final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private struct Drag {
        var window: DesktopWindow
        let ticket: UInt64
        let startedAt: TimeInterval
        var resize: ResizeContext?
        let press: ResizePress
        var pointer: CGPoint
        let contexts: [DesktopWindow.Identity: ResizeContext]
        var travelled = false
        var lockedToHit = false
        var motion: DragMotion
        var latest: CGRect?
        var boundaryFrame: CGRect?
        var lastSampleAt: TimeInterval
        var mouseUpObservedAt: TimeInterval?
    }

    private struct ResizeContext {
        let monitor: UUID
        let display: Display
        let placement: SnappedFrame
        var carried: CarriedResize?
    }

    private struct CarriedResize {
        let window: DesktopWindow
        let baseline: CGRect
        let frame: CGRect
        let boundary: CGRect
    }

    private struct SettlingRelease {
        let drag: Drag
        let option: Bool
        let enabled: Bool
    }

    private struct Placement {
        let window: DesktopWindow.Identity
        let bundleID: String
        let originalSize: CGSize
        let identity: DisplayIdentity
        let zone: UUID
        let actual: CGRect
    }

    private struct SnapTarget {
        let display: Display
        let zone: UUID
        let originalSize: CGSize
    }

    private struct PendingSnap {
        let ticket: UInt64
        let size: SnapSizeRecovery
        let receipt: SizeWriteReceipt
    }

    private let ax = Accessibility()
    private lazy var catalog = LayoutCatalog.live()
    private lazy var settings = SettingsWindow(catalog: catalog) { [weak self] id, before, after in
        self?.refitSavedChange(id, before: before, after: after)
    }
    private let cancellation = DragCancellation()
    private let log = AppLog()
    private let overlay = ZoneOverlay()
    private var status: NSStatusItem?
    private var permissionItem: NSMenuItem?
    private var requestItem: NSMenuItem?
    private var statusDetailItem: NSMenuItem?
    private var trusted: Bool?
    private var lastFailure = false
    private var paused = false
    private var settle = DisplaySettle()
    private var settling = false
    private var monitors: [Any] = []
    private var timers: [Timer] = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var registered = false
    private var drag: Drag?
    private var placements: [Placement] = []
    private var pendingSnaps: [DesktopWindow.Identity: PendingSnap] = [:]
    private var manualWindows: Set<DesktopWindow.Identity> = []
    private var refits = OutstandingRefits()
    private var refitTimings = RefitTimings()
    private var refitBusy = false
    private var refitEpoch: UInt64 = 0
    private var settlingRelease: SettlingRelease?
    private var swapTicket: UInt64?
    private var swapDisplacement: (ticket: UInt64, group: RefitGroup, receipt: SwapDisplacementReceipt)?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var canSnap: Bool { trusted == true && !paused && !settle.isPaused(at: now) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        MainMenu.install(settings: settings)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status = item
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        updateIcon()
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, .parameters)
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, .sleep)
        observe(workspace, NSWorkspace.didWakeNotification, .wake)
        let result = CGDisplayRegisterReconfigurationCallback(displayCallback, Unmanaged.passUnretained(self).toOpaque())
        registered = result == .success
        log.write("launch displayCallback=\(result.rawValue)")
        catalog.reconcile(Display.enumerate())
        logDisplays()
        checkPermission()
        schedule(every: 3) { $0.checkPermission() }
        schedule(every: 0.06) { $0.tick() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelDrag()
        stopMonitors()
        timers.forEach { $0.invalidate() }
        for (center, token) in observers { center.removeObserver(token) }
        if registered {
            CGDisplayRemoveReconfigurationCallback(displayCallback, Unmanaged.passUnretained(self).toOpaque())
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        settings.closeDraft() ? .terminateNow : .terminateCancel
    }

    private func schedule(every seconds: TimeInterval, _ action: @escaping @MainActor @Sendable (AppController) -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ change: DisplaySettle.Change) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayChanged(change, source: name.rawValue) }
        }
        observers.append((center, token))
    }

    fileprivate func displayReconfigured(id: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        displayChanged(flags.contains(.beginConfigurationFlag) ? .configurationBegan : .configurationEnded,
                       source: "CGDisplayReconfiguration id=\(id) flags=\(flags.rawValue)")
    }

    private func displayChanged(_ change: DisplaySettle.Change, source: String) {
        settle.record(change, at: now)
        settling = true
        log.write(source)
        cancelDrag()
        dropRefits()
        updateIcon()
        if change == .wake { checkPermission() }
    }

    private func logDisplays() {
        let displays = catalog.configured(Display.enumerate())
        log.write("displays count=\(displays.count)\n" + displays.map(\.description).joined(separator: "\n"))
    }

    private func checkPermission(prompt: Bool = false) {
        ax.trust(prompt: prompt) { [weak self] allowed in
            guard let self else { return }
            if self.trusted != allowed { self.log.write("accessibility trusted=\(allowed)") }
            self.trusted = allowed
            if allowed {
                self.startMonitors()
            } else {
                self.cancelDrag()
                self.dropRefits()
                self.stopMonitors()
            }
            self.updateIcon()
            self.updatePermissionMenu()
        }
    }

    private func startMonitors() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged]
        guard let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) else {
            log.write("could not install global event monitor")
            return
        }
        monitors.append(global)
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp], handler: { [weak self] event in
            MainActor.assumeIsolated { _ = self?.cancelDrag() }
            return event
        }) {
            monitors.append(monitor)
        }
    }

    private func stopMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let previous = settlingRelease
            settlingRelease = nil
            let (ticket, writing) = cancelDrag()
            if trusted == true, let point = event.cgEvent?.location {
                begin(at: point, time: event.timestamp, ticket: ticket, writing: writing, previous: previous)
            }
        case .leftMouseDragged:
            if let point = event.cgEvent?.location {
                if let drag, drag.press.travelled(to: point) { self.drag?.travelled = true }
                drag?.pointer = point
            }
            if let drag, !drag.lockedToHit { sample(drag) }
            updateOverlay()
        case .leftMouseUp:
            guard let drag else { return }
            self.drag = nil
            overlay.hide()
            guard let point = event.cgEvent?.location else { return }
            finish(drag, at: point, option: event.modifierFlags.contains(.option), time: event.timestamp)
        case .flagsChanged:
            updateOverlay()
        default: break
        }
    }

    private func begin(at point: CGPoint, time: TimeInterval, ticket: UInt64, writing: Set<DesktopWindow.Identity>,
                       previous: SettlingRelease?) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let windows = WindowServer.windows()
        if let swapDisplacement {
            _ = recordSwapPartial(swapDisplacement.group, frame: swapDisplacement.receipt.partial, completed: [:], windows: windows)
        }
        let target = DragDecision.target(at: point, frontToBack: windows, ownPID: pid, writing: writing)
        let nearby = windows.filter {
            $0.layer == 0 && $0.identity.pid != pid && !writing.contains($0.identity)
                && ResizePress.isNearEdge($0.frame, at: point)
        }
        let carried = previous.flatMap {
            interruptedResize($0, windows: windows, regrabbed: Set(nearby.map(\.identity) + [target?.identity].compactMap { $0 }))
        }
        guard target != nil || !nearby.isEmpty else { return }
        let startedAt = now
        let raw = Display.enumerate()
        let ids = catalog.displayIDs(for: raw)
        let displays = catalog.configured(raw).enumerated().compactMap { index, display in
            ids[index].map { (id: $0, display: display) }
        }
        var contexts: [DesktopWindow.Identity: ResizeContext] = [:]
        for window in nearby + [target].compactMap({ $0 }) {
            contexts[window.identity] = resizeContext(for: window, ticket: ticket, startedAt: startedAt, displays: displays)
        }
        if let carried { contexts[carried.window] = carried.context }
        let candidates = nearby.filter { contexts[$0.identity] != nil }
        let press = ResizePress(point: point, hit: target, candidates: candidates)
        if !nearby.isEmpty {
            log.write("resize press ticket=\(ticket) point=(\(point.x),\(point.y)) hit=\(target.map { String($0.identity.number) } ?? "none") candidates=\(candidates.map { $0.identity.number })")
        }
        guard let window = target ?? candidates.first else { return }
        let resize = contexts[window.identity]
        drag = Drag(window: window, ticket: ticket, startedAt: startedAt, resize: resize, press: press, pointer: point, contexts: contexts,
                    motion: DragMotion(initial: window.frame), lastSampleAt: startedAt)
        if let target {
            if resize != nil, canSnap { ax.captureForSwap(target, startedAt: startedAt, cancellation: cancellation, ticket: ticket) }
            log.write("mouse down uptime=\(time) window=\(target.identity.number) app=\(bundleID(for: target.identity)) frame=\(describe(target.frame))")
        }
    }

    private func sample(_ drag: Drag) {
        let sampledAt = now
        guard drag.travelled, sampledAt - drag.lastSampleAt >= 0.016 else { return }
        self.drag?.lastSampleAt = sampledAt
        guard let observation = drag.press.observation(in: WindowServer.windows(), pointer: drag.pointer, travelled: true,
                                                       lockedToHit: drag.lockedToHit) else {
            self.drag?.latest = nil
            self.drag?.boundaryFrame = nil
            return
        }
        var observed = observing(drag, observation)
        observed.lastSampleAt = sampledAt
        if observation.kind == .move, !drag.lockedToHit, observed.resize != nil, canSnap {
            let current = DesktopWindow(identity: observed.window.identity, layer: observed.window.layer, frame: observation.frame)
            ax.captureForSwap(current, startedAt: sampledAt, cancellation: cancellation, ticket: observed.ticket)
        }
        if observed.motion.didResize, !drag.motion.didResize || observed.window.identity != drag.window.identity {
            pendingSnaps.removeValue(forKey: observed.window.identity)
        }
        self.drag = observed
    }

    private func observing(_ drag: Drag, _ observation: ResizePress.Observation) -> Drag {
        var next = drag
        next.window = observation.window
        next.resize = observation.kind == .manualResize ? nil : drag.contexts[observation.window.identity]
        next.motion = DragMotion(initial: observation.window.frame).observing(observation.frame)
        next.latest = observation.frame
        next.boundaryFrame = observation.boundaryFrame
        if observation.kind == .move { next.lockedToHit = true }
        return next
    }

    private func finish(_ initial: Drag, at point: CGPoint, option: Bool, time: TimeInterval) {
        var drag = initial
        drag.pointer = point
        drag.travelled = drag.press.isDrag(releasedAt: point, observedTravel: drag.travelled)
        guard drag.travelled else {
            let pending = drag.contexts.values.first { $0.carried != nil }
            if SplitResize.releaseAction(travelled: false, resized: false, carriesResize: pending != nil) == .applyCarriedResize,
               let pending, let carried = pending.carried {
                drag.window = carried.window
                drag.resize = pending
                drag.boundaryFrame = carried.boundary
                log.write("resize carried ticket=\(drag.ticket) window=\(carried.window.identity.number)")
                _ = commitResize(drag, released: carried.frame, releaseTime: time, enabled: canSnap, option: false)
            } else if !drag.press.candidates.isEmpty {
                log.write("resize skipped ticket=\(drag.ticket): pointer did not travel")
            }
            return
        }
        let releasedAt = now
        let enabled = canSnap
        let display = display(at: point)
        let zones = display?.zones ?? []
        let dropZone = display.flatMap { display in
            display.zoneIndex(at: point, in: zones).map { index in
                (display: display, id: zones[index].id, frame: zones[index].rect)
            }
        }
        settlingRelease = SettlingRelease(drag: drag, option: option, enabled: enabled)
        let released = drag
        WindowServer.settledDrag(released.press, pointer: point, lockedToHit: released.lockedToHit, releasedAt: releasedAt,
                                cancellation: cancellation, ticket: released.ticket) { [weak self] result in
            guard let self, self.cancellation.includes(released.ticket) else { return }
            self.settlingRelease = nil
            switch result {
            case let .observed(observation):
                let observed = self.observing(released, observation)
                if observation.kind == .resize {
                    self.log.write("resize chose ticket=\(released.ticket) window=\(observation.window.identity.number)")
                }
                self.applyDrop(observed, frame: observation.frame, point: point, option: option, enabled: enabled && self.canSnap,
                               time: time, zone: dropZone)
            case .noChange: self.log.write("release skipped ticket=\(released.ticket): no hit move or unambiguous pressed edge changed")
            case .disappeared: self.log.write("release skipped ticket=\(released.ticket): a tracked window disappeared")
            case .unsettled: self.log.write("release skipped ticket=\(released.ticket): frame did not settle within 200 ms")
            }
        }
    }

    private func applyDrop(_ drag: Drag, frame: CGRect, point: CGPoint, option: Bool, enabled: Bool, time: TimeInterval,
                           zone: (display: Display, id: UUID, frame: CGRect)?) {
        let window = drag.window
        let app = bundleID(for: window.identity)
        let motion = drag.motion.observing(frame)
        log.write("mouse up uptime=\(time) app=\(app) frame=\(describe(frame)) moved=\(motion.isMove)")
        let action = SplitResize.releaseAction(travelled: drag.travelled, resized: motion.didResize,
                                              carriesResize: drag.resize?.carried != nil)
        if action == .resize {
            refits.remove(window.identity)
            if !commitResize(drag, released: frame, releaseTime: time, enabled: enabled, option: option) {
                markManual(window.identity)
            }
            return
        }
        guard action == .ordinary else { return }
        let placement = placements.first { $0.window == window.identity && $0.actual == window.frame }
        let pending = pendingSnaps[window.identity]
        let acknowledgedAt = pending?.receipt.succeededAt
        let recoveredSize = pending.flatMap { previous -> CGSize? in
            guard let acknowledgedAt else { return nil }
            let writeAge = drag.startedAt - acknowledgedAt
            let immediateRegrab = (previous.ticket &+ 1) == drag.ticket && (0...FrameConvergence.timeLimit).contains(writeAge)
            return previous.size.originalSize(startingAt: window.frame.size, didResize: motion.didResize,
                                              sizeWriteSucceeded: true, immediateRegrab: immediateRegrab)
        }
        if motion.didResize || motion.isMove || (acknowledgedAt != nil && recoveredSize == nil) {
            pendingSnaps.removeValue(forKey: window.identity)
        }
        if motion.didResize || frame != window.frame || placement == nil {
            placements.removeAll { $0.window == window.identity }
        }
        let carriedSize = drag.resize.flatMap { $0.carried == nil ? nil : $0.placement.originalSize }
        let originalSize = recoveredSize ?? placement?.originalSize ?? carriedSize
        if frame != window.frame { markManual(window.identity) }
        let decision = DragDecision.release(motion: motion, frame: frame, point: point,
                                            zone: zone?.frame, originalSize: originalSize,
                                            enabled: enabled, option: option)
        switch decision {
        case .none: break
        case let .restore(target):
            move(window.identity, current: frame, target: target, snap: nil, ticket: drag.ticket, app: app)
        case let .snap(target, originalSize):
            guard let zone else { return }
            let snap = SnapTarget(display: zone.display, zone: zone.id, originalSize: originalSize)
            snapWithSwap(drag, current: frame, target: target, snap: snap, app: app, enabled: enabled, option: option)
        }
    }

    private func snapWithSwap(_ drag: Drag, current: CGRect, target: CGRect, snap: SnapTarget, app: String,
                              enabled: Bool, option: Bool) {
        let dragged = drag.window.identity
        let ticket = drag.ticket
        guard let origin = drag.resize else {
            move(dragged, current: current, target: target, snap: snap, ticket: ticket, app: app)
            return
        }
        let raw = Display.enumerate()
        let configured = catalog.configured(raw)
        let source = catalog.displayIDs(for: raw).first { $0.value == origin.monitor }.flatMap { entry in
            let display = configured[entry.key]
            return display.zones.first { $0.id == origin.placement.zone }.map {
                SwapOnSnap.Zone(id: $0.id, monitor: display.identity, frame: $0.rect)
            }
        }
        let destination = SwapOnSnap.Zone(id: snap.zone, monitor: snap.display.identity, frame: target)
        if source == nil { log.write("swap skipped ticket=\(ticket): source zone is unavailable") }
        let recorded = Dictionary(uniqueKeysWithValues: placements.filter { $0.identity == destination.monitor }.map {
            ($0.window, SnappedFrame(zone: $0.zone, frame: $0.actual, originalSize: $0.originalSize))
        })
        // The release marks A manual before snapping. The drag context retains its validated source.
        let plan = SwapOnSnap.plan(dragged: dragged, from: source, to: destination, destinationZones: snap.display.zones,
                                   frontToBack: WindowServer.windows(), recorded: recorded,
                                   manual: manualWindows.subtracting([dragged]), ownPID: ProcessInfo.processInfo.processIdentifier,
                                   enabled: enabled, option: option)
        switch plan {
        case .none:
            return
        case .snapOnly, .blocked:
            if plan == .blocked { log.write("swap blocked ticket=\(ticket): same-frame occupant group is not safe to move") }
            let changingZones = source.map { $0.id != destination.id || $0.monitor != destination.monitor } ?? false
            move(dragged, current: current, target: target, snap: snap, ticket: ticket, app: app,
                 completingSwap: changingZones)
        case let .displace(group):
            swapTicket = ticket
            let prefix = "swap ticket=\(ticket) dragged=\(dragged.number)"
            log.write("\(prefix) occupantWindows=\(group.jobs.map { $0.window.number }) target=\(describe(group.target))")
            let released = DesktopWindow(identity: dragged, layer: drag.window.layer, frame: current)
            let receipt = SwapDisplacementReceipt()
            swapDisplacement = (ticket, group, receipt)
            ax.refit(group, cancellation: cancellation, ticket: ticket, displacingFor: released,
                     displacementReceipt: receipt,
                     trace: { [log] in log.write("\(prefix) \($0)") }) { [weak self] run in
                guard let self else { return }
                let canContinue = self.swapTicket == ticket && self.canSnap && self.cancellation.includes(ticket)
                    && !run.cancelled && NSEvent.pressedMouseButtons & 1 == 0
                if self.swapTicket == ticket { self.swapTicket = nil }
                if self.swapDisplacement?.ticket == ticket { self.swapDisplacement = nil }
                let count = self.recordSwapDisplacement(group, run: run, predicted: receipt.partial)
                let completion = SwapOnSnap.completion(moved: count, requested: group.jobs.count, canContinue: canContinue,
                                                           preflight: run.swapPreflight)
                self.log.write("\(prefix) result=\(completion.rawValue) moved=\(count) requested=\(group.jobs.count)")
                guard completion.shouldSnapDragged else { return }
                self.move(dragged, current: current, target: target, snap: snap, ticket: ticket, app: app,
                          completingSwap: true)
            }
        }
    }

    private func recordSwapDisplacement(_ group: RefitGroup, run: RefitRun, predicted: CGRect?) -> Int {
        // Reuse refit result matching, without leaving swap jobs in the ordinary refit queue.
        var completedSwap = OutstandingRefits()
        completedSwap.enqueue(group.jobs)
        let windows = WindowServer.allOnScreenWindows()
        let completed = completedSwap.finish(group, completedFrames: run.completedFrames, partialFrame: nil,
                                             interrupted: run.interrupted, onScreen: windows)
        var moved = 0
        for job in group.jobs {
            guard let actual = completed[job.window], actual.origin == job.target.origin,
                  drag?.window.identity != job.window, settlingRelease?.drag.window.identity != job.window,
                  !manualWindows.contains(job.window) else { continue }
            refits.remove(job.window)
            recordRefit(job, actual: actual, app: bundleID(for: job.window), countForBatch: false)
            moved += 1
        }
        if run.interrupted,
           recordSwapPartial(group, frame: run.partialFrame, completed: completed, windows: windows)
            || recordSwapPartial(group, frame: predicted, completed: completed, windows: windows) {
            moved += 1
        }
        if moved > 0 { logFinishedRefits() }
        return moved
    }

    private func recordSwapPartial(_ group: RefitGroup, frame: CGRect?, completed: [DesktopWindow.Identity: CGRect],
                                   windows: [DesktopWindow]) -> Bool {
        guard let (job, actual) = SwapOnSnap.confirmedPartial(group, frame: frame, completed: completed, onScreen: windows),
              !manualWindows.contains(job.window), pendingSnaps[job.window] == nil else { return false }
        if !placements.contains(where: { $0.window == job.window && $0.actual == actual && $0.zone == job.zone && $0.identity == job.monitor }) {
            // Keep the confirmed frame and original size without scheduling a continuation.
            refits.remove(job.window)
            recordRefit(job, actual: actual, app: bundleID(for: job.window), countForBatch: false)
            log.write("swap recorded partial window=\(job.window.number) frame=\(describe(actual))")
        }
        return true
    }

    private func move(_ window: DesktopWindow.Identity, current: CGRect, target: CGRect, snap: SnapTarget?,
                      ticket: UInt64, app: String, completingSwap: Bool = false) {
        let operation = snap == nil ? "restore size" : "snap"
        let prefix = "\(operation) app=\(app) window=\(window.number) ticket=\(ticket)"
        log.write("\(prefix) target=\(describe(target))")
        let receipt = snap.map { _ in SizeWriteReceipt() }
        if let snap, let receipt {
            let size = SnapSizeRecovery(original: snap.originalSize, beforeWrite: current.size, requested: target.size)
            pendingSnaps[window] = PendingSnap(ticket: ticket, size: size, receipt: receipt)
            if pendingSnaps.count > 100, let oldest = pendingSnaps.min(by: { $0.value.ticket < $1.value.ticket }) {
                pendingSnaps.removeValue(forKey: oldest.key)
            }
        }
        ax.move(window, from: current, to: target, cancellation: cancellation, ticket: ticket, sizeWrite: receipt,
                completingSwap: completingSwap,
                trace: { [log] in log.write("\(prefix) \($0)") }) { [weak self] result in
            guard let self else { return }
            let pendingIsCurrent = self.pendingSnaps[window]?.ticket == ticket
            let actual: CGRect
            switch result {
            case let .success(.finished(frame, _)):
                actual = frame
                self.lastFailure = actual.origin != target.origin
                self.updateIcon()
                if pendingIsCurrent { self.pendingSnaps.removeValue(forKey: window) }
            case let .success(.cancelled(frame)):
                if pendingIsCurrent, receipt?.succeededAt == nil { self.pendingSnaps.removeValue(forKey: window) }
                guard let frame, frame != current else { return }
                actual = frame
            case .success(.skipped):
                if pendingIsCurrent { self.pendingSnaps.removeValue(forKey: window) }
                return
            case let .failure(error):
                if pendingIsCurrent { self.pendingSnaps.removeValue(forKey: window) }
                self.failed(error, app: app)
                return
            }
            if let snap, pendingIsCurrent {
                self.manualWindows.remove(window)
                self.placements.removeAll { $0.window == window }
                self.placements.append(Placement(window: window, bundleID: app,
                                                 originalSize: snap.originalSize, identity: snap.display.identity,
                                                 zone: snap.zone, actual: actual))
                if self.placements.count > 100 { self.placements.removeFirst() }
            }
        }
    }

    private func bundleID(for window: DesktopWindow.Identity) -> String {
        NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier ?? "unknown"
    }

    private func markManual(_ window: DesktopWindow.Identity) {
        manualWindows.insert(window)
        pendingSnaps.removeValue(forKey: window)
        placements.removeAll { $0.window == window }
        refits.remove(window)
        logFinishedRefits()
    }

    private func interruptedResize(_ release: SettlingRelease, windows: [DesktopWindow],
                                   regrabbed: Set<DesktopWindow.Identity> = []) -> (window: DesktopWindow.Identity, context: ResizeContext)? {
        let released = release.drag
        guard let observation = released.press.observation(in: windows, pointer: released.pointer, travelled: released.travelled,
                                                            lockedToHit: released.lockedToHit) else { return nil }
        let drag = observing(released, observation)
        var context = drag.resize
        let committed = context.flatMap { resize in
            resize.carried?.baseline ?? resize.display.zones.first { $0.id == resize.placement.zone }?.rect
        }
        switch SplitResize.interruptedRelease(start: drag.window.frame, latest: observation.frame,
                                              resized: observation.kind == .resize,
                                              committedZone: committed, regrabbed: regrabbed.contains(drag.window.identity),
                                              enabled: release.enabled && canSnap, option: release.option) {
        case let .carry(baseline):
            context?.carried = CarriedResize(window: observation.window, baseline: baseline,
                                             frame: observation.frame, boundary: observation.boundaryFrame ?? observation.frame)
            return context.map { (drag.window.identity, $0) }
        case .manual:
            markManual(drag.window.identity)
            log.write("release skipped ticket=\(drag.ticket): drag interrupted before settlement")
            return nil
        case .unchanged:
            return nil
        }
    }

    private func resizeContext(for window: DesktopWindow, ticket: UInt64, startedAt: TimeInterval,
                               displays: [(id: UUID, display: Display)]) -> ResizeContext? {
        if manualWindows.contains(window.identity) { return nil }
        let recorded = placements.first { $0.window == window.identity }.map {
            SnappedFrame(zone: $0.zone, frame: $0.actual, originalSize: $0.originalSize)
        }
        for (monitor, display) in displays {
            guard var placement = SplitResize.snapped(window: window, zones: display.zones,
                                                      recorded: recorded, excluded: false) else { continue }
            if let pending = pendingSnaps[window.identity], let ack = pending.receipt.succeededAt,
               let size = pending.size.originalSize(startingAt: window.frame.size, didResize: false,
                                                    sizeWriteSucceeded: true, immediateRegrab: (pending.ticket &+ 1) == ticket
                                                        && (0...FrameConvergence.timeLimit).contains(startedAt - ack)) {
                placement = SnappedFrame(zone: placement.zone, frame: placement.frame, originalSize: size)
            }
            return ResizeContext(monitor: monitor, display: display, placement: placement)
        }
        return nil
    }

    private func commitResize(_ drag: Drag, released: CGRect, releaseTime: TimeInterval, enabled: Bool,
                              option: Bool) -> Bool {
        func skip(_ reason: String) -> Bool {
            log.write("resize skipped ticket=\(drag.ticket) window=\(drag.window.identity.number): \(reason)")
            return false
        }
        guard enabled, !option else { return skip(option ? "Option held" : "snapping disabled") }
        guard let context = drag.resize else { return skip("no snapped edge changed") }
        guard let before = catalog.monitor(context.monitor), before.effective == context.display.layout else {
            return skip("source layout changed")
        }
        guard let next = SplitResize.adjusted(context.display.layout, area: context.display.visible,
                                              zone: context.placement.zone, initial: context.carried?.baseline ?? drag.window.frame,
                                              released: drag.boundaryFrame ?? released, enabled: enabled, option: option) else {
            return skip("no movable boundary or minimum size reached")
        }
        let windows = WindowServer.windows()
        guard windows.contains(where: { $0.identity == drag.window.identity && $0.frame == released }) else {
            return skip("window frame changed after settlement")
        }
        guard catalog.change(context.monitor, { $0.adjust(next) }) else { return skip("layout could not be saved") }
        pendingSnaps.removeValue(forKey: drag.window.identity)
        enqueueRefits(before: context.display, after: next, windows: windows,
                      resizing: drag.window, resized: context.placement, releaseTime: releaseTime)
        log.write("resize adjusted monitor=\(context.monitor) zone=\(context.placement.zone)")
        return true
    }

    private func refitSavedChange(_ id: UUID, before: MonitorLayouts, after: MonitorLayouts) {
        if before.activeLayoutID != after.activeLayoutID {
            cancelDrag()
            for job in refits.jobs where job.monitor == before.identity { refits.remove(job.window) }
            logFinishedRefits()
            return
        }
        guard canSnap, let old = before.effective,
              let updated = after.effective, old != updated else { return }
        let raw = Display.enumerate()
        guard let index = catalog.displayIDs(for: raw).first(where: { $0.value == id })?.key else { return }
        var display = raw[index]
        display.layout = old
        enqueueRefits(before: display, after: updated, windows: WindowServer.windows())
    }

    private func enqueueRefits(before: Display, after: Layout, windows: [DesktopWindow],
                               resizing: DesktopWindow? = nil, resized: SnappedFrame? = nil,
                               releaseTime: TimeInterval? = nil) {
        var recorded = Dictionary(uniqueKeysWithValues: placements.map {
            ($0.window, SnappedFrame(zone: $0.zone, frame: $0.actual, originalSize: $0.originalSize))
        })
        for job in refits.jobs where job.monitor == before.identity {
            if windows.contains(where: { $0.identity == job.window && $0.frame == job.expected }) {
                recorded[job.window] = SnappedFrame(zone: job.zone, frame: job.expected, originalSize: job.originalSize)
            }
        }
        for window in windows where recorded[window.identity] == nil {
            guard let pending = pendingSnaps[window.identity], pending.receipt.succeededAt != nil,
                  let zone = before.zones.first(where: { $0.rect == window.frame }),
                  let size = pending.size.originalSize(startingAt: window.frame.size, didResize: false,
                                                       sizeWriteSucceeded: true, immediateRegrab: false) else { continue }
            recorded[window.identity] = SnappedFrame(zone: zone.id, frame: window.frame, originalSize: size)
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let jobs = SplitResize.affected(windows: windows.filter { $0.identity.pid != pid }, before: before.zones,
                                       after: after.frames(in: before.visible), monitor: before.identity,
                                       recorded: recorded, excluded: manualWindows, resizing: resizing, resized: resized)
        refits.enqueue(jobs)
        if !jobs.isEmpty {
            refitTimings.begin(at: releaseTime ?? now, windows: Set(jobs.map(\.window)))
            log.write("refit queued count=\(jobs.count)")
            continueRefits()
        }
        logFinishedRefits()
    }

    private func dropRefits() {
        refitEpoch &+= 1
        refits.dropAll()
        logFinishedRefits()
    }

    private func logFinishedRefits() {
        for summary in refitTimings.settled(pending: Set(refits.jobs.map(\.window)), now: now) {
            log.write("refit batch completed=\(summary.completed) requested=\(summary.requested) elapsedMs=\(Int(summary.elapsed * 1000))")
        }
    }

    private func continueRefits(onScreen: [DesktopWindow]? = nil) {
        guard canSnap, !refitBusy, swapTicket == nil, drag == nil, settlingRelease == nil, !refits.jobs.isEmpty,
              NSEvent.pressedMouseButtons & 1 == 0 else { return }
        defer { logFinishedRefits() }
        let windows = onScreen ?? WindowServer.allOnScreenWindows()
        for (job, frame) in refits.published(onScreen: windows, now: now) {
            recordRefit(job, actual: frame, app: bundleID(for: job.window))
        }
        let log = self.log
        while let next = refits.next(onScreen: windows, onStale: { job, observed in
            log.write("refit dropped stale window=\(job.window.number) expected=\(describe(job.expected)) observed=\(observed.map(describe) ?? "unavailable")")
        }) {
            switch next {
            case let .ambiguous(jobs):
                log.write("refit skipped: incomplete group or different targets, windows=\(jobs.map { $0.window.number })")
            case let .group(group):
                refitBusy = true
                let epoch = refitEpoch
                let app = bundleID(for: group.jobs[0].window)
                ax.refit(group, cancellation: cancellation, ticket: cancellation.currentTicket,
                         trace: { [log] in log.write("refit app=\(app) \($0)") }) { [weak self] run in
                    guard let self else { return }
                    if self.refitEpoch == epoch {
                        for job in group.jobs where run.disappeared.contains(job.window) && self.refits.jobs.contains(job) {
                            self.refits.remove(job.window)
                        }
                    }
                    self.finishWhenPublished(group, run: run, epoch: epoch, app: app, startedAt: self.now)
                }
                return
            }
        }
    }

    private func finishWhenPublished(_ group: RefitGroup, run: RefitRun, epoch: UInt64, app: String,
                                     startedAt: TimeInterval) {
        guard refitEpoch == epoch else {
            refitBusy = false
            continueRefits()
            return
        }
        let windows = WindowServer.allOnScreenWindows()
        let elapsed = now - startedAt
        if refits.jobs.contains(where: { group.jobs.contains($0) }),
           !RefitPublication.isReady(group, completed: run.completedFrames, partial: run.partialFrame,
                                     onScreen: windows, elapsed: elapsed) {
            let delay = min(RefitPublication.interval, RefitPublication.limit - elapsed)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.finishWhenPublished(group, run: run, epoch: epoch, app: app, startedAt: startedAt)
            }
            return
        }

        if run.countMismatch && refits.deferMismatchedCount(group, now: now) {
            log.write("refit deferred: waiting for interrupted writes to appear in WindowServer")
            if refits.jobs.allSatisfy({ group.identities.contains($0.window) }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + RefitPublication.interval) { [weak self] in
                    self?.refitBusy = false
                    self?.continueRefits()
                }
                return
            }
        } else {
            let completed = refits.finish(group, completedFrames: run.completedFrames, partialFrame: run.partialFrame,
                                          interrupted: run.interrupted, onScreen: windows, now: now)
            for job in group.jobs {
                if let actual = completed[job.window] { recordRefit(job, actual: actual, app: app) }
            }
            if run.failed || !run.completedFrames.isEmpty {
                lastFailure = run.failed
                updateIcon()
            }
        }
        refitBusy = false
        logFinishedRefits()
        continueRefits(onScreen: windows)
    }

    private func recordRefit(_ job: WindowRefit, actual: CGRect, app: String, countForBatch: Bool = true) {
        guard !manualWindows.contains(job.window) else { return }
        pendingSnaps.removeValue(forKey: job.window)
        placements.removeAll { $0.window == job.window }
        placements.append(Placement(window: job.window, bundleID: app, originalSize: job.originalSize,
                                    identity: job.monitor, zone: job.zone, actual: actual))
        if placements.count > 100 { placements.removeFirst() }
        if countForBatch { refitTimings.complete(job.window, at: now) }
    }

    private func failed(_ error: Error, app: String = "unknown") {
        guard !(error is CancellationError) else { return }
        log.write("accessibility failure app=\(app) error=\(error)")
        lastFailure = true
        updateIcon()
        checkPermission()
    }

    @discardableResult
    private func cancelDrag() -> (ticket: UInt64, writing: Set<DesktopWindow.Identity>) {
        let press = cancellation.advance()
        swapTicket = nil
        if let drag, drag.travelled, !drag.press.candidates.isEmpty {
            log.write("resize skipped ticket=\(drag.ticket): gesture cancelled")
        }
        if let drag, let frame = drag.latest, frame != drag.window.frame { markManual(drag.window.identity) }
        drag = nil
        if let settlingRelease { _ = interruptedResize(settlingRelease, windows: WindowServer.windows()) }
        settlingRelease = nil
        overlay.hide()
        return press
    }

    private func display(at point: CGPoint) -> Display? {
        catalog.configured(Display.enumerate()).first { $0.frame.contains(point) }
    }

    private func currentPoint() -> CGPoint? {
        guard let height = NSScreen.screens.first?.frame.height else { return nil }
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: height - point.y)
    }

    private func updateOverlay() {
        guard canSnap, let drag, !NSEvent.modifierFlags.contains(.option), let point = currentPoint() else {
            overlay.hide()
            return
        }
        if drag.motion.didResize, let resize = drag.resize, let frame = drag.boundaryFrame {
            var preview = resize.display
            preview.layout = SplitResize.adjusted(resize.display.layout, area: resize.display.visible,
                                                  zone: resize.placement.zone, initial: resize.carried?.baseline ?? drag.window.frame,
                                                  released: frame, enabled: true, option: false) ?? preview.layout
            overlay.show(preview, point: point)
        } else if drag.motion.isMove, drag.latest != nil, let display = display(at: point) {
            overlay.show(display, point: point)
        } else {
            overlay.hide()
        }
    }

    private func tick() {
        if settling && !settle.isPaused(at: now) {
            settling = false
            log.write("display configuration settled")
            catalog.reconcile(Display.enumerate())
            logDisplays()
            let displays = catalog.configured(Display.enumerate())
            for placement in placements {
                let identity = placement.identity
                let exact = displays.filter { identity.uuid != nil && $0.identity.uuid == identity.uuid }
                let hardware = displays.filter {
                    identity.serial != 0 && $0.identity.serial == identity.serial
                        && $0.identity.vendor == identity.vendor && $0.identity.product == identity.product
                }
                let named = displays.filter {
                    $0.identity.name == identity.name && $0.identity.width == identity.width
                        && $0.identity.height == identity.height
                }
                let matches = exact.isEmpty ? (hardware.isEmpty ? named : hardware) : exact
                let zone = matches.count == 1 ? matches[0].zones.first { $0.id == placement.zone } : nil
                log.write("restore candidate app=\(placement.bundleID) display=\(identity.description) previous=\(describe(placement.actual)) target=\(zone.map { describe($0.rect) } ?? "unavailable")")
            }
            updateIcon()
        }
        if let drag {
            if NSEvent.pressedMouseButtons & 1 == 0 {
                // Allow the global monitor to deliver the event before treating it as missing.
                overlay.hide()
                if let observed = drag.mouseUpObservedAt {
                    if now - observed >= 0.2 { cancelDrag() }
                } else {
                    self.drag?.mouseUpObservedAt = now
                }
                return
            }
            self.drag?.mouseUpObservedAt = nil
            sample(drag)
            updateOverlay()
        } else {
            continueRefits()
        }
    }

    private func updateIcon() {
        status?.button?.title = MenuBarIndicator.resolve(permission: trusted, failed: lastFailure, paused: paused).rawValue
        status?.button?.toolTip = (["MadoWari", permissionTitle] + statusDetails).joined(separator: " · ")
        statusDetailItem?.title = statusDetails.joined(separator: " · ")
        statusDetailItem?.isHidden = statusDetails.isEmpty
    }

    private var statusDetails: [String] {
        var details: [String] = []
        if paused { details.append("スナップを一時停止中") }
        if settling { details.append("画面構成の変更を待機中") }
        if lastFailure { details.append("直近の操作で問題が発生しました") }
        return details
    }

    private var permissionTitle: String {
        let state = trusted.map { $0 ? "許可済み" : "未許可" } ?? "確認中"
        return "アクセシビリティ権限（\(state)）"
    }

    private func updatePermissionMenu() {
        permissionItem?.title = permissionTitle
        requestItem?.isHidden = trusted == true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        permissionItem = menu.addItem(withTitle: permissionTitle, action: nil, keyEquivalent: "")
        requestItem = menu.addItem(withTitle: "アクセシビリティ権限をリクエスト",
                                   action: #selector(requestPermission), keyEquivalent: "")
        requestItem?.target = self
        updatePermissionMenu()
        statusDetailItem = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        updateIcon()
        if let message = catalog.saveError ?? catalog.message {
            menu.addItem(withTitle: message, action: nil, keyEquivalent: "")
        }
        add("分割を設定…", #selector(openSettings), to: menu)
        menu.addItem(.separator())
        let raw = Display.enumerate()
        catalog.reconcile(raw)
        let ids = catalog.displayIDs(for: raw)
        for (index, display) in catalog.configured(raw).enumerated() {
            let id = display.identity
            let entry = menu.addItem(withTitle: "\(id.name)（\(id.width)×\(id.height)、\(display.zones.count)区画）",
                                     action: nil, keyEquivalent: "")
            let layouts = NSMenu()
            layouts.autoenablesItems = false
            entry.submenu = layouts
            guard let key = ids[index], let monitor = catalog.monitor(key) else {
                let fallback = layouts.addItem(withTitle: "画面を識別できないため標準の分割を使用中",
                                               action: nil, keyEquivalent: "")
                fallback.isEnabled = false
                continue
            }
            for layout in monitor.layouts {
                let item = layouts.addItem(withTitle: layout.name, action: #selector(selectLayout(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [key, layout.id]
                item.state = layout.id == monitor.activeLayoutID ? .on : .off
            }
            layouts.addItem(.separator())
            let reset = layouts.addItem(withTitle: "比率を元に戻す", action: #selector(resetRatios(_:)), keyEquivalent: "")
            reset.target = self
            reset.representedObject = key
            reset.isEnabled = monitor.adjusted != nil
        }
        let competitors = ["OnScreen Control", "Magnet", "Rectangle"]
        let running = NSWorkspace.shared.runningApplications
        let active = competitors.filter { name in
            running.contains { app in
                app.localizedName?.caseInsensitiveCompare(name) == .orderedSame
                    || (name == "Magnet" && app.bundleIdentifier == "com.crowdcafe.windowmagnet")
                    || (name == "Rectangle" && app.bundleIdentifier == "com.knollsoft.Rectangle")
            }
        }
        if !active.isEmpty {
            menu.addItem(withTitle: "競合の可能性（\(active.joined(separator: "、"))が起動中）",
                         action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        add(paused ? "スナップを再開" : "スナップを一時停止", #selector(togglePause), to: menu)
        add("ログフォルダを開く", #selector(openLogs), to: menu)
        add("終了", #selector(quit), to: menu)
    }

    private func add(_ title: String, _ action: Selector, to menu: NSMenu) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    @objc private func requestPermission() { checkPermission(prompt: true) }
    @objc private func openSettings() {
        cancelDrag()
        catalog.reconcile(Display.enumerate())
        settings.show()
    }
    @objc private func selectLayout(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [UUID], ids.count == 2 else { return }
        cancelDrag()
        if let identity = catalog.monitor(ids[0])?.identity {
            for job in refits.jobs where job.monitor == identity { refits.remove(job.window) }
            logFinishedRefits()
        }
        catalog.change(ids[0]) { $0.activate(ids[1]) }
    }
    @objc private func resetRatios(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        cancelDrag()
        guard let before = catalog.monitor(id), before.adjusted != nil,
              catalog.change(id, { $0.resetRatios() }), let after = catalog.monitor(id) else { return }
        refitSavedChange(id, before: before, after: after)
    }
    @objc private func togglePause() {
        paused.toggle()
        cancelDrag()
        if paused { dropRefits() }
        log.write("manual pause=\(paused)")
        updateIcon()
    }
    @objc private func openLogs() { NSWorkspace.shared.open(log.folder) }
    @objc private func quit() { NSApp.terminate(nil) }
}
