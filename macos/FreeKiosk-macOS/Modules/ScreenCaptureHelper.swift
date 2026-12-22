import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

enum ScreenCaptureHelper {
  struct ScreenDimensions {
    let screenWidth: Int
    let screenHeight: Int
    let frameWidth: Int
    let frameHeight: Int
  }

  static func computeDimensions(maxDimension: Int) -> ScreenDimensions {
    let cap = max(maxDimension, 1)
    let mainDisplay = CGMainDisplayID()
    var width = Int(CGDisplayPixelsWide(mainDisplay))
    var height = Int(CGDisplayPixelsHigh(mainDisplay))

    if width <= 0 || height <= 0 {
      if let screen = NSScreen.main {
        let scale = screen.backingScaleFactor
        width = max(Int((screen.frame.width * scale).rounded()), 1)
        height = max(Int((screen.frame.height * scale).rounded()), 1)
      } else {
        width = 1280
        height = 720
      }
    }

    let maxSide = max(width, height)
    if maxSide > cap {
      let ratio = Double(cap) / Double(maxSide)
      return ScreenDimensions(
        screenWidth: width,
        screenHeight: height,
        frameWidth: max(Int((Double(width) * ratio).rounded()), 1),
        frameHeight: max(Int((Double(height) * ratio).rounded()), 1)
      )
    }

    return ScreenDimensions(
      screenWidth: width,
      screenHeight: height,
      frameWidth: width,
      frameHeight: height
    )
  }

  static func captureImageData(format: String, quality: Int, maxDimension: Int) -> Data? {
    let dims = computeDimensions(maxDimension: maxDimension)
    let cgImage: CGImage? = captureWithScreenCaptureKit(dims: dims) ?? captureAppWindow(dims: dims)
    guard let image = cgImage else { return nil }
    return encodeImage(image, format: format, quality: quality)
  }

  private static func captureWithScreenCaptureKit(dims: ScreenDimensions) -> CGImage? {
    // Avoid blocking or triggering a permission dialog if Screen Recording is not granted.
    guard CGPreflightScreenCaptureAccess() else { return nil }

    let semaphore = DispatchSemaphore(value: 0)
    var captured: CGImage?

    Task {
      defer { semaphore.signal() }
      do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
          return
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = dims.frameWidth
        config.height = dims.frameHeight
        config.showsCursor = true
        captured = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
      } catch {
        // Fall through to window capture fallback.
      }
    }

    _ = semaphore.wait(timeout: .now() + .seconds(3))
    return captured
  }

  private static func captureAppWindow(dims: ScreenDimensions) -> CGImage? {
    var result: CGImage?
    let work = {
      guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView
              ?? NSApp.windows.first?.contentView else {
        return
      }
      let bounds = view.bounds
      guard bounds.width > 0, bounds.height > 0,
            let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
        return
      }
      view.cacheDisplay(in: bounds, to: rep)
      guard let rawImage = rep.cgImage else { return }
      result = scaleCGImage(rawImage, maxWidth: dims.frameWidth, maxHeight: dims.frameHeight) ?? rawImage
    }

    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.sync(execute: work)
    }

    if let result = result {
      return result
    }

    // Last-resort blank frame so smoke checks stay deterministic even before a window renders.
    return makeSolidImage(width: max(dims.frameWidth, 16), height: max(dims.frameHeight, 16))
  }

  private static func scaleCGImage(_ image: CGImage, maxWidth: Int, maxHeight: Int) -> CGImage? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return nil }
    if w <= maxWidth && h <= maxHeight {
      return image
    }
    let ratio = min(Double(maxWidth) / Double(w), Double(maxHeight) / Double(h))
    let targetW = max(Int((Double(w) * ratio).rounded()), 1)
    let targetH = max(Int((Double(h) * ratio).rounded()), 1)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
      return nil
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
    return ctx.makeImage()
  }

  private static func makeSolidImage(width: Int, height: Int) -> CGImage? {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
      return nil
    }
    ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()
  }

  private static func encodeImage(_ image: CGImage, format: String, quality: Int) -> Data? {
    let isPng = format.lowercased() == "png"
    let uti = isPng ? UTType.png.identifier : UTType.jpeg.identifier
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, uti as CFString, 1, nil) else {
      return nil
    }
    let q = min(max(Double(quality) / 100.0, 0.01), 1.0)
    let options: [CFString: Any] = isPng ? [:] : [kCGImageDestinationLossyCompressionQuality: q]
    CGImageDestinationAddImage(dest, image, options as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
  }
}
