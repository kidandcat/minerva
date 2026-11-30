import FlutterMacOS
import ImageIO
import UniformTypeIdentifiers

/// Re-encodes the images tool results carry before a brain gets them (lib/mcp/tool_images.dart).
///
/// Method channel `minerva/image`:
///   jpeg {data, quality}   -> JPEG bytes of the same pixels, or nil when the image has
///                             transparency (a JPEG would paint it over a guessed background)
///                             or is not an image
final class ImageCodec: NSObject {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "minerva/image", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { call, result in
      guard call.method == "jpeg", let args = call.arguments as? [String: Any],
        let data = (args["data"] as? FlutterStandardTypedData)?.data
      else {
        result(FlutterMethodNotImplemented)
        return
      }
      let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.8
      DispatchQueue.global(qos: .userInitiated).async {
        let jpeg = Self.jpeg(data, quality: quality)
        DispatchQueue.main.async { result(jpeg.map { FlutterStandardTypedData(bytes: $0) }) }
      }
    }
  }

  /// [data] (any image) as JPEG at the same size, or nil when it has transparency.
  static func jpeg(_ data: Data, quality: Double) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      opaque(image)
    else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }

  /// Whether every pixel of [image] is opaque (it may still carry an alpha channel).
  private static func opaque(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return true
    default: break
    }
    let w = image.width, h = image.height
    guard w > 0, h > 0,
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
    for i in stride(from: 3, to: w * h * 4, by: 4) where pixels[i] != 255 {
      return false
    }
    return true
  }
}
