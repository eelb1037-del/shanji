// make-icon.swift — 闪记图标:擎天柱八角装甲(与 mdreader 同源八角透明版)+ S + 钢笔徽章
// 用法: make-icon [base.png] [out.png]
// 底图必须用 optimus-base.png(八角装甲 + 白描边 + 四角透明):macOS 对 Dock 砖块的
// 玻璃底板判定取决于 128px(ic07)图稿的形状——满铺方形的图稿会被套白色玻璃底板,
// 只有"已成形"的八角透明图稿才按原样渲染(与 md-reader Dock 观感一致)。
// mdreader-icns-512.png(icns 里提取的满铺方形)只能留档,不能当底图。
import CoreGraphics
import Foundation
import ImageIO
import AppKit
import UniformTypeIdentifiers

let args = CommandLine.arguments
let basePath = args.count > 1 ? args[1] : "packaging/optimus-base.png"
let outPath = args.count > 2 ? args[2] : "packaging/icon-1024.png"

let baseSrc = CGImageSourceCreateWithURL(URL(fileURLWithPath: basePath) as CFURL, nil)!
let base = CGImageSourceCreateImageAtIndex(baseSrc, 0, nil)!

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8,
                    bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
// 单次原尺寸绘制:八角照片 + 自带白色描边,四角保留透明。
// (历史注:曾试过"放大铺满方形避免玻璃底板"与"压低二进制 SDK 版本",均无效;
// 白底板的真正开关是 ic07 图稿形状——方形会被套底板,八角透明则原样渲染。)
ctx.draw(base, in: CGRect(x: 0, y: 0, width: S, height: S))

let dark = CGColor(srgbRed: 0.21, green: 0.23, blue: 0.25, alpha: 1)
let white = CGColor(srgbRed: 0.95, green: 0.96, blue: 0.97, alpha: 1)
let frameDark = CGColor(srgbRed: 0.16, green: 0.19, blue: 0.22, alpha: 0.85)

// 与 md-reader 相同的八角装甲板路径(1024 坐标系)
func octagonPath(_ inset: CGFloat) -> CGPath {
  let k = (1024 - 2 * inset) / 1024
  func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    let cx: CGFloat = 512, cy: CGFloat = 512
    return CGPoint(x: cx + (x - cx) * k, y: S - (cy + (y - cy) * k))
  }
  let p = CGMutablePath()
  p.move(to: pt(184, 0))
  p.addLine(to: pt(840, 0))
  p.addQuadCurve(to: pt(881, 17), control: pt(864, 0))
  p.addLine(to: pt(1007, 143))
  p.addQuadCurve(to: pt(1024, 184), control: pt(1024, 160))
  p.addLine(to: pt(1024, 840))
  p.addQuadCurve(to: pt(1007, 881), control: pt(1024, 864))
  p.addLine(to: pt(881, 1007))
  p.addQuadCurve(to: pt(840, 1024), control: pt(864, 1024))
  p.addLine(to: pt(184, 1024))
  p.addQuadCurve(to: pt(143, 1007), control: pt(160, 1024))
  p.addLine(to: pt(17, 881))
  p.addQuadCurve(to: pt(0, 840), control: pt(0, 864))
  p.addLine(to: pt(0, 184))
  p.addQuadCurve(to: pt(17, 143), control: pt(0, 160))
  p.addLine(to: pt(143, 17))
  p.addQuadCurve(to: pt(184, 0), control: pt(160, 0))
  p.closeSubpath()
  return p
}

// ---------- 新徽章:盖住原 M↓ 徽章(中心 CG (512,196),原 scale 0.34,略放大以全覆盖) ----------
let s2: CGFloat = 0.345
ctx.saveGState()
ctx.translateBy(x: 512 - 512 * s2, y: 196 - 512 * s2)
ctx.scaleBy(x: s2, y: s2)
ctx.addPath(octagonPath(0))
ctx.setFillColor(white)
ctx.fillPath()
ctx.setStrokeColor(frameDark)
ctx.setLineWidth(24)
ctx.strokePath()
ctx.restoreGState()

// 屏幕坐标(y 向下)→ CG 坐标(y 向上)
func P(_ x: CGFloat, _ yScreen: CGFloat) -> CGPoint { CGPoint(x: x, y: 1024 - yScreen) }

// ---------- S(圆角粗体,AppKit 文本绘制)----------
let fontSize: CGFloat = 195
let systemHeavy = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
let rounded: NSFont
if let desc = systemHeavy.fontDescriptor.withDesign(.rounded),
   let f = NSFont(descriptor: desc, size: fontSize) {
  rounded = f
} else {
  rounded = systemHeavy
}
let sCenterScreen = P(435, 840)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
let astr = NSAttributedString(string: "S", attributes: [
  .font: rounded,
  .foregroundColor: NSColor(cgColor: dark)!
])
let strSize = astr.size()
astr.draw(at: CGPoint(x: sCenterScreen.x - strSize.width / 2,
                      y: sCenterScreen.y - rounded.capHeight / 2))
NSGraphicsContext.restoreGraphicsState()

// ---------- 钢笔(对角 45°,笔尖朝右下)----------
ctx.saveGState()
let tip = P(580, 900)          // 笔尖落点(屏幕坐标)
ctx.translateBy(x: tip.x, y: tip.y)
ctx.rotate(by: -CGFloat.pi / 4) // 笔身本地朝 CG +y,旋转后指向屏幕右下
let k: CGFloat = 0.62
ctx.scaleBy(x: k, y: k)

// 笔身:粗圆头线条
let body = CGMutablePath()
body.move(to: CGPoint(x: 0, y: 84))
body.addLine(to: CGPoint(x: 0, y: 250))
ctx.addPath(body)
ctx.setStrokeColor(dark)
ctx.setLineWidth(64)
ctx.setLineCap(.round)
ctx.strokePath()

// 笔帽分隔线(白色,制造金属件感)
let capline = CGMutablePath()
capline.move(to: CGPoint(x: -31, y: 218))
capline.addLine(to: CGPoint(x: 31, y: 218))
ctx.addPath(capline)
ctx.setStrokeColor(white)
ctx.setLineWidth(9)
ctx.strokePath()

// 笔尖(导航尖):三角形填充
let nib = CGMutablePath()
nib.move(to: CGPoint(x: 0, y: 0))
nib.addLine(to: CGPoint(x: -34, y: 90))
nib.addLine(to: CGPoint(x: 34, y: 90))
nib.closeSubpath()
ctx.addPath(nib)
ctx.setFillColor(dark)
ctx.fillPath()

// 笔缝(白色细线,从尖端向内)
let slit = CGMutablePath()
slit.move(to: CGPoint(x: 0, y: 16))
slit.addLine(to: CGPoint(x: 0, y: 62))
ctx.addPath(slit)
ctx.setStrokeColor(white)
ctx.setLineWidth(8)
ctx.setLineCap(.round)
ctx.strokePath()

ctx.restoreGState()

// ---------- 输出 ----------
let out = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL,
                                           UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, out, nil)
CGImageDestinationFinalize(dest)
print("made \(outPath)")
