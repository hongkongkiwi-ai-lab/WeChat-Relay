#!/usr/bin/env bash
set -euo pipefail

# Builds a native macOS WeChatDesktop.app bundle with Info.plist, generated .icns icon,
# ad-hoc codesign, and optional DMG installer.
#
# Usage:
#   ./scripts/bundle-desktop-app.sh [--install] [--dmg]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PKG="$ROOT_DIR/apps/WeChatDesktop"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/WeChatDesktop.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

INSTALL_TO_APPS=false
BUILD_DMG=false
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_TO_APPS=true ;;
    --dmg) BUILD_DMG=true ;;
  esac
done

echo "==> Building WeChatDesktop (release)..."
(cd "$APP_PKG" && swift build -c release)
BIN_PATH="$APP_PKG/.build/release/WeChatDesktop"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: Binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Creating $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/WeChatDesktop"
chmod +x "$MACOS_DIR/WeChatDesktop"

# Generate a distinct WeChat Relay AppIcon.icns using CoreGraphics via Swift
echo "==> Generating distinct WeChat Relay AppIcon.icns..."
ICONSET="$DIST_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"

swift - "$ICONSET" <<'SWIFT'
import AppKit
import Foundation

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

func drawIcon(size: Int) -> Data {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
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
    ), let gctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create bitmap graphics context")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    let ctx = gctx.cgContext

    // Distinct macOS squircle with Deep Teal-Emerald -> Dark Slate gradient
    // (clearly WeChat-family, yet unmistakable from official bright lime WeChat)
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.22, yRadius: s * 0.22)
    path.addClip()

    let colors = [
        NSColor(red: 0.05, green: 0.68, blue: 0.56, alpha: 1.0).cgColor,
        NSColor(red: 0.06, green: 0.36, blue: 0.44, alpha: 1.0).cgColor,
        NSColor(red: 0.06, green: 0.18, blue: 0.29, alpha: 1.0).cgColor,
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: rect.maxX, y: rect.maxY),
        end: CGPoint(x: rect.minX, y: rect.minY),
        options: []
    )

    // Subtle glossy rim highlight
    NSColor.white.withAlphaComponent(0.20).setStroke()
    path.lineWidth = max(1.0, s * 0.015)
    path.stroke()

    // Back chat bubble (mint-cyan tint, upper-left)
    NSColor(red: 0.62, green: 0.96, blue: 0.88, alpha: 0.92).setFill()
    let b1 = NSBezierPath(ovalIn: CGRect(x: s * 0.17, y: s * 0.40, width: s * 0.46, height: s * 0.36))
    b1.fill()

    // Front chat bubble (crisp white, lower-right)
    NSColor.white.withAlphaComponent(0.98).setFill()
    let b2 = NSBezierPath(ovalIn: CGRect(x: s * 0.38, y: s * 0.22, width: s * 0.42, height: s * 0.33))
    b2.fill()

    // Front bubble eyes (deep teal)
    NSColor(red: 0.06, green: 0.32, blue: 0.40, alpha: 1.0).setFill()
    let eyeR = s * 0.036
    NSBezierPath(ovalIn: CGRect(x: s * 0.51 - eyeR, y: s * 0.385 - eyeR, width: eyeR * 2, height: eyeR * 2)).fill()
    NSBezierPath(ovalIn: CGRect(x: s * 0.67 - eyeR, y: s * 0.385 - eyeR, width: eyeR * 2, height: eyeR * 2)).fill()

    // Distinct Relay Signal Waves radiating from top-right (beacon dot + 2 curved arcs)
    let waveCenter = CGPoint(x: s * 0.64, y: s * 0.64)
    let waveColor = NSColor(red: 0.42, green: 0.98, blue: 0.78, alpha: 1.0)
    waveColor.setFill()

    // Beacon dot
    let dotR = s * 0.032
    NSBezierPath(ovalIn: CGRect(x: waveCenter.x - dotR, y: waveCenter.y - dotR, width: dotR * 2, height: dotR * 2)).fill()

    // Inner & outer signal arcs (12° to 78° in AppKit bottom-left coordinates = upper-right quadrant)
    for (radiusFactor, alpha) in [(0.115, 0.95), (0.195, 0.72)] as [(CGFloat, CGFloat)] {
        NSColor(red: 0.42, green: 0.98, blue: 0.78, alpha: alpha).setStroke()
        let arc = NSBezierPath()
        arc.appendArc(
            withCenter: waveCenter,
            radius: s * radiusFactor,
            startAngle: 12,
            endAngle: 78,
            clockwise: false
        )
        arc.lineWidth = max(1.5, s * 0.042)
        arc.lineCapStyle = .round
        arc.stroke()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (sz, name) in sizes {
    let data = drawIcon(size: sz)
    let url = URL(fileURLWithPath: iconsetPath).appendingPathComponent(name)
    try data.write(to: url)
}
SWIFT

iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"
rm -rf "$ICONSET"

APP_VERSION="$(awk -F'"' '/^version[[:space:]]*=/{print $2; exit}' "$ROOT_DIR/Cargo.toml")"
APP_VERSION="${APP_VERSION:-0.2.0}"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>WeChat Relay</string>
    <key>CFBundleExecutable</key>
    <string>WeChatDesktop</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.hongkongkiwi.wechat-relay.desktop</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>WeChatDesktop</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>WeChatDesktop needs microphone access to record and send voice messages.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>WeChatDesktop discovers local WeChat Relay servers on your network via Bonjour.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_wechat-relay._tcp</string>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST

echo "==> Ad-hoc code signing $APP_BUNDLE..."
codesign --force --sign - "$APP_BUNDLE"

if [[ "$BUILD_DMG" == "true" ]]; then
  DMG_PATH="$DIST_DIR/WeChatDesktop.dmg"
  DMG_STAGING="$DIST_DIR/dmg_staging"
  echo "==> Creating DMG at $DMG_PATH..."
  rm -rf "$DMG_STAGING" "$DMG_PATH"
  mkdir -p "$DMG_STAGING"
  cp -R "$APP_BUNDLE" "$DMG_STAGING/WeChatDesktop.app"
  ln -s /Applications "$DMG_STAGING/Applications"
  for attempt in 1 2 3; do
    if hdiutil create -volname "WeChatDesktop" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH"; then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      rm -rf "$DMG_STAGING"
      exit 1
    fi
    echo "hdiutil busy, retrying ($attempt/3)..."
    sleep 3
  done
  rm -rf "$DMG_STAGING"
fi

if [[ "$INSTALL_TO_APPS" == "true" ]]; then
  echo "==> Installing to /Applications/WeChatDesktop.app..."
  rm -rf "/Applications/WeChatDesktop.app"
  cp -R "$APP_BUNDLE" "/Applications/WeChatDesktop.app"
fi

echo "==> Done: $APP_BUNDLE"
