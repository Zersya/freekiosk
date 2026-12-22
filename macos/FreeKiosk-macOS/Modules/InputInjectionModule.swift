import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import React

@objc(InputInjectionModule)
class InputInjectionModule: NSObject {
  private let lock = NSLock()
  private var heldModifiers: CGEventFlags = []
  private var nextEventNumber: Int64 = 1
  private var lastTapTime: TimeInterval = 0
  private var lastTapPoint: CGPoint = .zero
  private var lastClickCount: Int64 = 0

  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  private func makeEventSource() -> CGEventSource? {
    return CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState)
  }

  private func ensureAccessibility(reject: RCTPromiseRejectBlock) -> Bool {
    if CGPreflightPostEventAccess() {
      return true
    }
    NSLog("[FreeKiosk] Input injection rejected: CGPreflightPostEventAccess=false, AXIsProcessTrusted=\(AXIsProcessTrusted())")
    reject(
      "ACCESSIBILITY_REQUIRED",
      "macOS Accessibility permission required for Remote Assist input. Open System Settings → Privacy & Security → Accessibility, enable FreeKiosk, and restart FreeKiosk.",
      nil
    )
    return false
  }

  private func nextMouseEventNumber() -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    let num = nextEventNumber
    nextEventNumber = num >= Int64.max - 1 ? 1 : num + 1
    return num
  }

  private func computeClickCount(for point: CGPoint) -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    let now = Date().timeIntervalSinceReferenceDate
    if now - lastTapTime <= 0.45 && hypot(point.x - lastTapPoint.x, point.y - lastTapPoint.y) <= 8.0 {
      lastClickCount = min(lastClickCount + 1, 3)
    } else {
      lastClickCount = 1
    }
    lastTapTime = now
    lastTapPoint = point
    return lastClickCount
  }

  private func displayPoint(xNorm: Double, yNorm: Double) -> CGPoint {
    let bounds = CGDisplayBounds(CGMainDisplayID())
    let xn = min(max(xNorm, 0.0), 1.0)
    let yn = min(max(yNorm, 0.0), 1.0)
    return CGPoint(
      x: bounds.origin.x + bounds.width * xn,
      y: bounds.origin.y + bounds.height * yn
    )
  }

  private func buttonNumber(for button: CGMouseButton) -> Int64 {
    switch button {
    case .left: return 0
    case .right: return 1
    case .center: return 2
    @unknown default: return 0
    }
  }

  private func postMouse(
    source: CGEventSource?,
    type: CGEventType,
    at point: CGPoint,
    button: CGMouseButton = .left,
    clickState: Int64? = nil,
    eventNumber: Int64? = nil,
    deltaX: Int64? = nil,
    deltaY: Int64? = nil
  ) {
    guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
      return
    }
    event.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber(for: button))
    if let clickState = clickState {
      event.setIntegerValueField(.mouseEventClickState, value: clickState)
    }
    if let eventNumber = eventNumber {
      event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
    }
    if let deltaX = deltaX {
      event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
    }
    if let deltaY = deltaY {
      event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
    }
    event.post(tap: .cghidEventTap)
  }

  @objc func tap(
    _ xNorm: Double,
    yNorm: Double,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else {
        resolve(nil)
        return
      }
      let source = self.makeEventSource()
      let point = self.displayPoint(xNorm: xNorm, yNorm: yNorm)
      let clickState = self.computeClickCount(for: point)
      let evNum = self.nextMouseEventNumber()
      self.postMouse(source: source, type: .mouseMoved, at: point)
      usleep(12_000)
      self.postMouse(source: source, type: .leftMouseDown, at: point, clickState: clickState, eventNumber: evNum)
      usleep(30_000)
      self.postMouse(source: source, type: .leftMouseUp, at: point, clickState: clickState, eventNumber: evNum)
      resolve(nil)
    }
  }

  @objc func swipe(
    _ x1: Double,
    y1: Double,
    x2: Double,
    y2: Double,
    durationMs: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    let start = displayPoint(xNorm: x1, yNorm: y1)
    let end = displayPoint(xNorm: x2, yNorm: y2)
    let clampedDuration = min(max(Int(durationMs), 50), 5000)

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else {
        resolve(nil)
        return
      }
      let source = self.makeEventSource()
      let evNum = self.nextMouseEventNumber()
      let steps = max(12, min(40, clampedDuration / 15))
      let stepSleep = UInt32((clampedDuration * 1000) / steps)
      self.postMouse(source: source, type: .mouseMoved, at: start)
      usleep(15_000)
      self.postMouse(source: source, type: .leftMouseDown, at: start, clickState: 1, eventNumber: evNum)
      usleep(25_000)
      var prev = start
      for i in 1...steps {
        let t = Double(i) / Double(steps)
        let p = CGPoint(
          x: start.x + (end.x - start.x) * t,
          y: start.y + (end.y - start.y) * t
        )
        let dx = Int64((p.x - prev.x).rounded())
        let dy = Int64((p.y - prev.y).rounded())
        self.postMouse(
          source: source,
          type: .leftMouseDragged,
          at: p,
          clickState: 1,
          eventNumber: evNum,
          deltaX: dx,
          deltaY: dy
        )
        prev = p
        usleep(stepSleep)
      }
      usleep(15_000)
      self.postMouse(source: source, type: .leftMouseUp, at: end, clickState: 1, eventNumber: evNum)
      resolve(nil)
    }
  }

  @objc func sendKey(
    _ vkCode: NSInteger,
    keyDown: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    let vk = Int(vkCode)
    let isDown = keyDown
    let source = makeEventSource()

    if let modFlag = modifierFlag(forVk: vk) {
      lock.lock()
      if isDown {
        heldModifiers.insert(modFlag)
      } else {
        heldModifiers.remove(modFlag)
      }
      let flags = heldModifiers
      lock.unlock()

      if let keyCode = vkToCGKeyCode(vk),
         let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) {
        ev.flags = flags
        ev.post(tap: .cghidEventTap)
      }
      resolve(nil)
      return
    }

    guard let keyCode = vkToCGKeyCode(vk) else {
      resolve(nil)
      return
    }

    lock.lock()
    let flags = heldModifiers
    lock.unlock()

    if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) {
      ev.flags = flags
      ev.post(tap: .cghidEventTap)
    }
    resolve(nil)
  }

  @objc func sendKeyCombo(
    _ keys: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    // Combo sequencing is handled in JS via sendKey; keep stub for native parity.
    resolve(nil)
  }

  @objc func sendText(
    _ text: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    let source = makeEventSource()
    let utf16 = Array((text as String).utf16)
    let chunkSize = 16
    var offset = 0
    while offset < utf16.count {
      let end = min(offset + chunkSize, utf16.count)
      let slice = Array(utf16[offset..<end])
      if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
         let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
        slice.withUnsafeBufferPointer { buf in
          guard let ptr = buf.baseAddress else { return }
          down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
          up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
      }
      offset = end
    }
    resolve(nil)
  }

  @objc func sendMouseClick(
    _ x: NSInteger,
    y: NSInteger,
    button: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    let point = CGPoint(x: Double(x), y: Double(y))
    let isRight = button == 1
    let mouseButton: CGMouseButton = isRight ? .right : .left
    let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
    let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else {
        resolve(nil)
        return
      }
      let source = self.makeEventSource()
      let evNum = self.nextMouseEventNumber()
      self.postMouse(source: source, type: .mouseMoved, at: point, button: mouseButton)
      usleep(12_000)
      self.postMouse(source: source, type: downType, at: point, button: mouseButton, clickState: 1, eventNumber: evNum)
      usleep(25_000)
      self.postMouse(source: source, type: upType, at: point, button: mouseButton, clickState: 1, eventNumber: evNum)
      resolve(nil)
    }
  }

  @objc func sendMouseMove(
    _ x: NSInteger,
    y: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    postMouse(source: makeEventSource(), type: .mouseMoved, at: CGPoint(x: Double(x), y: Double(y)))
    resolve(nil)
  }

  @objc func sendMouseScroll(
    _ delta: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard ensureAccessibility(reject: reject) else { return }
    if let ev = CGEvent(scrollWheelEvent2Source: makeEventSource(), units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0) {
      ev.post(tap: .cghidEventTap)
    }
    resolve(nil)
  }

  private func modifierFlag(forVk vk: Int) -> CGEventFlags? {
    switch vk {
    case 0x10: return .maskShift
    case 0x11: return .maskControl
    case 0x12: return .maskAlternate
    case 0x5B, 0x5C: return .maskCommand
    default: return nil
    }
  }

  private func vkToCGKeyCode(_ vk: Int) -> CGKeyCode? {
    switch vk {
    case 0x08: return CGKeyCode(kVK_Delete)
    case 0x09: return CGKeyCode(kVK_Tab)
    case 0x0D: return CGKeyCode(kVK_Return)
    case 0x10: return CGKeyCode(kVK_Shift)
    case 0x11: return CGKeyCode(kVK_Control)
    case 0x12: return CGKeyCode(kVK_Option)
    case 0x14: return CGKeyCode(kVK_CapsLock)
    case 0x1B: return CGKeyCode(kVK_Escape)
    case 0x20: return CGKeyCode(kVK_Space)
    case 0x21: return CGKeyCode(kVK_PageUp)
    case 0x22: return CGKeyCode(kVK_PageDown)
    case 0x23: return CGKeyCode(kVK_End)
    case 0x24: return CGKeyCode(kVK_Home)
    case 0x25: return CGKeyCode(kVK_LeftArrow)
    case 0x26: return CGKeyCode(kVK_UpArrow)
    case 0x27: return CGKeyCode(kVK_RightArrow)
    case 0x28: return CGKeyCode(kVK_DownArrow)
    case 0x2E: return CGKeyCode(kVK_ForwardDelete)
    case 0x5B: return CGKeyCode(kVK_Command)
    case 0x5C: return CGKeyCode(kVK_RightCommand)
    case 0x30: return CGKeyCode(kVK_ANSI_0)
    case 0x31: return CGKeyCode(kVK_ANSI_1)
    case 0x32: return CGKeyCode(kVK_ANSI_2)
    case 0x33: return CGKeyCode(kVK_ANSI_3)
    case 0x34: return CGKeyCode(kVK_ANSI_4)
    case 0x35: return CGKeyCode(kVK_ANSI_5)
    case 0x36: return CGKeyCode(kVK_ANSI_6)
    case 0x37: return CGKeyCode(kVK_ANSI_7)
    case 0x38: return CGKeyCode(kVK_ANSI_8)
    case 0x39: return CGKeyCode(kVK_ANSI_9)
    case 0x41: return CGKeyCode(kVK_ANSI_A)
    case 0x42: return CGKeyCode(kVK_ANSI_B)
    case 0x43: return CGKeyCode(kVK_ANSI_C)
    case 0x44: return CGKeyCode(kVK_ANSI_D)
    case 0x45: return CGKeyCode(kVK_ANSI_E)
    case 0x46: return CGKeyCode(kVK_ANSI_F)
    case 0x47: return CGKeyCode(kVK_ANSI_G)
    case 0x48: return CGKeyCode(kVK_ANSI_H)
    case 0x49: return CGKeyCode(kVK_ANSI_I)
    case 0x4A: return CGKeyCode(kVK_ANSI_J)
    case 0x4B: return CGKeyCode(kVK_ANSI_K)
    case 0x4C: return CGKeyCode(kVK_ANSI_L)
    case 0x4D: return CGKeyCode(kVK_ANSI_M)
    case 0x4E: return CGKeyCode(kVK_ANSI_N)
    case 0x4F: return CGKeyCode(kVK_ANSI_O)
    case 0x50: return CGKeyCode(kVK_ANSI_P)
    case 0x51: return CGKeyCode(kVK_ANSI_Q)
    case 0x52: return CGKeyCode(kVK_ANSI_R)
    case 0x53: return CGKeyCode(kVK_ANSI_S)
    case 0x54: return CGKeyCode(kVK_ANSI_T)
    case 0x55: return CGKeyCode(kVK_ANSI_U)
    case 0x56: return CGKeyCode(kVK_ANSI_V)
    case 0x57: return CGKeyCode(kVK_ANSI_W)
    case 0x58: return CGKeyCode(kVK_ANSI_X)
    case 0x59: return CGKeyCode(kVK_ANSI_Y)
    case 0x5A: return CGKeyCode(kVK_ANSI_Z)
    case 0x70: return CGKeyCode(kVK_F1)
    case 0x71: return CGKeyCode(kVK_F2)
    case 0x72: return CGKeyCode(kVK_F3)
    case 0x73: return CGKeyCode(kVK_F4)
    case 0x74: return CGKeyCode(kVK_F5)
    case 0x75: return CGKeyCode(kVK_F6)
    case 0x76: return CGKeyCode(kVK_F7)
    case 0x77: return CGKeyCode(kVK_F8)
    case 0x78: return CGKeyCode(kVK_F9)
    case 0x79: return CGKeyCode(kVK_F10)
    case 0x7A: return CGKeyCode(kVK_F11)
    case 0x7B: return CGKeyCode(kVK_F12)
    case 0xBA: return CGKeyCode(kVK_ANSI_Semicolon)
    case 0xBB: return CGKeyCode(kVK_ANSI_Equal)
    case 0xBC: return CGKeyCode(kVK_ANSI_Comma)
    case 0xBD: return CGKeyCode(kVK_ANSI_Minus)
    case 0xBE: return CGKeyCode(kVK_ANSI_Period)
    case 0xBF: return CGKeyCode(kVK_ANSI_Slash)
    case 0xC0: return CGKeyCode(kVK_ANSI_Grave)
    case 0xDB: return CGKeyCode(kVK_ANSI_LeftBracket)
    case 0xDC: return CGKeyCode(kVK_ANSI_Backslash)
    case 0xDD: return CGKeyCode(kVK_ANSI_RightBracket)
    case 0xDE: return CGKeyCode(kVK_ANSI_Quote)
    default: return nil
    }
  }
}
