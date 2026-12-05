import Foundation
import CoreGraphics

final class InputInjector {
    var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var currentModifiers: CGEventFlags = []
    private var lastCursorPoint: CGPoint?

    func resetState() {
        currentModifiers = []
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

    private func mapPoint(normX: Float, normY: Float) -> CGPoint {
        let clampedX = CGFloat(max(0.0, min(1.0, normX)))
        let clampedY = CGFloat(max(0.0, min(1.0, normY)))
        let bounds = CGDisplayBounds(activeDisplayID)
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
        if moved, let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            if !currentModifiers.isEmpty {
                mv.flags = currentModifiers
            }
            mv.post(tap: .cghidEventTap)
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
            let flags = payload.scrollFlags
            let scrollPhase = Int64(flags & 0xFF)
            let momentumPhase = Int64((flags >> 8) & 0xFF)
            let isPrecise = ((flags >> 16) & 0x1) != 0

            var dy = Int32(payload.deltaY.rounded())
            var dx = Int32(payload.deltaX.rounded())
            if dy == 0 && abs(payload.deltaY) > 0.05 {
                dy = payload.deltaY > 0 ? 1 : -1
            }
            if dx == 0 && abs(payload.deltaX) > 0.05 {
                dx = payload.deltaX > 0 ? 1 : -1
            }

            let hasPhase = (scrollPhase != 0 || momentumPhase != 0)
            if dy != 0 || dx != 0 || hasPhase {
                if let ev = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: isPrecise ? .pixel : .line,
                    wheelCount: 2,
                    wheel1: dy,
                    wheel2: dx,
                    wheel3: 0
                ) {
                    ev.location = pt
                    if !currentModifiers.isEmpty {
                        ev.flags = currentModifiers
                    }
                    if isPrecise {
                        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
                        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
                        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(payload.deltaY))
                        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(payload.deltaX))
                        ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
                        ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
                    }
                    ev.post(tap: .cghidEventTap)
                }
            }
        case LDMouseMove:
            if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                if !currentModifiers.isEmpty {
                    ev.flags = currentModifiers
                }
                ev.post(tap: .cghidEventTap)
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
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: button) {
            ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
            if button == .center && rawBtn > 0 {
                ev.setIntegerValueField(.mouseEventButtonNumber, value: rawBtn)
            }
            if !currentModifiers.isEmpty {
                ev.flags = currentModifiers
            }
            ev.post(tap: .cghidEventTap)
            lastCursorPoint = pt
        }
    }

    func handleKey(_ payload: LDKeyPayload) {
        let subtype = LDKeySubtype(rawValue: UInt32(payload.subtype))
        let flags = cleanFlags(payload.modifiers)
        let keyCode = CGKeyCode(payload.keyCode)

        switch subtype {
        case LDKeyDown:
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) {
                ev.flags = flags
                if payload.isRepeat != 0 {
                    ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                }
                ev.post(tap: .cghidEventTap)
            }
        case LDKeyUp:
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
        case LDKeyFlagsChanged:
            // Only physical FlagsChanged updates persistent modifier state; synthetic Cmd combos leave it intact.
            currentModifiers = flags
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
        default:
            break
        }
    }
}
