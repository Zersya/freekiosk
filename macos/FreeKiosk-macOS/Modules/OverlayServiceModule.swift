import AppKit
import Foundation
import React

@objc(OverlayServiceModule)
class OverlayServiceModule: RCTEventEmitter {
  private var panel: NSPanel?
  private var hasListeners = false

  private var tapCount: Int = 5
  private var tapTimeoutMs: Int = 1500
  private var returnMode: String = "tap_anywhere"
  private var buttonPosition: String = "bottom-right"
  private var buttonOpacity: Double = 0.9
  private var statusBarEnabled: Bool = false
  private var backButtonMode: String = "test"

  private var currentTapCount: Int = 0
  private var lastTapDate: Date = .distantPast

  @objc override static func requiresMainQueueSetup() -> Bool {
    return true
  }

  override func supportedEvents() -> [String]! {
    return ["navigateToPin", "onAppReturned", "screensaverActivity"]
  }

  override func startObserving() {
    hasListeners = true
  }

  override func stopObserving() {
    hasListeners = false
  }

  private func frameForPosition(size: NSSize) -> NSRect {
    let screenFrame = NSScreen.main?.visibleFrame ?? NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    let inset: CGFloat = 20
    let x: CGFloat
    let y: CGFloat
    switch buttonPosition {
    case "top-left":
      x = screenFrame.minX + inset
      y = screenFrame.maxY - size.height - inset
    case "top-right":
      x = screenFrame.maxX - size.width - inset
      y = screenFrame.maxY - size.height - inset
    case "bottom-left":
      x = screenFrame.minX + inset
      y = screenFrame.minY + inset
    default: // bottom-right
      x = screenFrame.maxX - size.width - inset
      y = screenFrame.minY + inset
    }
    return NSRect(x: x, y: y, width: size.width, height: size.height)
  }

  private func buildPanelOnMain() {
    hidePanelOnMain()

    let isHiddenMode = buttonOpacity <= 0.01
    let size = isHiddenMode ? NSSize(width: 56, height: 56) : NSSize(width: 140, height: 38)
    let rect = frameForPosition(size: size)

    let p = NSPanel(
      contentRect: rect,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    p.level = .statusBar
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = !isHiddenMode
    p.hidesOnDeactivate = false
    p.isMovableByWindowBackground = true

    let container = NSView(frame: NSRect(origin: .zero, size: size))
    container.wantsLayer = true

    if isHiddenMode {
      container.layer?.backgroundColor = NSColor.clear.cgColor
      let btn = NSButton(frame: NSRect(origin: .zero, size: size))
      btn.title = ""
      btn.isBordered = false
      btn.isTransparent = true
      btn.target = self
      btn.action = #selector(handleSettingsTap)
      container.addSubview(btn)
    } else {
      container.layer?.backgroundColor = NSColor(white: 0.1, alpha: CGFloat(min(max(buttonOpacity, 0.25), 0.96))).cgColor
      container.layer?.cornerRadius = size.height / 2
      container.layer?.borderWidth = 1
      container.layer?.borderColor = NSColor(white: 1.0, alpha: 0.18).cgColor

      let kioskBtn = NSButton(frame: NSRect(x: 8, y: 4, width: 92, height: size.height - 8))
      kioskBtn.title = "⊞ Kiosk"
      kioskBtn.isBordered = false
      kioskBtn.contentTintColor = .white
      kioskBtn.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
      kioskBtn.target = self
      kioskBtn.action = #selector(handleReturnToGrid)
      container.addSubview(kioskBtn)

      let divider = NSView(frame: NSRect(x: 100, y: 9, width: 1, height: size.height - 18))
      divider.wantsLayer = true
      divider.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.22).cgColor
      container.addSubview(divider)

      let gearBtn = NSButton(frame: NSRect(x: 103, y: 4, width: 32, height: size.height - 8))
      gearBtn.title = "⚙"
      gearBtn.isBordered = false
      gearBtn.contentTintColor = NSColor(white: 0.92, alpha: 1.0)
      gearBtn.font = NSFont.systemFont(ofSize: 14, weight: .medium)
      gearBtn.target = self
      gearBtn.action = #selector(handleSettingsTap)
      gearBtn.toolTip = "Click \(tapCount)x quickly for Settings PIN"
      container.addSubview(gearBtn)
    }

    p.contentView = container
    p.orderFrontRegardless()
    self.panel = p
  }

