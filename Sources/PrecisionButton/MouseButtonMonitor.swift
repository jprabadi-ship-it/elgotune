import CoreGraphics
import Foundation

final class MouseButtonMonitor: @unchecked Sendable {
    var onButton: ((ButtonSource, Bool) -> Void)?
    var onMotion: ((ButtonSource, Double, Double) -> Void)?
    /// Scaled wheel movement, so momentum can be built from what apps saw.
    var onWheel: ((Double, Double) -> Void)?
    /// A button we believe is diverted over HID++ arrived here as a plain
    /// system event, which means the device forgot the diversion.
    var onLostDiversion: (() -> Void)?
    /// A Logitech pointer moved after a pause, or while none is identified.
    var onTrackballActivity: (() -> Void)?
    var onLog: ((String) -> Void)?

    private var trackballServices: Set<UInt64> = []
    private var activityGate = TrackballActivityGate()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    /// Frames of our own windows, in CG (top-left origin) coordinates. Cached
    /// because asking the window server costs ~11 ms — far too long to spend
    /// inside an event tap callback.
    private var ownWindowFrames: [CGRect] = []
    private let lock = NSLock()
    private var capturedSources: Set<ButtonSource> = []
    private var activeSources: Set<ButtonSource> = []
    /// Buttons that only listen to particular devices, by HID service
    /// registry ID. A missing entry means any device; an empty set, none.
    private var deviceFilters: [ButtonSource: Set<UInt64>] = [:]
    private var scrollSettings = ScrollSettings()
    /// Buttons currently diverted over HID++. Seeing one of these as a native
    /// event is proof that the device dropped our setting.
    private var divertedSources: Set<ButtonSource> = []
    /// Avoids repeating the same failure every time the health check runs.
    private var didReportTapFailure = false
    /// Cached so the motion path never allocates: ButtonSource.allCases built
    /// an array for every event, and motion arrives hundreds of times a second.
    private var activeSource: ButtonSource?
    /// Only these consume pointer motion. A button mapped to a plain action has
    /// no use for it, and swallowing motion for one that never sends its
    /// release leaves the cursor stuttering until something clears the state.
    private var motionSources: Set<ButtonSource> = []
    /// When the active button was pressed, so a press whose release never
    /// arrives cannot eat motion forever.
    private var activeSince: DispatchTime?
    private static let stuckPressTimeout: Double = 5
    /// macOS disables a tap whose callback is too slow, and the events queued
    /// behind it arrive in a burst — the cursor appears to warp and catch up.
    /// Anything this slow is worth knowing about.
    private var slowCallbackReports = 0
    private static let slowCallbackThreshold: Double = 0.005

    func setOwnWindowFrames(_ frames: [CGRect]) {
        lock.lock()
        ownWindowFrames = frames
        lock.unlock()
    }

    /// Buttons whose press should take over pointer motion.
    func setMotionSources(_ sources: Set<ButtonSource>) {
        lock.lock()
        motionSources = sources
        lock.unlock()
    }

    func setDeviceFilters(_ filters: [ButtonSource: Set<UInt64>]) {
        lock.lock()
        deviceFilters = filters
        lock.unlock()
    }

    func setTrackballServices(_ ids: Set<UInt64>) {
        lock.lock()
        trackballServices = ids
        lock.unlock()
    }

    func setAwaitingTrackball(_ awaiting: Bool) {
        lock.lock()
        activityGate.awaitingDevice = awaiting
        lock.unlock()
    }

    func setDivertedSources(_ sources: Set<ButtonSource>) {
        lock.lock()
        divertedSources = sources
        lock.unlock()
    }

    func setScrollSettings(_ settings: ScrollSettings) {
        lock.lock()
        scrollSettings = settings
        lock.unlock()
    }

    /// Called periodically as well as on wake: recreates a tap that never got
    /// created, and re-enables one macOS disabled while we were not looking.
    func ensureRunning() {
        if let eventTap {
            guard !CGEvent.tapIsEnabled(tap: eventTap) else { return }
            CGEvent.tapEnable(tap: eventTap, enable: true)
            onLog?(L("イベント監視が停止していたため再開しました"))
            return
        }
        start()
    }

