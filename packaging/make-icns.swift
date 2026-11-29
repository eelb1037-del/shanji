// make-icns.swift — 旧式 icns 组装(仅 ic07/ic08/ic09)
// 为什么不用 iconutil:macOS 26 对含 @2x(ic10~ic14)的新式 icns 套用新图标外观管线,
// 给带透明形状的图标自动加白色玻璃底板;旧式极简块集(与 MDReader.icns 相同结构)则原样渲染。
// 用法: make-icns <icon-1024.png> <out.icns>
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let src = args.count > 1 ? args[1] : "packaging/icon-1024.png"
let out = args.count > 2 ? args[2] : "packaging/AppIcon.icns"

func scaledPNG(_ size: Int) -> Data? {
  let isrc = CGImageSourceCreateWithURL(URL(fileURLWithPath: src) as CFURL, nil)!
  let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceThumbnailMaxPixelSize: size,
                               kCGImageSourceCreateThumbnailWithTransform: false]
  guard let img = CGImageSourceCreateThumbnailAtIndex(isrc, 0, opts as CFDictionary) else { return nil }
  let d = NSMutableData()
  guard let dest = CGImageDestinationCreateWithData(d, UTType.png.identifier as CFString, 1, nil) else { return nil }
  CGImageDestinationAddImage(dest, img, nil)
  guard CGImageDestinationFinalize(dest) else { return nil }
  return d as Data
}

func be32(_ v: Int) -> Data {
  Data([UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)])
}

var chunks: [(String, Data)] = []
for (type, size) in [("ic07", 128), ("ic08", 256), ("ic09", 512)] {
  guard let d = scaledPNG(size) else { fatalError("缩放失败 \(size)") }
  chunks.append((type, d))
}

var total = 8
for (_, d) in chunks { total += d.count + 8 }

var data = Data("icns".utf8) + be32(total)
for (type, d) in chunks {
  data += Data(type.utf8) + be32(d.count + 8) + d
}
try! data.write(to: URL(fileURLWithPath: out))
print("made \(out) (\(total) bytes)")
