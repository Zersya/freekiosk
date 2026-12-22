import AppKit
import CryptoKit
import Foundation
import React

@objc(PackageInstallModule)
class PackageInstallModule: NSObject {
  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  private func storageDirectory() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent("FreeKiosk", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func resolveDownloadPath(_ path: String) -> URL? {
    let dir = storageDirectory().standardizedFileURL
    let dirPath = dir.path.hasSuffix("/") ? dir.path : dir.path + "/"
    let candidate: URL
    if path.hasPrefix("/") {
      candidate = URL(fileURLWithPath: path).standardizedFileURL
    } else {
      candidate = dir.appendingPathComponent(path).standardizedFileURL
    }
    guard candidate.path.hasPrefix(dirPath) else { return nil }
    return candidate
  }

  private func sanitizeFileName(_ name: String) -> String {
    let base = URL(fileURLWithPath: name).lastPathComponent
    let cleaned = base.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
    return cleaned.isEmpty ? "package.zip" : cleaned
  }

  private func encodeVersionCode(_ versionName: String, buildFallback: String?) -> Int {
    let parts = versionName.split(separator: ".").compactMap { Int($0.prefix { $0.isNumber }) }
    if parts.count >= 1 {
      let major = min(max(parts[0], 0), 2146)
      let minor = parts.count >= 2 ? min(max(parts[1], 0), 999) : 0
      let patch = parts.count >= 3 ? min(max(parts[2], 0), 999) : 0
      let code = major * 1_000_000 + minor * 1_000 + patch
      if code > 0 { return code }
    }
    if let build = buildFallback, let n = Int(build), n > 0 {
      return n
    }
    return 1
  }

  private func jsonString(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
          let str = String(data: data, encoding: .utf8) else {
      return "{}"
    }
    return str
  }

  private func runProcess(_ executable: String, arguments: [String]) -> (code: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      return (-1, "", error.localizedDescription)
    }
    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (process.terminationStatus, out, err)
  }

  private func userApplicationsDir() -> URL {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func findFirstAppBundle(in directory: URL) -> URL? {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: directory,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else {
      return nil
    }
    for case let item as URL in enumerator {
      if item.pathComponents.contains("__MACOSX") {
        enumerator.skipDescendants()
        continue
      }
      if item.pathExtension.lowercased() == "app" {
        return item
      }
    }
    return nil
  }

  private func installAppBundle(from sourceApp: URL) -> (success: Bool, packageName: String?, installedPath: String?, error: String?) {
    let fm = FileManager.default
    let destDir = userApplicationsDir()
    let destApp = destDir.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)

    // Remove existing copy first if present.
    if fm.fileExists(atPath: destApp.path) {
      if let bundleId = Bundle(url: destApp)?.bundleIdentifier {
        for running in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
          running.terminate()
        }
      }
      try? fm.removeItem(at: destApp)
    }

    let copyRes = runProcess("/usr/bin/ditto", arguments: [sourceApp.path, destApp.path])
    guard copyRes.code == 0 else {
      return (false, nil, nil, copyRes.stderr.isEmpty ? "ditto copy failed" : copyRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    _ = runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", destApp.path])
    let bundleId = Bundle(url: destApp)?.bundleIdentifier
    return (true, bundleId, destApp.path, nil)
  }

  // MARK: - Exported RN Methods

  @objc func listPackages(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let fm = FileManager.default
      let roots = [
        self.userApplicationsDir(),
        URL(fileURLWithPath: "/Applications", isDirectory: true),
        URL(fileURLWithPath: "/System/Applications", isDirectory: true),
      ]
      var seen: Set<String> = []
      var results: [[String: Any]] = []

      for root in roots {
        guard let entries = try? fm.contentsOfDirectory(
          at: root,
          includingPropertiesForKeys: [.isDirectoryKey],
          options: [.skipsHiddenFiles]
        ) else {
          continue
        }
        for entry in entries where entry.pathExtension.lowercased() == "app" {
          guard let bundle = Bundle(url: entry),
                let bundleId = bundle.bundleIdentifier,
                !bundleId.isEmpty,
                !seen.contains(bundleId) else {
            continue
          }
          seen.insert(bundleId)
          let info = bundle.infoDictionary ?? [:]
          let versionName = (info["CFBundleShortVersionString"] as? String)
            ?? (info["CFBundleVersion"] as? String)
            ?? "1.0.0"
          let versionCode = self.encodeVersionCode(versionName, buildFallback: info["CFBundleVersion"] as? String)
          results.append([
            "packageName": bundleId,
            "versionCode": versionCode,
            "versionName": versionName,
          ])
        }
      }

      if let data = try? JSONSerialization.data(withJSONObject: results, options: []),
         let str = String(data: data, encoding: .utf8) {
        resolve(str)
      } else {
        resolve("[]")
      }
    }
  }