    func start() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            return
        }

        let types: [CGEventType] = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: mouseEventCallback,
            userInfo: context
        ) else {
            if !didReportTapFailure {
                didReportTapFailure = true
                onLog?(L("左右クリックの監視にはアクセシビリティ権限が必要です"))
            }
            return
        }
        didReportTapFailure = false

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        runLoopSource = source

        // A dedicated thread keeps input independent of the main run loop.
        // On the main loop, any hitch — SwiftUI work, a slow permission check —
        // delays every event and can make macOS disable the tap outright.
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            while !Thread.current.isCancelled {
                // A CFRunLoop driven by hand on a secondary thread drains no
                // autorelease pool of its own. Without these, everything the
                // callbacks autorelease piles up until the process exits.
                autoreleasepool {
                    CFRunLoopRunInMode(.defaultMode, 10, false)
                }
            }
        }
        thread.name = "com.elgotune.eventtap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
        onLog?(L("左右クリックの監視を開始"))
    }

    /// Buttons diverted over HID++ never reach this tap, so their press state
    /// has to be pushed in for trackball motion to be routed to them.
    func setExternallyHeld(_ source: ButtonSource, held: Bool) {
        lock.lock()
        if held { activeSources.insert(source) } else { activeSources.remove(source) }
        refreshActiveSourceLocked()
        lock.unlock()
    }

    func setCapturedSources(_ sources: Set<ButtonSource>) {
        lock.lock()
        let released = activeSources.subtracting(sources)
        activeSources.subtract(released)
        capturedSources = sources
        refreshActiveSourceLocked()
        lock.unlock()
        for source in released { onButton?(source, false) }
    }

    /// Call with the lock held.
    private func refreshActiveSourceLocked() {
        let previous = activeSource
        activeSource = ButtonSource.allCases.first { activeSources.contains($0) }
        if activeSource != previous {
            activeSince = activeSource == nil ? nil : DispatchTime.now()
        }
    }

    fileprivate func process(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            if elapsed >= Self.slowCallbackThreshold {
                lock.lock()
                let shouldReport = slowCallbackReports < 20
                slowCallbackReports += 1
                lock.unlock()
                if shouldReport {
                    onLog?(L("イベント処理に %@ ms かかりました（種類 %@）",
                             String(format: "%.1f", elapsed * 1000), String(type.rawValue)))
                }
            }
        }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == SyntheticEvent.marker {
            return Unmanaged.passUnretained(event)
        }

        let sender = PointerDevices.sender(of: event)
        lock.lock()
        let trackballWoke = trackballServices.contains(sender)
            && activityGate.shouldReport(at: Double(started) / 1_000_000_000)
        lock.unlock()
        if trackballWoke { onTrackballActivity?() }

        if type == .scrollWheel {
            lock.lock()
            let settings = scrollSettings
            let tiltDiverted = divertedSources.contains(.tiltLeft) || divertedSources.contains(.tiltRight)
            lock.unlock()
            if tiltDiverted, event.getDoubleValueField(.scrollWheelEventDeltaAxis2) != 0 {
                onLostDiversion?()
            }
            return scaleWheel(event, with: settings)
        }

        if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged {
            lock.lock()
            var active = activeSource
            // A press whose release never arrived — the device can drop one
            // when its diversion changes mid-press — would otherwise keep
            // eating motion, and the cursor jumps whenever an event slips past.
            if let since = activeSince,
               Double(DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000_000 > Self.stuckPressTimeout {
                activeSources.removeAll()
                activeSource = nil
                activeSince = nil
                active = nil
            }
            let consumesMotion = active.map { motionSources.contains($0) } ?? false
            lock.unlock()
            guard let active, consumesMotion else { return Unmanaged.passUnretained(event) }
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            onMotion?(active, dx, dy)
            return nil
        }

        let source: ButtonSource
        let pressed: Bool
        switch type {
        case .leftMouseDown:
            source = .left; pressed = true
        case .leftMouseUp:
            source = .left; pressed = false
        case .rightMouseDown:
            source = .right; pressed = true
        case .rightMouseUp:
            source = .right; pressed = false
        case .otherMouseDown, .otherMouseUp:
            // Button number 2 is the middle button; 3/4 are back/forward and
            // are handled through HID++ diversion instead.
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            lock.lock()
            let lostMiddle = button == 2 && divertedSources.contains(.middle)
            let lostSide = (button == 3 && divertedSources.contains(.back))
                || (button == 4 && divertedSources.contains(.forward))
            lock.unlock()
            if lostMiddle || lostSide { onLostDiversion?() }
            guard button == 2 else {
                return Unmanaged.passUnretained(event)
            }
            source = .middle; pressed = type == .otherMouseDown
        default:
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let isActive = activeSources.contains(source)
        // A press from another device is left alone, and so is its release:
        // the button never became active, and the release names the same sender.
        let fromAllowedDevice = deviceFilters[source].map { $0.contains(PointerDevices.sender(of: event)) } ?? true
        let shouldCapture = isActive || (capturedSources.contains(source) && fromAllowedDevice)
        let filteredOut = pressed && !isActive && capturedSources.contains(source) && !fromAllowedDevice
        lock.unlock()
        if filteredOut {
            onLog?(L("%@: 対象外のデバイス（0x%@）なので通常どおり動作", source.displayName, String(PointerDevices.sender(of: event), radix: 16)))
        }
        guard shouldCapture else { return Unmanaged.passUnretained(event) }

        // Keep left click available inside our own UI so every customization can
        // always be restored. Right-click gestures may still be tested here.
        if source == .left, isInsideOwnWindow(event.location) {
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        if pressed { activeSources.insert(source) } else { activeSources.remove(source) }
        refreshActiveSourceLocked()
        lock.unlock()
        onButton?(source, pressed)
        return nil
    }

    /// Rescales a wheel event in place. Unlike pointer motion, a scroll event
    /// carries its whole meaning in these delta fields, so editing them is
    /// enough — nothing else has to be moved.
    private func scaleWheel(_ event: CGEvent, with settings: ScrollSettings) -> Unmanaged<CGEvent>? {
        let pointY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let pointX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let fixedY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fixedX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let lineY = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
        let lineX = event.getDoubleValueField(.scrollWheelEventDeltaAxis2)

        // Line-based wheels report no point delta, so fall back for the curve.
        let distance = max(hypot(pointX, pointY), hypot(lineX, lineY) * 10)
        let gain = settings.gain(forDistance: distance)
        let signY: Double = settings.invertVertical ? -1 : 1
        let signX: Double = settings.invertHorizontal ? -1 : 1
        guard gain != 1 || signY != 1 || signX != 1 else {
            onWheel?(pointY, pointX)
            return Unmanaged.passUnretained(event)
        }

        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: pointY * gain * signY)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: pointX * gain * signX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedY * gain * signY)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixedX * gain * signX)
        event.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: lineY * gain * signY)
        event.setDoubleValueField(.scrollWheelEventDeltaAxis2, value: lineX * gain * signX)

        onWheel?(pointY * gain * signY, pointX * gain * signX)
        return Unmanaged.passUnretained(event)
    }

    private func isInsideOwnWindow(_ point: CGPoint) -> Bool {
        lock.lock()
        let frames = ownWindowFrames
        lock.unlock()
        return frames.contains { $0.contains(point) }
    }
}

private let mouseEventCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    // The pool has to be here, not just around the run loop: the loop sits
    // inside CFRunLoopRunInMode for up to ten seconds at a time, and every
    // event handled in between would accumulate.
    return autoreleasepool {
        Unmanaged<MouseButtonMonitor>.fromOpaque(userInfo).takeUnretainedValue().process(type: type, event: event)
    }
}
