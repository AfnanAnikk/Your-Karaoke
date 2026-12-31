#!/bin/bash
set -euo pipefail

EXEC_NAME="KaraokeMemo"
APP_NAME="Your Karaoke"
BUNDLE_ID="com.local.yourkaraoke"
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJECT_DIR/.build/release"
APP_BUNDLE="$PROJECT_DIR/$APP_NAME.app"
ICONSET_DIR="$PROJECT_DIR/.build/AppIcon.iconset"
ICON_SOURCE="$PROJECT_DIR/Resources/icon_glyph_transparent.png"

echo "1/4 Building release binary..."
swift build -c release --package-path "$PROJECT_DIR" \
  --disable-sandbox \
  --cache-path /tmp/swiftpm-cache \
  --config-path /tmp/swiftpm-config \
  --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache \
  -Xbuild-tools-swiftc -module-cache-path -Xbuild-tools-swiftc /tmp/clang-module-cache

echo "2/4 Masking app icon to official macOS 824/1024 squircle grid..."
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift -module-cache-path /tmp/clang-module-cache - <<'SWIFT_ICON' "$ICON_SOURCE" "$ICONSET_DIR"
import AppKit
import Foundation

let srcURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outDir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)

guard let sourceImage = NSImage(contentsOf: srcURL) else {
    fatalError("Failed to load icon source at \(srcURL.path)")
}

func makeMacOSSquirclePath(in rect: CGRect, steps: Int = 256) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2.0
    let b = rect.height / 2.0
    let cx = rect.midX
    let cy = rect.midY
    let n: CGFloat = 5.0
    let inv = 2.0 / n

    for i in 0...steps {
        let theta = CGFloat(i) / CGFloat(steps) * 2.0 * .pi
        let ct = cos(theta)
        let st = sin(theta)
        let x = cx + (ct >= 0 ? 1 : -1) * a * pow(abs(ct), inv)
        let y = cy + (st >= 0 ? 1 : -1) * b * pow(abs(st), inv)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    nsCtx.imageInterpolation = .high
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    let inset = s * (100.0 / 1024.0)
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2.0, height: s - inset * 2.0)
    let squircle = makeMacOSSquirclePath(in: rect)

    ctx.saveGState()
    if size >= 32 {
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * (10.0 / 1024.0)),
            blur: s * (18.0 / 1024.0),
            color: NSColor.black.withAlphaComponent(0.32).cgColor
        )
    }
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(squircle)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    ctx.setFillColor(CGColor(srgbRed: 107.0 / 255.0, green: 66.0 / 255.0, blue: 254.0 / 255.0, alpha: 1.0))
    ctx.fill(rect)

    let zoom: CGFloat = 0.80
    let drawW = rect.width * zoom
    let drawH = rect.height * zoom
    let drawRect = CGRect(
        x: rect.midX - drawW / 2.0,
        y: rect.midY - drawH / 2.0,
        width: drawW,
        height: drawH
    )
    sourceImage.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.10).cgColor)
    ctx.setLineWidth(max(0.5, s * (1.2 / 1024.0)))
    ctx.strokePath()
    ctx.restoreGState()

    nsCtx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in sizes {
    let data = renderIcon(size: px)
    try data.write(to: outDir.appendingPathComponent(name))
}
SWIFT_ICON

python3 - "$ICONSET_DIR" "$PROJECT_DIR/.build/AppIcon.icns" <<'PY_ICNS'
import os, struct, sys

iconset_dir, out_path = sys.argv[1], sys.argv[2]
entries = [
    ("icp4", "icon_16x16.png"),
    ("ic11", "icon_16x16@2x.png"),
    ("icp5", "icon_32x32.png"),
    ("ic12", "icon_32x32@2x.png"),
    ("ic07", "icon_128x128.png"),
    ("ic13", "icon_128x128@2x.png"),
    ("ic08", "icon_256x256.png"),
    ("ic14", "icon_256x256@2x.png"),
    ("ic09", "icon_512x512.png"),
    ("ic10", "icon_512x512@2x.png"),
]
chunks = bytearray()
for ostype, filename in entries:
    with open(os.path.join(iconset_dir, filename), "rb") as f:
        data = f.read()
    chunks += ostype.encode("ascii")
    chunks += struct.pack(">I", 8 + len(data))
    chunks += data
with open(out_path, "wb") as f:
    f.write(b"icns")
    f.write(struct.pack(">I", 8 + len(chunks)))
    f.write(chunks)
PY_ICNS

echo "3/4 Assembling $APP_NAME.app bundle..."
rm -rf "$APP_BUNDLE" "$PROJECT_DIR/KaraokeMemo.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_DIR/$EXEC_NAME" "$APP_BUNDLE/Contents/MacOS/$EXEC_NAME"
cp "$PROJECT_DIR/.build/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
chmod +x "$APP_BUNDLE/Contents/MacOS/$EXEC_NAME"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${EXEC_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Your Karaoke needs microphone access to record your vocals and apply local reverb, noise gating, and backing-track echo cancellation.</string>
</dict>
</plist>
EOF

echo "4/4 Ad-hoc signing $APP_NAME.app..."
codesign --force --deep --sign - "$APP_BUNDLE"
echo "Built: $APP_BUNDLE"