  private func hidePanelOnMain() {
    panel?.orderOut(nil)
    panel = nil
  }

  private func bringFreeKioskForward() {
    KioskModule.shared?.setExternalAppActive(nil)
    NSApp.activate(ignoringOtherApps: true)
    if let win = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) })
      ?? NSApp.windows.first(where: { !($0 is NSPanel) }) {
      win.makeKeyAndOrderFront(nil)
    }
  }

  @objc private func handleReturnToGrid() {
    if hasListeners {
      sendEvent(withName: "screensaverActivity", body: [:])
    }
    KioskModule.shared?.setBlockAutoRelaunchSync(true)
    hidePanelOnMain()
    bringFreeKioskForward()
    if hasListeners {
      sendEvent(withName: "onAppReturned", body: ["voluntary": true])
    }
  }

  @objc private func handleSettingsTap() {
    if hasListeners {
      sendEvent(withName: "screensaverActivity", body: [:])
    }
    let now = Date()
    let elapsedMs = now.timeIntervalSince(lastTapDate) * 1000.0
    if elapsedMs > Double(max(tapTimeoutMs, 500)) {
      currentTapCount = 1
    } else {
      currentTapCount += 1
    }
    lastTapDate = now

    if currentTapCount >= max(tapCount, 1) {
      currentTapCount = 0
      KioskModule.shared?.setBlockAutoRelaunchSync(true)
      hidePanelOnMain()
      bringFreeKioskForward()
      if hasListeners {
        sendEvent(withName: "navigateToPin", body: [:])
      }
    }
  }

  // MARK: - Exported RN Methods

  @objc func startOverlayService(
    _ tapCount: NSInteger,
    tapTimeout: NSInteger,
    returnMode: NSString,
    buttonPosition: NSString,
    lockedPackage: NSString?,
    autoRelaunch: Bool,
    nfcEnabled: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    self.tapCount = max(Int(tapCount), 1)
    self.tapTimeoutMs = max(Int(tapTimeout), 500)
    self.returnMode = returnMode as String
    self.buttonPosition = buttonPosition as String
    self.currentTapCount = 0
    if let pkg = lockedPackage as String?, !pkg.isEmpty {
      KioskModule.shared?.addAllowedBundleId(pkg)
    }

    DispatchQueue.main.async { [weak self] in
      self?.buildPanelOnMain()
      resolve(true)
    }
  }

  @objc func stopOverlayService(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    DispatchQueue.main.async { [weak self] in
      self?.hidePanelOnMain()
      resolve(true)
    }
  }

  @objc func updateInactivityConfig(
    _ delayMs: Double,
    enabled: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(true)
  }

  @objc func setButtonOpacity(
    _ opacity: Double,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    buttonOpacity = min(max(opacity, 0.0), 1.0)
    DispatchQueue.main.async { [weak self] in
      if self?.panel != nil {
        self?.buildPanelOnMain()
      }
      resolve(true)
    }
  }

  @objc func getButtonOpacity(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(buttonOpacity)
  }

  @objc func setStatusBarEnabled(
    _ enabled: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    statusBarEnabled = enabled
    resolve(true)
  }

  @objc func getStatusBarEnabled(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(statusBarEnabled)
  }

  @objc func setTestMode(
    _ enabled: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(true)
  }

  @objc func setBackButtonMode(
    _ mode: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    backButtonMode = mode as String
    resolve(true)
  }
}
