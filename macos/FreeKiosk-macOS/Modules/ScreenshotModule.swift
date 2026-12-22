import Foundation
import React

@objc(ScreenshotModule)
class ScreenshotModule: NSObject {
  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  @objc func capture(
    _ format: NSString,
    quality: NSInteger,
    maxDimension: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let fmt = format as String
    let q = Int(quality)
    let maxDim = maxDimension > 0 ? Int(maxDimension) : 1080
    DispatchQueue.global(qos: .userInitiated).async {
      guard let data = ScreenCaptureHelper.captureImageData(format: fmt, quality: q, maxDimension: maxDim) else {
        reject("SCREENSHOT_FAILED", "Screen capture not available", nil)
        return
      }
      resolve(data.base64EncodedString())
    }
  }

  @objc func getScreenInfo(
    _ maxDimension: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let maxDim = maxDimension > 0 ? Int(maxDimension) : 1080
    let dims = ScreenCaptureHelper.computeDimensions(maxDimension: maxDim)
    let dict: [String: Int] = [
      "screenWidth": dims.screenWidth,
      "screenHeight": dims.screenHeight,
      "frameWidth": dims.frameWidth,
      "frameHeight": dims.frameHeight,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let json = String(data: data, encoding: .utf8) {
      resolve(json)
    } else {
      resolve("{\"screenWidth\":0,\"screenHeight\":0,\"frameWidth\":0,\"frameHeight\":0}")
    }
  }
}
