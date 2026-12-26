import Foundation
import CoreGraphics

final class InputInjector {
    private var _activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    var activeDisplayID: CGDirectDisplayID {
        get {
            boundsLock.lock()
            let v = _activeDisplayID
            boundsLock.unlock()
            return v
        }
        set {
            boundsLock.lock()
            let changed = (_activeDisplayID != newValue)
            _activeDisplayID = newValue
            boundsLock.unlock()
            if changed {
                refreshDisplayBounds()
            }
        }
    }
    var dryRun: Bool = false
    private(set) var currentModifiers: CGEventFlags = []
    private var lastCursorPoint: CGPoint?
    private let eventSource = CGEventSource(stateID: .privateState)
    private var pressedModifierKeyCodes: Set<CGKeyCode> = []
    private var cachedDisplayBounds: CGRect = .zero
    private let boundsLock = NSLock()
    private var lastStickyCheckAtNs: UInt64 = 0
    private var reconfigRegistered = false

    init() {
        refreshDisplayBounds()
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, refcon) == .success {
            reconfigRegistered = true
        }
    }

    deinit {
        if reconfigRegistered {
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, refcon)
        }
    }

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo = userInfo else { return }
        if flags.contains(.beginConfigurationFlag) { return }
        let injector = Unmanaged<InputInjector>.fromOpaque(userInfo).takeUnretainedValue()
        injector.refreshDisplayBounds()
    }

    func refreshDisplayBounds() {
        var bounds = CGDisplayBounds(activeDisplayID)
        if bounds.size.width < 100 || bounds.size.height < 100 {
            bounds = CGDisplayBounds(CGMainDisplayID())
        }
        boundsLock.lock()
        cachedDisplayBounds = bounds
        boundsLock.unlock()
    }

    func resetState() {
        releaseAllModifiers()
        lastCursorPoint = nil
    }

    private let allowedModifierMask: UInt64 = (
        CGEventFlags.maskAlphaShift.rawValue |
        CGEventFlags.maskShift.rawValue |
        CGEventFlags.maskControl.rawValue |
        CGEventFlags.maskAlternate.rawValue |
        CGEventFlags.maskCommand.rawValue |
        CGEventFlags.maskSecondaryFn.rawValue
    )

    private func cleanFlags(_ raw: UInt64) -> CGEventFlags {
        CGEventFlags(rawValue: raw & allowedModifierMask)
    }

    private func modifierFlag(for keyCode: CGKeyCode) -> CGEventFlags? {
        switch keyCode {
        case 55, 54: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        case 57: return .maskAlphaShift
        default: return nil
        }
    }

    private func postFlagsChanged(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            ev.type = .flagsChanged
            ev.flags = flags
            if !dryRun {
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func clearStuckSystemModifiers(_ sysFlags: CGEventFlags) {
        if sysFlags.contains(.maskCommand) {
            postFlagsChanged(keyCode: 55, flags: [])
            postFlagsChanged(keyCode: 54, flags: [])
        }
        if sysFlags.contains(.maskShift) {
            postFlagsChanged(keyCode: 56, flags: [])
            postFlagsChanged(keyCode: 60, flags: [])
        }
        if sysFlags.contains(.maskAlternate) {
            postFlagsChanged(keyCode: 58, flags: [])
            postFlagsChanged(keyCode: 61, flags: [])
        }
        if sysFlags.contains(.maskControl) {
            postFlagsChanged(keyCode: 59, flags: [])
            postFlagsChanged(keyCode: 62, flags: [])
        }
    }

    func releaseAllModifiers() {
        let codes = pressedModifierKeyCodes
        pressedModifierKeyCodes.removeAll()
        currentModifiers = []
        for kc in codes {
            postFlagsChanged(keyCode: kc, flags: [])
        }
        let sysFlags = CGEventSource.flagsState(.combinedSessionState)
        let stickyMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        if !sysFlags.intersection(stickyMask).isEmpty {
            clearStuckSystemModifiers(sysFlags)
        }
    }

    private func mapPoint(normX: Float, normY: Float) -> CGPoint {
        let clampedX = CGFloat(max(0.0, min(1.0, normX)))
        let clampedY = CGFloat(max(0.0, min(1.0, normY)))
        boundsLock.lock()
        var bounds = cachedDisplayBounds
        boundsLock.unlock()
        if bounds.size.width < 100 || bounds.size.height < 100 {
            refreshDisplayBounds()
            boundsLock.lock()
            bounds = cachedDisplayBounds
            boundsLock.unlock()
        }
        let x = bounds.origin.x + clampedX * max(1.0, bounds.size.width - 1.0)
        let y = bounds.origin.y + clampedY * max(1.0, bounds.size.height - 1.0)
        return CGPoint(x: x, y: y)
    }

    private func syncCursorIfNeeded(_ pt: CGPoint) {
        let moved: Bool
        if let prev = lastCursorPoint {
            moved = hypot(prev.x - pt.x, prev.y - pt.y) > 1.0
        } else {
            moved = true
        }
        if moved, let mv = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            mv.flags = currentModifiers
            if !dryRun {
                mv.post(tap: .cghidEventTap)
            }
            lastCursorPoint = pt
        }
    }

    func handleMouse(_ payload: LDMousePayload) {
        let pt = mapPoint(normX: payload.normX, normY: payload.normY)
        let subtype = LDMouseSubtype(rawValue: UInt32(payload.subtype))
        let clicks = Int64(max(1, Int(payload.clickCount)))

        switch subtype {
        case LDMouseScroll:
            syncCursorIfNeeded(pt)
            if currentModifiers.isEmpty {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= lastStickyCheckAtNs && (nowNs - lastStickyCheckAtNs) >= 200_000_000 {
                    lastStickyCheckAtNs = nowNs
                    let sysFlags = CGEventSource.flagsState(.combinedSessionState)
                    let stickyMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
                    if !sysFlags.intersection(stickyMask).isEmpty {
                        clearStuckSystemModifiers(sysFlags)
                    }
                }
            }
            let isPrecise = ((payload.scrollFlags >> 16) & 0x1) != 0

            guard payload.deltaX.isFinite && payload.deltaY.isFinite else { break }
            let clampedY = max(-10000.0, min(10000.0, payload.deltaY))
            let clampedX = max(-10000.0, min(10000.0, payload.deltaX))
            var dy = Int32(clampedY.rounded())
            var dx = Int32(clampedX.rounded())
            if dy == 0 && abs(clampedY) > 0.05 {
                dy = clampedY > 0 ? 1 : -1
            }
            if dx == 0 && abs(clampedX) > 0.05 {
                dx = clampedX > 0 ? 1 : -1
            }

            // Never inject zero-delta phase-only packets or synthetic gesture phases without HID gesture IDs;
            // CoreGraphics CGEvent(scrollWheelEvent2Source:units:.pixel) handles smooth scrolling cleanly.
            guard dy != 0 || dx != 0 else { break }
            _ = isPrecise
            if let ev = CGEvent(
                scrollWheelEvent2Source: eventSource,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                ev.location = pt
                ev.flags = currentModifiers
                ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
                ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
                if !dryRun {
                    ev.post(tap: .cghidEventTap)
                }
            }
        case LDMouseMove:
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                ev.flags = currentModifiers
                if !dryRun {
                    ev.post(tap: .cghidEventTap)
                }
                lastCursorPoint = pt
            }
        case LDMouseLeftDown:
            syncCursorIfNeeded(pt)
            postMouse(.leftMouseDown, button: .left, pt: pt, clickCount: clicks)
        case LDMouseLeftUp:
            postMouse(.leftMouseUp, button: .left, pt: pt, clickCount: clicks)
        case LDMouseRightDown:
            syncCursorIfNeeded(pt)
            postMouse(.rightMouseDown, button: .right, pt: pt, clickCount: clicks)
        case LDMouseRightUp:
            postMouse(.rightMouseUp, button: .right, pt: pt, clickCount: clicks)
        case LDMouseOtherDown:
            syncCursorIfNeeded(pt)
            postMouse(.otherMouseDown, button: .center, pt: pt, clickCount: clicks, rawBtn: Int64(payload.buttonNumber))
        case LDMouseOtherUp:
            postMouse(.otherMouseUp, button: .center, pt: pt, clickCount: clicks, rawBtn: Int64(payload.buttonNumber))
        case LDMouseLeftDrag:
            postMouse(.leftMouseDragged, button: .left, pt: pt, clickCount: clicks)
        case LDMouseRightDrag:
            postMouse(.rightMouseDragged, button: .right, pt: pt, clickCount: clicks)
        case LDMouseOtherDrag:
            postMouse(.otherMouseDragged, button: .center, pt: pt, clickCount: clicks, rawBtn: Int64(payload.buttonNumber))
        default:
            break
        }
    }

    private func postMouse(_ type: CGEventType, button: CGMouseButton, pt: CGPoint, clickCount: Int64 = 1, rawBtn: Int64 = 0) {
        if (type == .leftMouseDown || type == .rightMouseDown) && currentModifiers.isEmpty {
            let sysFlags = CGEventSource.flagsState(.combinedSessionState)
            let stickyMask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
            if !sysFlags.intersection(stickyMask).isEmpty {
                clearStuckSystemModifiers(sysFlags)
            }
        }
        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pt, mouseButton: button) {
            ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
            if button == .center && rawBtn > 0 {
                ev.setIntegerValueField(.mouseEventButtonNumber, value: rawBtn)
            }
            ev.flags = currentModifiers
            if !dryRun {
                ev.post(tap: .cghidEventTap)
            }
            lastCursorPoint = pt
        }
    }

    func handleKey(_ payload: LDKeyPayload) {
        let subtype = LDKeySubtype(rawValue: UInt32(payload.subtype))
        let flags = cleanFlags(payload.modifiers)
        let keyCode = CGKeyCode(payload.keyCode)

        switch subtype {
        case LDKeyDown:
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true) {
                ev.flags = flags
                if payload.isRepeat != 0 {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                }
                if !dryRun {
                    ev.post(tap: .cghidEventTap)
                }
            }
        case LDKeyUp:
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
                ev.flags = flags
                if !dryRun {
                    ev.post(tap: .cghidEventTap)
                }
            }
        case LDKeyFlagsChanged:
            if flags.isEmpty {
                let alreadyReleased = pressedModifierKeyCodes.contains(keyCode)
                releaseAllModifiers()
                if keyCode != 0 && !alreadyReleased {
                    postFlagsChanged(keyCode: keyCode, flags: [])
                }
            } else {
                let dropped = currentModifiers.subtracting(flags)
                currentModifiers = flags
                var postedDroppedKey = false
                for kc in Array(pressedModifierKeyCodes) {
                    if let bit = modifierFlag(for: kc), dropped.contains(bit) {
                        pressedModifierKeyCodes.remove(kc)
                        postFlagsChanged(keyCode: kc, flags: flags)
                        if kc == keyCode {
                            postedDroppedKey = true
                        }
                    }
                }
                if keyCode != 0 {
                    if let bit = modifierFlag(for: keyCode) {
                        if flags.contains(bit) {
                            pressedModifierKeyCodes.insert(keyCode)
                        } else {
                            pressedModifierKeyCodes.remove(keyCode)
                        }
                    }
                    if !postedDroppedKey {
                        postFlagsChanged(keyCode: keyCode, flags: flags)
                    }
                }
            }
        default:
            break
        }
    }
}
