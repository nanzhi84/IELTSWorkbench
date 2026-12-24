#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_PKG_DIR/.." && pwd)"

CONFIG="release"
APP_VERSION="${APP_VERSION:-1.0.0}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) CONFIG="debug"; shift ;;
        --release) CONFIG="release"; shift ;;
        -c|--configuration)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: $1 requires a configuration value (release or debug)" >&2
                exit 1
            fi
            CONFIG="$2"; shift 2 ;;
        --version)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: --version requires a semantic version value (e.g. 1.2.3)" >&2
                exit 1
            fi
            APP_VERSION="$2"; shift 2 ;;
        --version=*)
            APP_VERSION="${1#*=}"; shift ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--release | --debug | -c <release|debug>] [--version <semver>] (optional env: APP_VERSION=..., BUNDLE_ID=..., CODESIGN_IDENTITY=...)"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$APP_VERSION" == *$'\n'* ]]; then
    echo "Error: Invalid APP_VERSION '${APP_VERSION}'. Expected strict numeric semantic version (e.g. 1.2.3)." >&2
    exit 1
fi

APP_NAME="IELTSWorkbench"
BUNDLE_ID="${BUNDLE_ID:-io.github.nanzhi84.IELTSWorkbench}"
DEFAULT_CODESIGN_IDENTITY="IELTSWorkbench Local Dev"
ENTITLEMENTS_FILE="$SCRIPT_DIR/IELTSWorkbench.entitlements"
DISPLAY_NAME="IELTS Workbench"
APP_BUNDLE="$REPO_ROOT/dist/${APP_NAME}.app"
DSYM_BUNDLE="$REPO_ROOT/dist/${APP_NAME}.app.dSYM"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

resolve_git_metadata() {
    local sha count
    if sha="$(git -C "$REPO_ROOT" rev-parse --short=12 HEAD 2>/dev/null)" && [[ -n "$sha" ]]; then
        if [[ -n "$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null || true)" ]]; then
            GIT_SHA="${sha}-dirty"
        else
            GIT_SHA="$sha"
        fi
    else
        GIT_SHA="unknown"
    fi

    if count="$(git -C "$REPO_ROOT" rev-list --count HEAD 2>/dev/null)" && [[ "$count" =~ ^[0-9]+$ ]] && [[ "$count" -gt 0 ]]; then
        BUILD_NUMBER="$count"
    else
        BUILD_NUMBER="1"
    fi
}
resolve_git_metadata

echo "==> Building ${APP_NAME} v${APP_VERSION} (${CONFIG}, build=${BUILD_NUMBER}, git=${GIT_SHA})..."
SWIFT_BUILD_FLAGS=(-Xswiftc -warnings-as-errors)
if [[ "$CONFIG" == "release" ]]; then
    SWIFT_BUILD_FLAGS+=(-Xswiftc -Osize -Xswiftc -cross-module-optimization -Xswiftc -g -Xlinker -dead_strip)
fi
swift build -c "$CONFIG" --package-path "$APP_PKG_DIR" --product "$APP_NAME" ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"}

