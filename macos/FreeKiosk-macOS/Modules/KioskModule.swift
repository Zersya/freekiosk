import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import React
import WebKit

@objc(KioskModule)
class KioskModule: NSObject {
  static weak var shared: KioskModule?

  private var kioskEnabled = false
  private var watchdogActive = false
  private var screenOn = true
  private var blockAutoRelaunch = false
  private var sleepAssertionId: IOPMAssertionID = 0
  private var hasSleepAssertion = false

  private let lock = NSLock()
  private var allowedBundleIds: Set<String> = []
  private var activeExternalBundleId: String?

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var workspaceObserver: NSObjectProtocol?
  private var toastPanel: NSPanel?
  private var toastDismissWorkItem: DispatchWorkItem?

  private let systemOverlayBundleIds: Set<String> = [
    "com.apple.SecurityAgent",
    "com.apple.UserNotificationCenter",
    "com.apple.loginwindow",
  ]

  override init() {
    super.init()
    if let selfId = Bundle.main.bundleIdentifier {
      allowedBundleIds.insert(selfId)
    }
    KioskModule.shared = self
  }

  deinit {
    removeEventTap()
    removeWatchdog()
  }

  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  // MARK: - Internal coordination helpers

  func setBlockAutoRelaunchSync(_ value: Bool) {
    lock.lock()
    blockAutoRelaunch = value
    lock.unlock()
  }

  func addAllowedBundleId(_ bundleId: String) {
    guard !bundleId.isEmpty else { return }
    lock.lock()
    allowedBundleIds.insert(bundleId)
    lock.unlock()
  }

  func setExternalAppActive(_ bundleId: String?) {
    lock.lock()
    activeExternalBundleId = bundleId
    if let id = bundleId, !id.isEmpty {
      allowedBundleIds.insert(id)
    }
    let isKiosk = kioskEnabled
    lock.unlock()

    guard isKiosk else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let window = self.mainWindow()
      if bundleId != nil {
        // Allow the whitelisted external app to sit in front while keeping Dock/Menu/ForceQuit restricted.
        NSApp.presentationOptions = [
          .hideDock,
          .hideMenuBar,
          .disableForceQuit,
          .disableSessionTermination,
          .disableHideApplication,
        ]
        window?.level = .normal
      } else {
        NSApp.presentationOptions = [
          .hideDock,
          .hideMenuBar,
          .disableProcessSwitching,
          .disableForceQuit,
          .disableSessionTermination,
          .disableHideApplication,
        ]
        if let window = window, let screen = window.screen ?? NSScreen.main {
          window.styleMask = [.borderless]
          window.level = .floating
          window.setFrame(screen.frame, display: true)
          window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
      }
    }
  }

