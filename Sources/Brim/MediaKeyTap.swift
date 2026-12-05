import AppKit
import os

enum MediaKey {
    case volumeUp, volumeDown, mute, brightnessUp, brightnessDown
}

private let log = Logger(subsystem: "com.andrespaladino.brim", category: "keys")

/// Catches the volume and brightness keys (NX_SYSDEFINED events) before macOS shows its own HUD.
/// Needs Accessibility.
///
/// The tap runs on its own thread: macOS turns a tap off when its callback is late (about a second),
/// and the keys then go to the system HUD. On the main thread, any SwiftUI or CoreAudio hitch did that.
/// Unchecked Sendable: once started, its state is touched only on that thread (runLoop and thread
/// are written before start() returns).
final class MediaKeyTap: @unchecked Sendable {
    /// Called on the tap's thread, so it must answer fast and do the real work elsewhere.
    /// Returns true when Brim handles the key and macOS should not see it.
    typealias Handler = (_ key: MediaKey, _ fineStep: Bool) -> Bool

    private let handler: Handler
    // Touched only on the tap's thread once it starts.
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// Keys whose keyDown was consumed; their keyUp is consumed too.
    var consumed = Set<Int>()

    private var thread: Thread?
    private var runLoop: CFRunLoop?

    init(handler: @escaping Handler) { self.handler = handler }

    var isRunning: Bool { thread != nil }

    /// Starts the tap thread. False if the tap can't be created (Accessibility not granted).
    @discardableResult
    func start() -> Bool {
        guard thread == nil else { return true }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self, self.install() else { ready.signal(); return }
            self.runLoop = CFRunLoopGetCurrent()
            self.startWatchdog()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Brim media keys"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        // The semaphore orders the thread's writes before this read.
        guard runLoop != nil else { return false }
        self.thread = thread
        return true
    }

    /// Creates the tap and adds it to the current thread's run loop.
    private func install() -> Bool {
        let mask = CGEventMask(1 << 14) // NX_SYSDEFINED
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: mediaKeyCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log.error("Could not create the event tap (is Accessibility granted?)")
            return false
        }
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = src
        log.notice("Event tap active")
        return true
    }

    /// macOS can turn the tap off without telling the callback (sleep, a WindowServer hiccup),
    /// or drop it altogether. Checks every few seconds and brings it back.
    private func startWatchdog() {
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 5, 5, 0, 0) { [weak self] _ in
            self?.check()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
    }

    private func check() {
        guard let tap else { return }
        if !CFMachPortIsValid(tap) {
            log.notice("Event tap was dropped; creating it again")
            if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
            self.tap = nil
            self.source = nil
            consumed.removeAll()
            _ = install()
        } else if !CGEvent.tapIsEnabled(tap: tap) {
            log.notice("Event tap was off; turning it back on")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    /// Key code and down/up from an NX_SYSDEFINED event's data1, or nil for other states.
    static func decode(data1: Int) -> (code: Int, down: Bool)? {
        let code = (data1 & 0xFFFF_0000) >> 16
        let state = (data1 & 0xFF00) >> 8
        guard state == 0xA || state == 0xB else { return nil }
        return (code, state == 0xA)
    }

    /// Checks right away instead of waiting for the watchdog (after waking up).
    func ensureEnabled() {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in self?.check() }
        CFRunLoopWakeUp(runLoop)
    }

    fileprivate func reenable(after type: CGEventType) {
        log.notice("Event tap turned off by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)); turning it back on")
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    func handle(code: Int, down: Bool, fine: Bool) -> Bool {
        let key: MediaKey
        switch code {
        case 0: key = .volumeUp
        case 1: key = .volumeDown
        case 7: key = .mute
        case 2: key = .brightnessUp
        case 3: key = .brightnessDown
        default:
            log.debug("Unhandled special key: \(code)")
            return false
        }
        guard down else { return consumed.remove(code) != nil }
        let handled = handler(key, fine)
        if handled { consumed.insert(code) }
        return handled
    }
}

private func mediaKeyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let me = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        me.reenable(after: type)
        return Unmanaged.passUnretained(event)
    }
    guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(event)
    }
    guard let (code, down) = MediaKeyTap.decode(data1: ns.data1) else { return Unmanaged.passUnretained(event) }
    // Option + Shift: quarter steps, as in macOS.
    let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
    let swallow = me.handle(code: code, down: down, fine: fine)
    return swallow ? nil : Unmanaged.passUnretained(event)
}
