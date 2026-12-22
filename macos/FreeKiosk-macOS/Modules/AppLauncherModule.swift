import AppKit
import Foundation
import React

@objc(AppLauncherModule)
class AppLauncherModule: RCTEventEmitter {
  struct ScannedApp {
    let packageName: String
    let appName: String
    let url: URL
    let hasLauncherActivity: Bool
  }

  private let lock = NSLock()
  private var installedAppsCache: [String: URL] = [:]
  private var activeExternalBundleId: String?
  private var hasListeners = false
  private var terminationObserver: NSObjectProtocol?

  override init() {
    super.init()
    terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let self = self else { return }
      guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            let bundleId = app.bundleIdentifier else {
        return
      }
      self.lock.lock()
      let isActive = (self.activeExternalBundleId == bundleId)
      if isActive {
        self.activeExternalBundleId = nil
      }
      self.lock.unlock()

      if self.hasListeners {
        self.sendEvent(withName: "onAppTerminated", body: ["packageName": bundleId])
      }

      if isActive {
        KioskModule.shared?.setExternalAppActive(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.isVisible })?.makeKeyAndOrderFront(nil)
        if self.hasListeners {
          self.sendEvent(withName: "onAppReturned", body: ["voluntary": false, "packageName": bundleId])
        }
      }
    }
  }

  deinit {
    if let observer = terminationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
  }

  @objc override static func requiresMainQueueSetup() -> Bool {
    return false
  }

  override func supportedEvents() -> [String]! {
    return ["onAppReturned", "onAppLaunched", "onAppTerminated"]
  }

  override func startObserving() {
    hasListeners = true
  }

  override func stopObserving() {
    hasListeners = false
  }

  private func scanApplications() -> [ScannedApp] {
    let fm = FileManager.default
    let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    let roots: [URL] = [
      URL(fileURLWithPath: "/Applications", isDirectory: true),
      homeApps,
      URL(fileURLWithPath: "/System/Applications", isDirectory: true),
      URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
    ]

    let selfBundleId = Bundle.main.bundleIdentifier ?? "org.reactjs.native.FreeKiosk"
    var byId: [String: ScannedApp] = [:]

    func inspectAppBundle(_ url: URL) {
      guard url.pathExtension.lowercased() == "app" else { return }
      guard let bundle = Bundle(url: url),
            let bundleId = bundle.bundleIdentifier,
            !bundleId.isEmpty,
            bundleId != selfBundleId else {
        return
      }
      if byId[bundleId] != nil {
        return
      }
      let info = bundle.infoDictionary ?? [:]
      let displayName = (info["CFBundleDisplayName"] as? String)
        ?? (info["CFBundleName"] as? String)
        ?? url.deletingPathExtension().lastPathComponent
      let isUiElement = (info["LSUIElement"] as? Bool == true)
        || (info["LSUIElement"] as? String == "1")
        || (info["LSUIElement"] as? NSNumber)?.boolValue == true
      let isBackgroundOnly = (info["LSBackgroundOnly"] as? Bool == true)
        || (info["LSBackgroundOnly"] as? String == "1")
        || (info["LSBackgroundOnly"] as? NSNumber)?.boolValue == true
      let hasLauncher = !(isUiElement || isBackgroundOnly)
      byId[bundleId] = ScannedApp(
        packageName: bundleId,
        appName: displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? url.deletingPathExtension().lastPathComponent
          : displayName,
        url: url,
        hasLauncherActivity: hasLauncher
      )
    }

    for root in roots {
      guard let entries = try? fm.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) else {
        continue
      }
      for entry in entries {
        if entry.pathExtension.lowercased() == "app" {
          inspectAppBundle(entry)
        } else {
          // Scan 1 subdirectory level (e.g. /Applications/Utilities, /Applications/Adobe...)
          var isDir: ObjCBool = false
          if fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue,
             let subEntries = try? fm.contentsOfDirectory(
               at: entry,
               includingPropertiesForKeys: [.isDirectoryKey],
               options: [.skipsHiddenFiles]
             ) {
            for sub in subEntries where sub.pathExtension.lowercased() == "app" {
              inspectAppBundle(sub)
            }
          }
        }
      }
    }

    let sorted = byId.values.sorted {
      $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending
    }

    lock.lock()
    installedAppsCache = Dictionary(uniqueKeysWithValues: sorted.map { ($0.packageName, $0.url) })
    lock.unlock()

    return sorted
  }

  private func resolveAppURL(_ packageName: String) -> URL? {
    let trimmed = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    if trimmed.hasPrefix("/") {
      let url = URL(fileURLWithPath: trimmed)
      if FileManager.default.fileExists(atPath: url.path) {
        return url
      }
    }

    lock.lock()
    let cached = installedAppsCache[trimmed]
    lock.unlock()
    if let cached = cached, FileManager.default.fileExists(atPath: cached.path) {
      return cached
    }

    if let wsURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
      return wsURL
    }

    let scanned = scanApplications()
    return scanned.first(where: { $0.packageName == trimmed })?.url
  }

  // MARK: - Exported RN Methods

  @objc func getInstalledApps(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let apps = self.scanApplications()
        .filter { $0.hasLauncherActivity }
        .map { [
          "packageName": $0.packageName,
          "appName": $0.appName,
        ] }
      resolve(apps)
    }
  }

  @objc func getAllInstalledApps(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let apps = self.scanApplications().map { [
        "packageName": $0.packageName,
        "appName": $0.appName,
        "hasLauncherActivity": $0.hasLauncherActivity,
      ] as [String: Any] }
      resolve(apps)
    }
  }

  @objc func isAppInstalled(
    _ packageName: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(resolveAppURL(packageName as String) != nil)
  }

  @objc func getPackageLabel(
    _ packageName: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let pkg = packageName as String
    guard let url = resolveAppURL(pkg), let bundle = Bundle(url: url) else {
      resolve(pkg)
      return
    }
    let info = bundle.infoDictionary ?? [:]
    let label = (info["CFBundleDisplayName"] as? String)
      ?? (info["CFBundleName"] as? String)
      ?? url.deletingPathExtension().lastPathComponent
    resolve(label)
  }

  @objc func getAppIcon(
    _ packageName: NSString,
    size: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let pkg = packageName as String
    let targetSize = min(max(Int(size), 32), 256)

    DispatchQueue.global(qos: .userInitiated).async {
      guard let url = self.resolveAppURL(pkg) else {
        resolve("")
        return
      }
      let icon = NSWorkspace.shared.icon(forFile: url.path)
      guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: targetSize,
        pixelsHigh: targetSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      ) else {
        resolve("")
        return
      }
      rep.size = NSSize(width: targetSize, height: targetSize)

      NSGraphicsContext.saveGraphicsState()
      if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        icon.draw(
          in: NSRect(x: 0, y: 0, width: targetSize, height: targetSize),
          from: .zero,
          operation: .sourceOver,
          fraction: 1.0
        )
        ctx.flushGraphics()
      }
      NSGraphicsContext.restoreGraphicsState()

      guard let png = rep.representation(using: .png, properties: [:]) else {
        resolve("")
        return
      }
      resolve("data:image/png;base64,\(png.base64EncodedString())")
    }
  }

  @objc func launchExternalApp(
    _ packageName: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let pkg = packageName as String
    guard let url = resolveAppURL(pkg) else {
      reject("APP_NOT_FOUND", "Application not found: \(pkg)", nil)
      return
    }

    lock.lock()
    activeExternalBundleId = pkg
    lock.unlock()

    // Coordinate with KioskModule so allowed app can sit in front while watchdog blocks unauthorized apps.
    KioskModule.shared?.setExternalAppActive(pkg)

    DispatchQueue.main.async {
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      config.addsToRecentItems = false
      NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
        if let error = error {
          self?.lock.lock()
          if self?.activeExternalBundleId == pkg {
            self?.activeExternalBundleId = nil
          }
          self?.lock.unlock()
          KioskModule.shared?.setExternalAppActive(nil)
          reject("LAUNCH_FAILED", error.localizedDescription, error)
          return
        }
        if self?.hasListeners == true {
          self?.sendEvent(withName: "onAppLaunched", body: ["packageName": pkg])
        }
        resolve(true)
      }
    }
  }

  @objc func startBackgroundMonitor(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    KioskModule.shared?.setWatchdogActive(true)
    resolve(true)
  }

  @objc func stopBackgroundMonitor(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    KioskModule.shared?.setWatchdogActive(false)
    resolve(true)
  }
}