  @objc func downloadFile(
    _ urlString: NSString,
    fileName: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    guard let url = URL(string: (urlString as String).trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
      reject("INVALID_URL", "downloadUrl must be http or https", nil)
      return
    }

    let safeName = sanitizeFileName(fileName as String)
    let downloadsDir = storageDirectory().appendingPathComponent("downloads", isDirectory: true)
    let destURL = downloadsDir.appendingPathComponent(safeName)
    let relativePath = "downloads/\(safeName)"

    do {
      try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
    } catch {
      reject("FS_ERROR", error.localizedDescription, error)
      return
    }

    let task = URLSession.shared.downloadTask(with: url) { tempURL, response, error in
      if let error = error {
        reject("DOWNLOAD_ERROR", error.localizedDescription, error)
        return
      }
      if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
        reject("DOWNLOAD_HTTP_ERROR", "HTTP \(http.statusCode)", nil)
        return
      }
      guard let tempURL = tempURL else {
        reject("DOWNLOAD_ERROR", "Empty download response", nil)
        return
      }
      do {
        if FileManager.default.fileExists(atPath: destURL.path) {
          try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destURL)
        let data = try Data(contentsOf: destURL)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        resolve(self.jsonString(["path": relativePath, "sha256": hex]))
      } catch {
        reject("DOWNLOAD_ERROR", error.localizedDescription, error)
      }
    }
    task.resume()
  }

  @objc func installPackage(
    _ path: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let rawPath = path as String
    guard let packageURL = resolveDownloadPath(rawPath) else {
      resolve(jsonString(["success": false, "error": "Invalid package path"]))
      return
    }
    guard FileManager.default.fileExists(atPath: packageURL.path) else {
      resolve(jsonString(["success": false, "error": "Package file not found"]))
      return
    }

    DispatchQueue.global(qos: .userInitiated).async {
      let fm = FileManager.default
      let ext = packageURL.pathExtension.lowercased()

      switch ext {
      case "zip":
        let tmpDir = self.storageDirectory().appendingPathComponent("tmp_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        do {
          try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        } catch {
          resolve(self.jsonString(["success": false, "error": error.localizedDescription]))
          return
        }
        let unzip = self.runProcess("/usr/bin/ditto", arguments: ["-xk", packageURL.path, tmpDir.path])
        guard unzip.code == 0 else {
          resolve(self.jsonString(["success": false, "error": unzip.stderr.isEmpty ? "Unzip failed" : unzip.stderr.trimmingCharacters(in: .whitespacesAndNewlines)]))
          return
        }
        guard let appURL = self.findFirstAppBundle(in: tmpDir) else {
          resolve(self.jsonString(["success": false, "error": "No .app bundle found inside zip archive"]))
          return
        }
        let installed = self.installAppBundle(from: appURL)
        if installed.success {
          resolve(self.jsonString([
            "success": true,
            "packageName": installed.packageName ?? "",
            "installedPath": installed.installedPath ?? "",
          ]))
        } else {
          resolve(self.jsonString(["success": false, "error": installed.error ?? "Install failed"]))
        }

      case "dmg":
        let mountDir = self.storageDirectory().appendingPathComponent("mnt_\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        defer {
          _ = self.runProcess("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force", "-quiet"])
          try? fm.removeItem(at: mountDir)
        }
        let attach = self.runProcess("/usr/bin/hdiutil", arguments: [
          "attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, packageURL.path,
        ])
        guard attach.code == 0 else {
          resolve(self.jsonString(["success": false, "error": attach.stderr.isEmpty ? "Failed to mount DMG" : attach.stderr.trimmingCharacters(in: .whitespacesAndNewlines)]))
          return
        }
        guard let appURL = self.findFirstAppBundle(in: mountDir) else {
          resolve(self.jsonString(["success": false, "error": "No .app bundle found inside DMG"]))
          return
        }
        let installed = self.installAppBundle(from: appURL)
        if installed.success {
          resolve(self.jsonString([
            "success": true,
            "packageName": installed.packageName ?? "",
            "installedPath": installed.installedPath ?? "",
          ]))
        } else {
          resolve(self.jsonString(["success": false, "error": installed.error ?? "Install failed"]))
        }

      case "pkg":
        let res = self.runProcess("/usr/sbin/installer", arguments: [
          "-pkg", packageURL.path, "-target", "CurrentUserHomeDirectory",
        ])
        if res.code == 0 {
          resolve(self.jsonString(["success": true]))
        } else {
          let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
          let msg = detail.isEmpty
            ? "PKG install failed (may require administrator privileges)"
            : detail
          resolve(self.jsonString(["success": false, "error": msg]))
        }

      default:
        resolve(self.jsonString(["success": false, "error": "Only .zip, .dmg, and .pkg packages are supported on macOS"]))
      }
    }
  }

  @objc func removePackage(
    _ packageName: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let targetId = (packageName as String).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !targetId.isEmpty else {
      resolve(jsonString(["status": "failed", "error": "packageName is required"]))
      return
    }
    if targetId == Bundle.main.bundleIdentifier {
      resolve(jsonString(["status": "failed", "error": "Cannot uninstall FreeKiosk itself"]))
      return
    }

    DispatchQueue.global(qos: .userInitiated).async {
      let fm = FileManager.default
      // Intentionally NEVER search /System/Applications.
      let roots = [
        self.userApplicationsDir(),
        URL(fileURLWithPath: "/Applications", isDirectory: true),
      ]
      var matchedURL: URL?
      for root in roots {
        guard let entries = try? fm.contentsOfDirectory(
          at: root,
          includingPropertiesForKeys: [.isDirectoryKey],
          options: [.skipsHiddenFiles]
        ) else {
          continue
        }
        for entry in entries where entry.pathExtension.lowercased() == "app" {
          if Bundle(url: entry)?.bundleIdentifier == targetId {
            matchedURL = entry
            break
          }
        }
        if matchedURL != nil { break }
      }

      guard let appURL = matchedURL else {
        resolve(self.jsonString(["status": "not_installed"]))
        return
      }

      for running in NSRunningApplication.runningApplications(withBundleIdentifier: targetId) {
        running.terminate()
      }
      usleep(200_000)

      do {
        try fm.removeItem(at: appURL)
        resolve(self.jsonString(["status": "uninstalled"]))
      } catch {
        resolve(self.jsonString(["status": "failed", "error": error.localizedDescription]))
      }
    }
  }

  @objc func getSelfPackageName(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    resolve(Bundle.main.bundleIdentifier ?? "org.reactjs.native.FreeKiosk")
  }
}