BIN_DIR="$(swift build -c "$CONFIG" --package-path "$APP_PKG_DIR" ${SWIFT_BUILD_FLAGS[@]+"${SWIFT_BUILD_FLAGS[@]}"} --show-bin-path)"
EXECUTABLE_SRC="$BIN_DIR/$APP_NAME"
[[ -x "$EXECUTABLE_SRC" ]] || { echo "Error: Built executable not found at $EXECUTABLE_SRC" >&2; exit 1; }

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE" "$DSYM_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$EXECUTABLE_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
if [[ "$CONFIG" == "release" ]]; then
    echo "==> Extracting and archiving dSYM to ${DSYM_BUNDLE}..."
    dsymutil "$MACOS_DIR/$APP_NAME" -o "$DSYM_BUNDLE"
    DSYM_DWARF="$DSYM_BUNDLE/Contents/Resources/DWARF/$APP_NAME"
    [[ -s "$DSYM_DWARF" ]] || { echo "Error: dSYM DWARF binary missing or empty at $DSYM_DWARF" >&2; exit 1; }
    BIN_UUID="$(dwarfdump --uuid "$MACOS_DIR/$APP_NAME" | awk '/UUID:/ && !found {print $2; found=1}')"
    DSYM_UUID="$(dwarfdump --uuid "$DSYM_BUNDLE" | awk '/UUID:/ && !found {print $2; found=1}')"
    [[ -n "$BIN_UUID" && "$BIN_UUID" == "$DSYM_UUID" ]] || {
        echo "Error: dSYM UUID mismatch (binary=${BIN_UUID:-none}, dsym=${DSYM_UUID:-none})" >&2
        exit 1
    }
    CU_COUNT="$(dwarfdump --debug-info --recurse-depth=0 "$DSYM_DWARF" 2>/dev/null | grep -c "DW_TAG_compile_unit" || true)"
    [[ "${CU_COUNT:-0}" -gt 0 ]] || {
        echo "Error: dSYM at $DSYM_DWARF contains no DWARF compile units" >&2
        exit 1
    }
    echo "==> Verified dSYM (UUID=${DSYM_UUID}, compile_units=${CU_COUNT})"
    echo "==> Stripping local symbols from Release binary..."
    strip -x "$MACOS_DIR/$APP_NAME"
fi