  func setWatchdogActive(_ active: Bool) {
    lock.lock()
    watchdogActive = active
    let shouldWatch = active || kioskEnabled
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      if shouldWatch {
        self?.installWatchdog()
      } else {
        self?.removeWatchdog()
      }
    }
  }

  // MARK: - Storage helpers

  private func storageDirectory() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent("FreeKiosk", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func resolveSafePath(_ relativePath: String) -> URL? {
    let dir = storageDirectory().standardizedFileURL
    let candidate = dir.appendingPathComponent(relativePath).standardizedFileURL
    let dirPath = dir.path.hasSuffix("/") ? dir.path : dir.path + "/"
    guard candidate.path.hasPrefix(dirPath) else { return nil }
    return candidate
  }

  private func launchAgentURL() -> URL {
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/LaunchAgents/com.freekiosk.agent.plist")
  }

  private func mainWindow() -> NSWindow? {
    return NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) })
      ?? NSApp.windows.first(where: { !($0 is NSPanel) })
  }

  // MARK: - Global CGEventTap shortcut blocker

  private func handleEventTap(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
      }
      return Unmanaged.passUnretained(event)
    }

    guard type == .keyDown else {
      return Unmanaged.passUnretained(event)
    }

    lock.lock()
    let isKiosk = kioskEnabled
    let hasExternalApp = activeExternalBundleId != nil
    lock.unlock()

    guard isKiosk else {
      return Unmanaged.passUnretained(event)
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags
    let hasCmd = flags.contains(.maskCommand)
    let hasOpt = flags.contains(.maskAlternate)
    let hasCtrl = flags.contains(.maskControl)

    // Emergency unlock shortcut: Ctrl + Option + Cmd + K (keyCode 40)
    if keyCode == 40 && hasCtrl && hasOpt && hasCmd {
      NSLog("[FreeKiosk] Emergency unlock combo triggered (Ctrl+Opt+Cmd+K)")
      applyKioskMode(false)
      return nil
    }

    // Block OS escape shortcuts while locked down.
    if hasCmd && !hasCtrl {
      // Cmd+Q (12), Cmd+H (4), Cmd+M (46), Cmd+Tab (48), Cmd+Space (49)
      if keyCode == 12 || keyCode == 4 || keyCode == 46 || keyCode == 48 || keyCode == 49 {
        return nil
      }
      // Cmd+W (13): block on FreeKiosk window; allow inside external apps if needed
      if keyCode == 13 && !hasExternalApp {
        return nil
      }
      // Cmd+Option+Esc (53): Force Quit
      if hasOpt && keyCode == 53 {
        return nil
      }
    }

    // Ctrl + Arrow keys (123..126): Mission Control / Spaces switching
    if hasCtrl && (keyCode >= 123 && keyCode <= 126) {
      return nil
    }

    // F3 Mission Control (160) / F4 Launchpad (131)
    if keyCode == 160 || keyCode == 131 {
      return nil
    }

    return Unmanaged.passUnretained(event)
  }

  private func installEventTap() {
    guard eventTap == nil else { return }
    guard AXIsProcessTrusted() else {
      NSLog("[FreeKiosk] Accessibility permission not granted; global shortcut blocker inactive.")
      return
    }

    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { proxy, type, event, refcon in
        guard let refcon = refcon else {
          return Unmanaged.passUnretained(event)
        }
        let module = Unmanaged<KioskModule>.fromOpaque(refcon).takeUnretainedValue()
        return module.handleEventTap(proxy: proxy, type: type, event: event)
      },
      userInfo: selfPtr
    ) else {
      NSLog("[FreeKiosk] Failed to create CGEventTap for kiosk lockdown.")
      return
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    self.eventTap = tap
    self.runLoopSource = source
  }

  private func removeEventTap() {
    if let source = runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      runLoopSource = nil
    }
    if let tap = eventTap {
      CFMachPortInvalidate(tap)
      eventTap = nil
    }
  }

  // MARK: - Foreground app watchdog

  private func installWatchdog() {
    guard workspaceObserver == nil else { return }
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let self = self else { return }
      self.lock.lock()
      let isKiosk = self.kioskEnabled
      let allowed = self.allowedBundleIds
      let activeExternal = self.activeExternalBundleId
      self.lock.unlock()

      guard isKiosk else { return }
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            let bundleId = app.bundleIdentifier else {
        return
      }
      if bundleId == Bundle.main.bundleIdentifier
        || allowed.contains(bundleId)
        || self.systemOverlayBundleIds.contains(bundleId) {
        return
      }

      // Unauthorized app moved to foreground — pull focus back to active whitelisted app or FreeKiosk.
      if let extId = activeExternal,
         let runningExt = NSRunningApplication.runningApplications(withBundleIdentifier: extId).first {
        runningExt.activate(options: [.activateIgnoringOtherApps])
      } else {
        NSApp.activate(ignoringOtherApps: true)
        self.mainWindow()?.makeKeyAndOrderFront(nil)
      }
    }
  }

  private func removeWatchdog() {
    if let observer = workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      workspaceObserver = nil
    }
  }

  // MARK: - Kiosk mode lifecycle

  private func applyKioskMode(_ enabled: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      self.kioskEnabled = enabled
      let hasExt = self.activeExternalBundleId != nil
      let shouldWatch = enabled || self.watchdogActive
      self.lock.unlock()

      let window = self.mainWindow()

      if enabled {
        self.installEventTap()
        self.installWatchdog()
        if hasExt {
          NSApp.presentationOptions = [
            .hideDock,
            .hideMenuBar,
            .disableForceQuit,
            .disableSessionTermination,
            .disableHideApplication,
          ]
          window?.level = .normal
        } else {
          // AppKit requires .hideDock (or .autoHideDock) with these restriction options.
          NSApp.presentationOptions = [
            .hideDock,
            .hideMenuBar,
            .disableProcessSwitching,
            .disableForceQuit,
            .disableSessionTermination,
            .disableHideApplication,
          ]
          if let window = window, let screen = window.screen ?? NSScreen.main {
            window.styleMask = [.borderless]
            window.level = .floating
            window.setFrame(screen.frame, display: true)
            window.makeKeyAndOrderFront(nil)
          }
        }
      } else {
        self.removeEventTap()
        if !shouldWatch {
          self.removeWatchdog()
        }
        NSApp.presentationOptions = []
        if let window = window {
          window.level = .normal
          window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
          window.makeKeyAndOrderFront(nil)
        }
      }
    }
  }

  // MARK: - File ops

  @objc func fileExists(
    _ path: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let url = resolveSafePath(path as String) else {
      reject("INVALID_PATH", "Path escapes app storage directory", nil)
      return
    }
    resolve(FileManager.default.fileExists(atPath: url.path))
  }

  @objc func readFile(
    _ path: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let url = resolveSafePath(path as String) else {
      reject("INVALID_PATH", "Path escapes app storage directory", nil)
      return
    }
    do {
      let content = try String(contentsOf: url, encoding: .utf8)
      resolve(content)
    } catch {
      reject("READ_ERROR", error.localizedDescription, error)
    }
  }

  @objc func writeFile(
    _ path: NSString,
    content: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let url = resolveSafePath(path as String) else {
      reject("INVALID_PATH", "Path escapes app storage directory", nil)
      return
    }
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try (content as String).write(to: url, atomically: true, encoding: .utf8)
      if url.lastPathComponent == "freekiosk_keychain.json" {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      }
      resolve(nil)
    } catch {
      reject("WRITE_ERROR", error.localizedDescription, error)
    }
  }

  @objc func deleteFile(
    _ path: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let url = resolveSafePath(path as String) else {
      reject("INVALID_PATH", "Path escapes app storage directory", nil)
      return
    }
    try? FileManager.default.removeItem(at: url)
    resolve(nil)
  }

  // MARK: - Kiosk / Window

  @objc func setKioskMode(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    applyKioskMode(enabled)
    resolve(nil)
  }

  @objc func isKioskModeEnabled(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(kioskEnabled)
  }

  @objc func exitKioskMode(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    applyKioskMode(false)
    resolve(true)
  }

  @objc func startLockTask(
    _ externalAppPackage: NSString?,
    allowPowerButton: Bool,
    allowNotifications: Bool,
    allowSystemInfo: Bool,
    allowEmergencyCall: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    if let pkg = externalAppPackage as String?, !pkg.isEmpty {
      addAllowedBundleId(pkg)
    }
    applyKioskMode(true)
    resolve(true)
  }

  @objc func stopLockTask(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    applyKioskMode(false)
    resolve(true)
  }

  @objc func isInLockTaskMode(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(kioskEnabled)
  }

  @objc func getLockTaskModeState(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(kioskEnabled ? 1 : 0)
  }

  @objc func setAllowedApps(
    _ bundleIds: NSArray,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    lock.lock()
    allowedBundleIds.removeAll()
    if let selfId = Bundle.main.bundleIdentifier {
      allowedBundleIds.insert(selfId)
    }
    for item in bundleIds {
      if let str = item as? String, !str.isEmpty {
        allowedBundleIds.insert(str)
      }
    }
    lock.unlock()
    resolve(true)
  }

  @objc func getMacPermissions(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let axTrusted = AXIsProcessTrusted()
    let postEvent = CGPreflightPostEventAccess()
    resolve([
      "accessibility": axTrusted && postEvent,
      "postEvent": postEvent,
      "screenRecording": CGPreflightScreenCaptureAccess(),
      "loginItemEnabled": FileManager.default.fileExists(atPath: launchAgentURL().path),
    ])
  }

  @objc func requestAccessibilityPermission(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let axTrusted = AXIsProcessTrustedWithOptions(options)
    var postEvent = CGPreflightPostEventAccess()
    if !postEvent {
      postEvent = CGRequestPostEventAccess()
    }
    let trusted = axTrusted && postEvent
    if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
      DispatchQueue.main.async {
        NSWorkspace.shared.open(url)
      }
    }
    resolve(trusted)
  }

  @objc func requestScreenRecordingPermission(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let granted = CGRequestScreenCaptureAccess()
    if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
      DispatchQueue.main.async {
        NSWorkspace.shared.open(url)
      }
    }
    resolve(granted)
  }

  @objc func setAutoLaunchOnLogin(
    _ enabled: Bool,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let url = launchAgentURL()
    let fm = FileManager.default
    if enabled {
      guard let executablePath = Bundle.main.executablePath else {
        reject("NO_EXECUTABLE", "Could not locate app executable path", nil)
        return
      }
      let plist: [String: Any] = [
        "Label": "com.freekiosk.agent",
        "ProgramArguments": [executablePath],
        "RunAtLoad": true,
        "KeepAlive": false,
      ]
      do {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
        resolve(true)
      } catch {
        reject("LAUNCH_AGENT_ERROR", error.localizedDescription, error)
      }
    } else {
      try? fm.removeItem(at: url)
      resolve(false)
    }
  }

  @objc func setFullScreen(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      if let window = self?.mainWindow() {
        let isFull = window.styleMask.contains(.fullScreen)
        if enabled != isFull {
          window.toggleFullScreen(nil)
        }
      }
    }
    resolve(nil)
  }

  @objc func setAlwaysOnTop(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      self?.mainWindow()?.level = enabled ? .floating : .normal
    }
    resolve(nil)
  }

  @objc func minimize(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in self?.mainWindow()?.miniaturize(nil) }
    resolve(nil)
  }

  @objc func maximize(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      if let window = self?.mainWindow(), let screen = window.screen ?? NSScreen.main {
        window.setFrame(screen.visibleFrame, display: true)
      }
    }
    resolve(nil)
  }

  @objc func restore(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in self?.mainWindow()?.deminiaturize(nil) }
    resolve(nil)
  }

  @objc func close(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { NSApp.terminate(nil) }
    resolve(nil)
  }

  @objc func bringToFront(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      NSApp.activate(ignoringOtherApps: true)
      self?.mainWindow()?.makeKeyAndOrderFront(nil)
    }
    resolve(true)
  }

  // MARK: - Screen / Display

  @objc func setScreenOn(_ on: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    screenOn = on
    if on {
      var id: IOPMAssertionID = 0
      IOPMAssertionDeclareUserActivity("FreeKiosk wake" as CFString, kIOPMUserActiveLocal, &id)
      let task = Process()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
      task.arguments = ["-u", "-t", "2"]
      try? task.run()
    } else {
      let task = Process()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
      task.arguments = ["displaysleepnow"]
      try? task.run()
    }
    resolve(nil)
  }

  @objc func getScreenOn(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(screenOn)
  }

  @objc func turnScreenOn(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    setScreenOn(true, resolver: { _ in resolve(true) }, rejecter: reject)
  }

  @objc func turnScreenOff(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    setScreenOn(false, resolver: { _ in resolve(true) }, rejecter: reject)
  }

  @objc func isScreenOn(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(screenOn)
  }

  @objc func setKeepScreenOn(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    if enabled && !hasSleepAssertion {
      let reason = "FreeKiosk keep screen awake" as CFString
      if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &sleepAssertionId) == kIOReturnSuccess {
        hasSleepAssertion = true
      }
    } else if !enabled && hasSleepAssertion {
      IOPMAssertionRelease(sleepAssertionId)
      hasSleepAssertion = false
    }
    resolve(true)
  }

  @objc func setAutoWakeOnScreenOff(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(true)
  }

  @objc func scheduleScreenWake(_ wakeTimeMs: Double, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(true)
  }

  @objc func scheduleScreenSleep(_ sleepTimeMs: Double, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(true)
  }

  @objc func cancelScheduledScreenAlarms(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(true)
  }

  // MARK: - Audio & Brightness

  @objc func getVolume(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(AudioControlHelper.getVolume())
  }

  @objc func setVolume(_ level: NSInteger, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    AudioControlHelper.setVolume(Int(level))
    resolve(nil)
  }

  private typealias DisplayServicesGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
  private typealias DisplayServicesSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

  private func withDisplayServices<T>(_ body: (DisplayServicesGetBrightnessFn, DisplayServicesSetBrightnessFn) -> T) -> T? {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) else {
      return nil
    }
    defer { dlclose(handle) }
    guard let getSym = dlsym(handle, "DisplayServicesGetBrightness"),
          let setSym = dlsym(handle, "DisplayServicesSetBrightness") else {
      return nil
    }
    let getFn = unsafeBitCast(getSym, to: DisplayServicesGetBrightnessFn.self)
    let setFn = unsafeBitCast(setSym, to: DisplayServicesSetBrightnessFn.self)
    return body(getFn, setFn)
  }

  private func findBrightnessDisplay(getFn: DisplayServicesGetBrightnessFn) -> (displayId: CGDirectDisplayID, current: Float)? {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else {
      return nil
    }
    let mainId = CGMainDisplayID()
    let sorted = ids[0..<Int(count)].sorted { a, b in
      let aBuiltin = CGDisplayIsBuiltin(a) != 0
      let bBuiltin = CGDisplayIsBuiltin(b) != 0
      if aBuiltin != bBuiltin { return aBuiltin }
      if a == mainId { return true }
      if b == mainId { return false }
      return a < b
    }
    for displayId in sorted {
      var val: Float = -1
      if getFn(displayId, &val) == 0 && val >= 0 {
        return (displayId, val)
      }
    }
    return nil
  }

  @objc func getBrightness(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    let level = withDisplayServices { getFn, _ -> Int in
      guard let found = findBrightnessDisplay(getFn: getFn) else {
        return -1
      }
      return Int((min(max(found.current, 0), 1) * 100).rounded())
    } ?? -1
    resolve(level)
  }

  @objc func setBrightness(_ level: NSInteger, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    let clamped = min(max(Int(level), 0), 100)
    let target = Float(clamped) / 100.0
    let result = withDisplayServices { getFn, setFn -> Int32 in
      guard let found = findBrightnessDisplay(getFn: getFn) else {
        return -1
      }
      return setFn(found.displayId, target)
    }
    if result == 0 {
      resolve(clamped)
    } else {
      reject(
        "BRIGHTNESS_UNSUPPORTED",
        "No brightness-controllable display found (external displays without DDC/CI are not supported by macOS).",
        nil
      )
    }
  }

  // MARK: - Native HUD Toast, Lock, Restart, Clear Cache & Reboot

  @objc func showToast(
    _ text: NSString,
    durationMs: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let message = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
    if message.isEmpty {
      reject("TOAST_EMPTY", "Toast message is required", nil)
      return
    }
    let clampedDuration = min(max(Int(durationMs), 1000), 15000)

    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        resolve(false)
        return
      }
      self.toastDismissWorkItem?.cancel()
      self.toastDismissWorkItem = nil
      self.toastPanel?.orderOut(nil)
      self.toastPanel = nil

      let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
      let maxWidth = min(560.0, max(200.0, screenFrame.width - 64.0))
      let horizPad: CGFloat = 20
      let vertPad: CGFloat = 12

      let label = NSTextField(wrappingLabelWithString: message)
      label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
      label.textColor = .white
      label.alignment = .center
      label.lineBreakMode = .byWordWrapping
      label.preferredMaxLayoutWidth = maxWidth - horizPad * 2
      label.sizeToFit()

      let panelWidth = min(maxWidth, max(160, ceil(label.frame.width) + horizPad * 2))
      let panelHeight = max(44, ceil(label.frame.height) + vertPad * 2)
      let originX = screenFrame.midX - panelWidth / 2
      let originY = screenFrame.minY + 72

      let panel = NSPanel(
        contentRect: NSRect(x: originX, y: originY, width: panelWidth, height: panelHeight),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
      )
      panel.level = .statusBar
      panel.isOpaque = false
      panel.backgroundColor = .clear
      panel.ignoresMouseEvents = true
      panel.hasShadow = true
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

      let container = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
      container.wantsLayer = true
      container.layer?.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.09, alpha: 0.92).cgColor
      container.layer?.cornerRadius = 14
      container.layer?.borderWidth = 1
      container.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor

      label.frame = NSRect(
        x: horizPad,
        y: (panelHeight - label.frame.height) / 2,
        width: panelWidth - horizPad * 2,
        height: label.frame.height
      )
      container.addSubview(label)
      panel.contentView = container
      panel.orderFrontRegardless()
      self.toastPanel = panel

      let dismiss = DispatchWorkItem { [weak self] in
        self?.toastPanel?.orderOut(nil)
        self?.toastPanel = nil
        self?.toastDismissWorkItem = nil
      }
      self.toastDismissWorkItem = dismiss
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(clampedDuration), execute: dismiss)
      resolve(true)
    }
  }

  @objc func lockScreen(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY) else {
      reject("LOCK_UNAVAILABLE", "macOS screen lock API is unavailable", nil)
      return
    }
    guard let sym = dlsym(handle, "SACLockScreenImmediate") else {
      dlclose(handle)
      reject("LOCK_UNAVAILABLE", "macOS screen lock API is unavailable", nil)
      return
    }
    typealias LockFn = @convention(c) () -> Void
    let lockFn = unsafeBitCast(sym, to: LockFn.self)
    DispatchQueue.main.async {
      lockFn()
      dlclose(handle)
      resolve(true)
    }
  }

  @objc func restartApp(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let bundlePath = Bundle.main.bundlePath
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    task.arguments = ["-c", "sleep 0.5 && open -n \"$1\"", "_", bundlePath]
    do {
      try task.run()
    } catch {
      reject("RESTART_FAILED", error.localizedDescription, error)
      return
    }
    resolve(true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
      NSApp.terminate(nil)
    }
  }

  @objc func clearWebViewCache(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    DispatchQueue.main.async {
      let store = WKWebsiteDataStore.default()
      let types = WKWebsiteDataStore.allWebsiteDataTypes()
      store.removeData(ofTypes: types, modifiedSince: Date(timeIntervalSince1970: 0)) {
        resolve(true)
      }
    }
  }

  // MARK: - Clipboard

  @objc func getClipboardText(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(NSPasteboard.general.string(forType: .string) ?? "")
  }

  @objc func setClipboardText(_ text: NSString, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text as String, forType: .string)
    resolve(nil)
  }

  // MARK: - Auto-relaunch guard (wired to real boolean)

  @objc func shouldBlockAutoRelaunch(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    lock.lock()
    let value = blockAutoRelaunch
    lock.unlock()
    resolve(value)
  }

  @objc func clearBlockAutoRelaunch(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    setBlockAutoRelaunchSync(false)
    resolve(true)
  }

  @objc func setBlockAutoRelaunch(_ block: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    setBlockAutoRelaunchSync(block)
    resolve(true)
  }

  // MARK: - Android-compat stubs

  @objc func isDeviceOwner(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func hasUsageStatsPermission(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(AXIsProcessTrusted()) }
  @objc func requestUsageStatsPermission(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    requestAccessibilityPermission(resolve, rejecter: reject)
  }
  @objc func removeDeviceOwner(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func setScreenLockCompatMode(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func setFactoryResetBlocked(_ blocked: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func setDefaultLauncherMode(_ enabled: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func reboot(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.global(qos: .userInitiated).async {
      let task = Process()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      task.arguments = ["-e", "tell application \"System Events\" to restart"]
      let errPipe = Pipe()
      task.standardError = errPipe
      do {
        try task.run()
        task.waitUntilExit()
      } catch {
        reject("REBOOT_FAILED", error.localizedDescription, error)
        return
      }
      if task.terminationStatus == 0 {
        resolve(true)
      } else {
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let msg = stderr.isEmpty
          ? "macOS reboot failed (grant Automation permission for System Events if prompted)."
          : "macOS reboot failed: \(stderr)"
        reject("REBOOT_FAILED", msg, nil)
      }
    }
  }
  @objc func sendRemoteKey(_ key: NSString, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func launchEmergencyDial(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func isSafetyHubEnabled(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func disableSafetyHub(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func saveAdbPinHash(_ pin: NSString, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func clearAdbPinHash(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func broadcastSettingsLoaded(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func getPendingAdbConfig(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(nil) }
  @objc func clearPendingAdbConfig(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func openAndroidSettings(_ settingsPage: NSString?, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(false) }
  @objc func setKioskScreenActive(_ active: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func hideKeyboard(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func pauseWebView(_ tag: NSInteger, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
  @objc func resumeWebView(_ tag: NSInteger, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) { resolve(true) }
}
