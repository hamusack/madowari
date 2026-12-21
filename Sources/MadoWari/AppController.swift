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
        let window: DesktopWindow
        let ticket: UInt64
        let startedAt: TimeInterval
        let resize: ResizeContext?
        var motion: DragMotion
        var latest: CGRect?
        var lastSampleAt: TimeInterval
        var mouseUpObservedAt: TimeInterval?
    }

    private struct ResizeContext {
        let monitor: UUID
        let display: Display
        let placement: SnappedFrame
        var carriedBaseline: CGRect?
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
            if let drag, !drag.motion.isMove { sample(drag) }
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
        let target = DragDecision.target(at: point, frontToBack: windows, ownPID: pid, writing: writing)
        let carried = previous.flatMap { interruptedResize($0, windows: windows, regrabbed: target?.identity) }
        guard let window = target else { return }
        let startedAt = now
        let resize = carried ?? resizeContext(for: window, ticket: ticket, startedAt: startedAt)
        drag = Drag(window: window, ticket: ticket, startedAt: startedAt, resize: resize,
                    motion: DragMotion(initial: window.frame), lastSampleAt: startedAt)
        log.write("mouse down uptime=\(time) window=\(window.identity.number) app=\(bundleID(for: window.identity)) frame=\(describe(window.frame))")
    }

    private func sample(_ drag: Drag) {
        let sampledAt = now
        guard sampledAt - drag.lastSampleAt >= 0.016 else { return }
        guard let frame = WindowServer.frame(of: drag.window.identity) else {
            cancelDrag()
            log.write("drag cancelled: captured window disappeared id=\(drag.window.identity.number)")
            return
        }
        let motion = drag.motion.observing(frame)
        if motion.didResize && !drag.motion.didResize {
            pendingSnaps.removeValue(forKey: drag.window.identity)
        }
        self.drag?.motion = motion
        self.drag?.latest = frame
        self.drag?.lastSampleAt = sampledAt
    }

    private func finish(_ drag: Drag, at point: CGPoint, option: Bool, time: TimeInterval) {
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
        WindowServer.settledFrame(of: drag.window.identity, releasedAt: releasedAt,
                                  cancellation: cancellation, ticket: drag.ticket) { [weak self] frame in
            guard let self, self.cancellation.includes(drag.ticket) else { return }
            let previous = self.settlingRelease
            self.settlingRelease = nil
            guard let frame else {
                if let previous { _ = self.interruptedResize(previous, windows: WindowServer.windows()) }
                self.log.write("release skipped: window server frame did not settle within 200 ms id=\(drag.window.identity.number)")
                return
            }
            self.applyDrop(drag, frame: frame, point: point, option: option, enabled: enabled && self.canSnap,
                           time: time, zone: dropZone)
        }
    }

    private func applyDrop(_ drag: Drag, frame: CGRect, point: CGPoint, option: Bool, enabled: Bool, time: TimeInterval,
                           zone: (display: Display, id: UUID, frame: CGRect)?) {
        let window = drag.window
        let app = bundleID(for: window.identity)
        let motion = drag.motion.observing(frame)
        log.write("mouse up uptime=\(time) app=\(app) frame=\(describe(frame)) moved=\(motion.isMove)")
        if motion.didResize || drag.resize?.carriedBaseline != nil {
            refits.remove(window.identity)
            if (drag.resize?.carriedBaseline != nil && motion.isMove)
                || !commitResize(drag, released: frame, releaseTime: time, enabled: enabled, option: option) {
                markManual(window.identity)
            }
            return
        }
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
        let originalSize = motion.didResize ? nil : (recoveredSize ?? placement?.originalSize)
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
            move(window.identity, current: frame, target: target, snap: snap, ticket: drag.ticket, app: app)
        }
    }

    private func move(_ window: DesktopWindow.Identity, current: CGRect, target: CGRect, snap: SnapTarget?,
                      ticket: UInt64, app: String) {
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
                                   regrabbed: DesktopWindow.Identity? = nil) -> ResizeContext? {
        let drag = release.drag
        let latest = windows.first { $0.identity == drag.window.identity }?.frame ?? drag.latest ?? drag.window.frame
        let motion = drag.motion.observing(latest)
        var context = drag.resize
        let committed = context.flatMap { resize in
            resize.carriedBaseline ?? resize.display.zones.first { $0.id == resize.placement.zone }?.rect
        }
        switch SplitResize.interruptedRelease(start: drag.window.frame, latest: latest,
                                              resized: motion.didResize || (context?.carriedBaseline != nil && !motion.isMove),
                                              committedZone: committed, regrabbed: regrabbed == drag.window.identity,
                                              enabled: release.enabled && canSnap, option: release.option) {
        case let .carry(baseline):
            context?.carriedBaseline = baseline
            return context
        case .manual:
            markManual(drag.window.identity)
            return nil
        case .unchanged:
            return nil
        }
    }

    private func resizeContext(for window: DesktopWindow, ticket: UInt64, startedAt: TimeInterval) -> ResizeContext? {
        if manualWindows.contains(window.identity) { return nil }
        let raw = Display.enumerate()
        let ids = catalog.displayIDs(for: raw)
        let recorded = placements.first { $0.window == window.identity }.map {
            SnappedFrame(zone: $0.zone, frame: $0.actual, originalSize: $0.originalSize)
        }
        for (index, display) in catalog.configured(raw).enumerated() {
            guard let monitor = ids[index],
                  var placement = SplitResize.snapped(window: window, zones: display.zones,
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
        guard enabled, !option, let context = drag.resize,
              let before = catalog.monitor(context.monitor), before.effective == context.display.layout,
              let next = SplitResize.adjusted(context.display.layout, area: context.display.visible,
                                              zone: context.placement.zone, initial: context.carriedBaseline ?? drag.window.frame,
                                              released: released, enabled: enabled, option: option) else { return false }
        let windows = WindowServer.windows()
        guard windows.contains(where: { $0.identity == drag.window.identity && $0.frame == released }),
              catalog.change(context.monitor, { $0.adjust(next) }) else { return false }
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
        guard canSnap, !refitBusy, drag == nil, settlingRelease == nil, !refits.jobs.isEmpty,
              NSEvent.pressedMouseButtons & 1 == 0 else { return }
        defer { logFinishedRefits() }
        let windows = onScreen ?? WindowServer.allOnScreenWindows()
        for (job, frame) in refits.published(onScreen: windows, now: now) {
            recordRefit(job, actual: frame, app: bundleID(for: job.window))
        }
        while let next = refits.next(onScreen: windows) {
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

    private func recordRefit(_ job: WindowRefit, actual: CGRect, app: String) {
        guard !manualWindows.contains(job.window) else { return }
        pendingSnaps.removeValue(forKey: job.window)
        placements.removeAll { $0.window == job.window }
        placements.append(Placement(window: job.window, bundleID: app, originalSize: job.originalSize,
                                    identity: job.monitor, zone: job.zone, actual: actual))
        if placements.count > 100 { placements.removeFirst() }
        refitTimings.complete(job.window, at: now)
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
        if drag.motion.didResize, let resize = drag.resize, let frame = drag.latest {
            var preview = resize.display
            preview.layout = SplitResize.adjusted(resize.display.layout, area: resize.display.visible,
                                                  zone: resize.placement.zone, initial: resize.carriedBaseline ?? drag.window.frame,
                                                  released: frame, enabled: true, option: false) ?? preview.layout
            overlay.show(preview, point: point)
        } else if drag.motion.isMove, let display = display(at: point) {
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