shopt -s nullglob
BUNDLES=("$BIN_DIR"/*.bundle)
shopt -u nullglob
[[ ${#BUNDLES[@]} -gt 0 ]] || { echo "Error: No SwiftPM *.bundle resources found in $BIN_DIR" >&2; exit 1; }
for bundle_path in "${BUNDLES[@]}"; do
    ditto "$bundle_path" "$RESOURCES_DIR/$(basename "$bundle_path")"
done

require_resource() {
    local found
    found="$(find "$RESOURCES_DIR" -name "$1" -type f | head -n 1 || true)"
    [[ -n "$found" ]] || { echo "Error: $2 missing inside packaged bundle resources ($RESOURCES_DIR)" >&2; exit 1; }
    printf '%s\n' "$found"
}

BRIDGE_FOUND="$(require_resource "KoolearnCaptureBridge.js" "KoolearnCaptureBridge.js")"
require_resource "Geist-Regular.ttf" "Geist font resources" >/dev/null
require_resource 'Geist\[wght\].ttf' "Geist font resources" >/dev/null

generate_app_icon() {
    local output_icns="$1"
    local tmp_dir iconset_dir base_png
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' RETURN
    base_png="$tmp_dir/icon_1024.png"
    iconset_dir="$tmp_dir/AppIcon.iconset"
    mkdir -p "$iconset_dir"

    /usr/bin/swift - "$base_png" <<'SWIFT'
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else { exit(1) }
let size: CGFloat = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx
let cg = ctx.cgContext
cg.clear(CGRect(x: 0, y: 0, width: size, height: size))

let cardRect = CGRect(x: 96, y: 96, width: size - 192, height: size - 192)
let squircle = CGPath(roundedRect: cardRect, cornerWidth: 188, cornerHeight: 188, transform: nil)

cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -14), blur: 36, color: NSColor.black.withAlphaComponent(0.28).cgColor)
cg.addPath(squircle)
cg.setFillColor(NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0).cgColor)
cg.fillPath()
cg.restoreGState()

cg.saveGState()
cg.addPath(squircle)
cg.clip()
let gradColors = [
    NSColor(srgbRed: 0.15, green: 0.16, blue: 0.19, alpha: 1.0).cgColor,
    NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1.0).cgColor,
] as CFArray
if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gradColors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(gradient, start: CGPoint(x: size / 2, y: cardRect.maxY), end: CGPoint(x: size / 2, y: cardRect.minY), options: [])
}

let bars: [(CGFloat, NSColor)] = [
    (210, NSColor.white.withAlphaComponent(0.45)),
    (300, NSColor.white.withAlphaComponent(0.92)),
    (260, NSColor.white.withAlphaComponent(0.65)),
    (410, NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)),
]
let startX = (size - (76 * 4 + 46 * 3)) / 2
for (idx, (h, color)) in bars.enumerated() {
    let rect = CGRect(x: startX + CGFloat(idx) * 122, y: 290, width: 76, height: h)
    cg.addPath(CGPath(roundedRect: rect, cornerWidth: 22, cornerHeight: 22, transform: nil))
    cg.setFillColor(color.cgColor)
    cg.fillPath()
}

cg.addPath(squircle)
cg.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
cg.setLineWidth(4)
cg.strokePath()
cg.restoreGState()
NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
try pngData.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT

    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$base_png" --out "$iconset_dir/icon_${sz}x${sz}.png" >/dev/null
        sips -z "$((sz * 2))" "$((sz * 2))" "$base_png" --out "$iconset_dir/icon_${sz}x${sz}@2x.png" >/dev/null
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
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>IELTSGitSHA</key>
    <string>${GIT_SHA}</string>
    <key>IELTSBuildConfiguration</key>
    <string>${CONFIG}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.education</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>用于在雅思口语复盘验收与练习中纯本地录制你的口语回答音频（绝不上传云端）。</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <!-- Retained intentionally: Koolearn/CDN audio & chart endpoints inside WKWebView may use HTTP
         or cross-CDN redirects; this key scopes ATS relaxation strictly to WKWebView web content while
         keeping native URLSession traffic under default macOS ATS enforcement. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoadsInWebContent</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Validating Info.plist..."
plutil -lint "$CONTENTS_DIR/Info.plist"
MIC_USAGE_DESC="$(plutil -extract NSMicrophoneUsageDescription raw "$CONTENTS_DIR/Info.plist" 2>/dev/null || true)"
[[ -n "$MIC_USAGE_DESC" ]] || {
    echo "Error: NSMicrophoneUsageDescription missing or empty in $CONTENTS_DIR/Info.plist" >&2
    exit 1
}

resolve_codesign_identity() {
    if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
        printf '%s\n' "$CODESIGN_IDENTITY"
        return 0
    fi
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${DEFAULT_CODESIGN_IDENTITY}\""; then
        printf '%s\n' "$DEFAULT_CODESIGN_IDENTITY"
        return 0
    fi
    printf '%s\n' "-"
}

RESOLVED_CODESIGN_IDENTITY="$(resolve_codesign_identity)"
CODESIGN_ARGS=(--force --deep)
if [[ -f "$ENTITLEMENTS_FILE" ]]; then
    CODESIGN_ARGS+=(--entitlements "$ENTITLEMENTS_FILE")
fi

if [[ "$RESOLVED_CODESIGN_IDENTITY" == "-" ]]; then
    echo "==> Ad-hoc code signing ${APP_BUNDLE}..."
    echo "    Note: Ad-hoc signing ('-') resets macOS TCC microphone grants on rebuild."
    echo "    Run 'bash app/scripts/setup_local_codesign.sh' once to create '${DEFAULT_CODESIGN_IDENTITY}' for persistent permissions."
else
    # Standard identity signing (without --options runtime) embeds a stable Designated Requirement
    # anchored to the local certificate leaf hash so TCC microphone permissions persist across rebuilds,
    # while keeping WKWebView JIT and local perf probes (DYLD_INSERT_LIBRARIES / sample / leaks) intact.
    echo "==> Code signing ${APP_BUNDLE} with identity '${RESOLVED_CODESIGN_IDENTITY}'..."
fi
codesign "${CODESIGN_ARGS[@]}" --sign "$RESOLVED_CODESIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Done: ${APP_BUNDLE}"
echo "    Bundle ID: ${BUNDLE_ID}"
echo "    Version: ${APP_VERSION}"
echo "    Codesign Identity: ${RESOLVED_CODESIGN_IDENTITY}"
echo "    Build: ${BUILD_NUMBER} (${CONFIG}, git=${GIT_SHA})"
if [[ "$CONFIG" == "release" ]]; then
    echo "    dSYM archive: ${DSYM_BUNDLE}"
fi
echo "    Bridge resource: ${BRIDGE_FOUND}"
