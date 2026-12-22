import AppKit
import Darwin
import Foundation
import IOKit
import IOKit.ps
import React

@objc(SystemInfoModule)
class SystemInfoModule: NSObject {
  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  private func jsonString(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object),
          let str = String(data: data, encoding: .utf8) else {
      return "{}"
    }
    return str
  }

  private func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
    return String(cString: buffer)
  }

  private func ioPlatformProperty(_ key: String) -> String {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return "" }
    defer { IOObjectRelease(service) }
    guard let cfValue = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
      return ""
    }
    return (cfValue as? String) ?? ""
  }

  private func localIpAddress() -> String {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
    defer { freeifaddrs(ifaddr) }

    var fallback: String?
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = ptr {
      let flags = Int32(cur.pointee.ifa_flags)
      let isUp = (flags & IFF_UP) != 0
      let isLoopback = (flags & IFF_LOOPBACK) != 0
      if isUp && !isLoopback, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
          let ip = String(cString: hostname)
          let name = String(cString: cur.pointee.ifa_name)
          if name == "en0" || name == "en1" {
            return ip
          }
          if fallback == nil {
            fallback = ip
          }
        }
      }
      ptr = cur.pointee.ifa_next
    }
    return fallback ?? "127.0.0.1"
  }

  private func batteryDict() -> [String: Any] {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
      return ["level": 100, "charging": true]
    }
    for source in sources {
      guard let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
        continue
      }
      let current = (desc[kIOPSCurrentCapacityKey as String] as? Int) ?? 100
      let maxCap = max((desc[kIOPSMaxCapacityKey as String] as? Int) ?? 100, 1)
      let level = min(max(Int((Double(current) / Double(maxCap) * 100.0).rounded()), 0), 100)
      let state = (desc[kIOPSPowerSourceStateKey as String] as? String) ?? ""
      let isCharging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? (state == kIOPSACPowerValue as String)
      return ["level": level, "charging": isCharging]
    }
    return ["level": 100, "charging": true]
  }

  private func storageDict() -> [String: Any] {
    let rootUrl = URL(fileURLWithPath: "/")
    let values = try? rootUrl.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    let totalBytes = Double(values?.volumeTotalCapacity ?? 0)
    let freeBytes = Double(values?.volumeAvailableCapacityForImportantUsage ?? Int64(values?.volumeAvailableCapacity ?? 0))
    let gb = 1024.0 * 1024.0 * 1024.0
    return [
      "total": (totalBytes / gb * 100).rounded() / 100,
      "free": (freeBytes / gb * 100).rounded() / 100,
    ]
  }

  private func memoryDict() -> [String: Any] {
    let totalMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
    var pageSize: vm_size_t = 0
    host_page_size(mach_host_self(), &pageSize)
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kerr = withUnsafeMutablePointer(to: &stats) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
      }
    }
    var freeMB = 0
    if kerr == KERN_SUCCESS {
      let availPages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count)
      freeMB = Int((availPages * UInt64(pageSize)) / (1024 * 1024))
    }
    return ["total": totalMB, "free": freeMB]
  }

  private func platformDict() -> [String: Any] {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    let model = sysctlString("hw.model")
    let computerName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    let machineId = ioPlatformProperty(kIOPlatformUUIDKey)
    return [
      "osVersion": "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
      "osBuild": v.majorVersion * 10000 + v.minorVersion * 100 + v.patchVersion,
      "manufacturer": "Apple",
      "model": model.isEmpty ? "Mac" : model,
      "computerName": computerName,
      "machineId": machineId,
    ]
  }

  @objc func getDeviceInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString(platformDict()))
  }

  @objc func getBatteryInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString(batteryDict()))
  }

  @objc func getStorageInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString(storageDict()))
  }

  @objc func getMemoryInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString(memoryDict()))
  }

  @objc func getCpuInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString([
      "cores": ProcessInfo.processInfo.processorCount,
      "brand": sysctlString("machdep.cpu.brand_string"),
    ]))
  }

  @objc func getNetworkInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    let ip = localIpAddress()
    resolve(jsonString(["ip": ip, "connected": ip != "127.0.0.1"]))
  }

  @objc func getDisplayInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    let dims = ScreenCaptureHelper.computeDimensions(maxDimension: 10000)
    resolve(jsonString(["width": dims.screenWidth, "height": dims.screenHeight]))
  }

  @objc func getUptime(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(Int(ProcessInfo.processInfo.systemUptime))
  }

  @objc func getHostname(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
  }

  @objc func getMacAddress(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve("")
  }

  @objc func getIpAddress(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(localIpAddress())
  }

  @objc func getSerialNumber(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(ioPlatformProperty(kIOPlatformSerialNumberKey))
  }

  @objc func getPlatformInfo(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(jsonString(platformDict()))
  }
}
