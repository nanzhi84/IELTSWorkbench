#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_PKG_DIR/.." && pwd)"

CONFIG="release"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            CONFIG="debug"
            shift
            ;;
        --release)
            CONFIG="release"
            shift
            ;;
        -c|--configuration)
            CONFIG="${2:-release}"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--release | --debug | -c <release|debug>] (optional env: BUNDLE_ID=...)"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

APP_NAME="IELTSWorkbench"
BUNDLE_ID="${BUNDLE_ID:-io.github.nanzhi84.IELTSWorkbench}"
DISPLAY_NAME="IELTS Workbench"
DIST_DIR="$REPO_ROOT/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building ${APP_NAME} (${CONFIG})..."
SWIFT_BUILD_FLAGS=()
if [[ "$CONFIG" == "release" ]]; then
    SWIFT_BUILD_FLAGS+=(-Xswiftc -Osize -Xswiftc -cross-module-optimization -Xlinker -dead_strip)
fi
swift build -c "$CONFIG" --package-path "$APP_PKG_DIR" --product "$APP_NAME" ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"}

BIN_DIR="$(swift build -c "$CONFIG" --package-path "$APP_PKG_DIR" ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"} --show-bin-path)"
EXECUTABLE_SRC="$BIN_DIR/$APP_NAME"
if [[ ! -x "$EXECUTABLE_SRC" ]]; then
    echo "Error: Built executable not found at $EXECUTABLE_SRC" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
if [[ "$CONFIG" == "release" ]]; then
    echo "==> Stripping local symbols from Release binary..."
    strip -x "$MACOS_DIR/$APP_NAME"
fi

# Copy SwiftPM resource bundles into Contents/Resources/ (first candidate checked by Bundle.module in .app bundles)
shopt -s nullglob
BUNDLES=("$BIN_DIR"/*.bundle)
shopt -u nullglob

if [[ ${#BUNDLES[@]} -eq 0 ]]; then
    echo "Error: No SwiftPM *.bundle resources found in $BIN_DIR" >&2
    exit 1
fi

for bundle_path in "${BUNDLES[@]}"; do
    bundle_base="$(basename "$bundle_path")"
    ditto "$bundle_path" "$RESOURCES_DIR/$bundle_base"
done

# Verify KoolearnCaptureBridge.js is present inside the packaged IELTSWeb resource bundle
BRIDGE_FOUND="$(find "$RESOURCES_DIR" -name "KoolearnCaptureBridge.js" -type f | head -n 1 || true)"
if [[ -z "$BRIDGE_FOUND" ]]; then
    echo "Error: KoolearnCaptureBridge.js missing inside packaged bundle resources ($RESOURCES_DIR)" >&2
    exit 1
fi

# Verify Geist static and variable fonts are present inside the packaged IELTSViews resource bundle
GEIST_REGULAR_FOUND="$(find "$RESOURCES_DIR" -name "Geist-Regular.ttf" -type f | head -n 1 || true)"
GEIST_VARIABLE_FOUND="$(find "$RESOURCES_DIR" -name 'Geist\[wght\].ttf' -type f | head -n 1 || true)"
if [[ -z "$GEIST_REGULAR_FOUND" || -z "$GEIST_VARIABLE_FOUND" ]]; then
    echo "Error: Geist font resources missing inside packaged bundle resources ($RESOURCES_DIR)" >&2
    exit 1
fi

# Generate minimalist macOS AppIcon.icns deterministically
generate_app_icon() {
    local output_icns="$1"
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' RETURN

    local base_png="$tmp_dir/icon_1024.png"
    local iconset_dir="$tmp_dir/AppIcon.iconset"
    mkdir -p "$iconset_dir"

    /usr/bin/swift - "$base_png" <<'SWIFT'
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else { exit(1) }
let outPath = CommandLine.arguments[1]
let size: CGFloat = 1024

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

// Transparent outer canvas with macOS Big Sur / Sonoma standard icon inset (~100px margin)
cg.clear(CGRect(x: 0, y: 0, width: size, height: size))
let inset: CGFloat = 96
let cardRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius: CGFloat = 188
let squircle = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// Subtle drop shadow + clean deep neutral graphite-to-obsidian vertical gradient
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -14), blur: 36, color: NSColor.black.withAlphaComponent(0.28).cgColor)
cg.addPath(squircle)
cg.setFillColor(NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0).cgColor)
cg.fillPath()
cg.restoreGState()

cg.saveGState()
cg.addPath(squircle)
cg.clip()

let colors = [
    NSColor(srgbRed: 0.15, green: 0.16, blue: 0.19, alpha: 1.0).cgColor,
    NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).cgColor,
] as CFArray
if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(
        gradient,
        start: CGPoint(x: size / 2, y: cardRect.maxY),
        end: CGPoint(x: size / 2, y: cardRect.minY),
        options: []
    )
}

// Minimalist ascending 4-skill band bars (subtle Apple System Blue accent on final bar)
let barWidth: CGFloat = 76
let barGap: CGFloat = 46
let totalBarsWidth = barWidth * 4 + barGap * 3
let startX = (size - totalBarsWidth) / 2
let baseY: CGFloat = 290
let heights: [CGFloat] = [210, 300, 260, 410]
let barColors: [NSColor] = [
    NSColor.white.withAlphaComponent(0.45),
    NSColor.white.withAlphaComponent(0.92),
    NSColor.white.withAlphaComponent(0.65),
    NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1.0),
]

for idx in 0..<4 {
    let x = startX + CGFloat(idx) * (barWidth + barGap)
    let h = heights[idx]
    let barRect = CGRect(x: x, y: baseY, width: barWidth, height: h)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 22, cornerHeight: 22, transform: nil)
    cg.addPath(barPath)
    cg.setFillColor(barColors[idx].cgColor)
    cg.fillPath()
}

// Subtle inner hairline highlight
cg.addPath(squircle)
cg.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
cg.setLineWidth(4)
cg.strokePath()
cg.restoreGState()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
try pngData.write(to: URL(fileURLWithPath: outPath))
SWIFT

    local sizes=(16 32 128 256 512)
    for sz in "${sizes[@]}"; do
        sips -z "$sz" "$sz" "$base_png" --out "$iconset_dir/icon_${sz}x${sz}.png" >/dev/null
        local dbl=$((sz * 2))
        sips -z "$dbl" "$dbl" "$base_png" --out "$iconset_dir/icon_${sz}x${sz}@2x.png" >/dev/null
    done

    iconutil -c icns "$iconset_dir" -o "$output_icns"
}

echo "==> Generating AppIcon.icns..."
generate_app_icon "$RESOURCES_DIR/AppIcon.icns"

echo "==> Writing Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.education</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>用于在雅思口语练习中测试和录制你的口语回答。</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoadsInWebContent</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Ad-hoc code signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Done: ${APP_BUNDLE}"
echo "    Bridge resource: ${BRIDGE_FOUND}"
