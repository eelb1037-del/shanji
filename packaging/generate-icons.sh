#!/bin/bash
# generate-icons.sh — 从两张源图生成全套图标(可重复执行,结果可复现)
#
#   packaging/icon-source.png        运行态(暗金):程序坞里「正在运行」时显示
#     → packaging/icon-1024.png      圆角 + 留边后的 1024 图
#     → packaging/DockIcon-512.png   AppDelegate 启动时用 NSApp.applicationIconImage 设置
#   packaging/icon-quit-source.png   退出态(亮色):程序坞「未运行」与访达里显示
#     → packaging/icon-quit-1024.png
#     → packaging/AppIcon3.icns      旧式 icns(见 make-icns.swift:macOS 26+ 不给旧式块集套玻璃底板)
#
# 两张源图是 1254² 的不透明方图。主体占画布 92%(BODY=940/1024),四周留一圈透明呼吸边,
# 和系统图标摆在一起不显得挤;圆角半径 210(相对主体 ~22%),贴近系统图标。
# 只依赖 Xcode 命令行工具与系统自带的 sips。
set -euo pipefail
cd "$(dirname "$0")/.."

CANVAS=1024
BODY=940
RADIUS=210

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PACKAGING=packaging

# 圆角蒙版:把方图裁成圆角矩形(输出同尺寸,四角透明)
cat > "$TMP/round.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
// round <输入.png> <输出.png> <圆角半径>
let a = CommandLine.arguments
let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: a[1]) as CFURL, nil)!
let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
let radius = CGFloat(Double(a[3])!)
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
ctx.clear(rect)
ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
ctx.clip()
ctx.draw(img, in: rect)
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
CGImageDestinationFinalize(dest)
SWIFT

# 合成:把圆角图缩进画布中央,四周留透明边
cat > "$TMP/compose.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
// compose <圆角图.png> <输出.png> <画布> <主体>
let a = CommandLine.arguments
let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: a[1]) as CFURL, nil)!
let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
let canvas = Int(a[3])!, body = Int(a[4])!
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high
let inset = CGFloat((canvas - body) / 2)
ctx.draw(img, in: CGRect(x: inset, y: inset, width: CGFloat(body), height: CGFloat(body)))
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
CGImageDestinationFinalize(dest)
SWIFT
swiftc "$TMP/round.swift" -o "$TMP/round"
swiftc "$TMP/compose.swift" -o "$TMP/compose"

# 圆角半径换算到源图的尺寸上,缩放后正好是画布上的 210
make_1024() { # make_1024 <源图> <输出 1024 图>
  local SRC_SIZE
  SRC_SIZE=$(sips -g pixelWidth "$1" | awk '/pixelWidth/ { print $2 }')
  local SRC_RADIUS=$(( SRC_SIZE * RADIUS / BODY ))
  "$TMP/round" "$1" "$TMP/rounded.png" "$SRC_RADIUS"
  "$TMP/compose" "$TMP/rounded.png" "$2" "$CANVAS" "$BODY"
  echo "已生成 $2(源图 ${SRC_SIZE}²,圆角半径 ${SRC_RADIUS})"
}

make_1024 "$PACKAGING/icon-source.png" "$PACKAGING/icon-1024.png"
make_1024 "$PACKAGING/icon-quit-source.png" "$PACKAGING/icon-quit-1024.png"
sips -z 512 512 "$PACKAGING/icon-1024.png" --out "$PACKAGING/DockIcon-512.png" >/dev/null
echo "已生成 $PACKAGING/DockIcon-512.png"
# 鸿蒙侧图标统一用 192x192 PNG（避免把 1024 原图多份打包进 HAP）
sips -z 192 192 "$PACKAGING/icon-1024.png" --out "$TMP/icon-192.png" >/dev/null
for target in \
  "harmony/AppScope/resources/base/media/app_icon.png" \
  "harmony/entry/src/main/resources/base/media/start_icon.png" \
  "harmony/entry/src/main/resources/rawfile/www/icons/icon-192.png"; do
  cp "$TMP/icon-192.png" "$target"
done
echo "已同步 3 份 HarmonyOS 192x192 图标"
swiftc "$PACKAGING/make-icns.swift" -o "$TMP/make-icns"
"$TMP/make-icns" "$PACKAGING/icon-quit-1024.png" "$PACKAGING/AppIcon3.icns"
