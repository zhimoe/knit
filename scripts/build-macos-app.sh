#!/bin/sh
# Build a self-contained macOS .app bundle (and .dmg) for Knit.
#
# Outputs:
#   dist/Knit.app                  - ready-to-launch macOS application bundle
#   dist/Knit-macos-<arch>.dmg     - drag-to-Applications disk image
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ARCH="$(uname -m)"
APP_NAME="Knit"
APP_DIR="$ROOT/dist/${APP_NAME}.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
FW_DIR="$CONTENTS/Frameworks"
BIN="$MACOS_DIR/knit"

command -v nim >/dev/null || { echo "error: nim not found" >&2; exit 1; }
command -v nimble >/dev/null || { echo "error: nimble not found" >&2; exit 1; }
command -v bun >/dev/null || { echo "error: bun not found" >&2; exit 1; }

echo "[1/6] Building frontend (web/dist)..."
(cd web && bun install --frozen-lockfile && bun run build && bunx -p typescript tsc --noEmit)

echo "[2/6] Resolving Nimble dependencies and compiling native macOS binary ($ARCH, embedded web)..."
nimble install -d
nimble setup
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR/web" "$FW_DIR"

nim c \
  -d:release \
  -d:knitEmbedWeb \
  --opt:speed \
  --hints:off \
  -o:"$BIN" \
  src/main.nim

cp -R "$ROOT/web/dist" "$RES_DIR/web/dist"

echo "[3/6] Bundling non-system dylibs into Contents/Frameworks..."
python3 - "$BIN" "$FW_DIR" <<'PY'
import os, shutil, subprocess, sys

main_bin, fw_dir = sys.argv[1], sys.argv[2]

def otool_deps(path):
    out = subprocess.check_output(["otool", "-L", path], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if not dep or dep.startswith(("/System/", "/usr/lib/", "@executable_path/", "@loader_path/", "@rpath/")):
            continue
        if os.path.exists(dep):
            deps.append(dep)
    return deps

queue = [main_bin]
seen = set()
copied = {}

while queue:
    target = queue.pop(0)
    if target in seen:
        continue
    seen.add(target)
    for dep in otool_deps(target):
        base = os.path.basename(dep)
        dest = os.path.join(fw_dir, base)
        if base not in copied:
            shutil.copyfile(dep, dest)
            os.chmod(dest, 0o755)
            subprocess.check_call(["install_name_tool", "-id", f"@executable_path/../Frameworks/{base}", dest])
            copied[base] = dest
            queue.append(dest)
        subprocess.check_call(["install_name_tool", "-change", dep, f"@executable_path/../Frameworks/{base}", target])

# Verify zero external /opt/homebrew or /usr/local references remain
for path in [main_bin] + list(copied.values()):
    leftover = otool_deps(path)
    if leftover:
        raise SystemExit(f"error: unresolved external dylibs in {path}: {leftover}")
PY

echo "[4/6] Generating macOS app icon (Knit.icns) and Info.plist..."
ICONSET="$(mktemp -d)/Knit.iconset"
mkdir -p "$ICONSET"
BASE_PNG="$ICONSET/base_1024.png"

python3 "$ROOT/scripts/gen-icons.py" --png "$BASE_PNG" --size 1024

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
rm -f "$BASE_PNG"
iconutil -c icns "$ICONSET" -o "$RES_DIR/Knit.icns"
rm -rf "$(dirname "$ICONSET")"

cat > "$CONTENTS/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>Knit</string>
  <key>CFBundleExecutable</key>
  <string>knit</string>
  <key>CFBundleIconFile</key>
  <string>Knit</string>
  <key>CFBundleIdentifier</key>
  <string>dev.knit.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Knit</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.6.0</string>
  <key>CFBundleVersion</key>
  <string>6</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

echo "[5/6] Ad-hoc signing Knit.app and verifying smoke launch..."
for lib in "$FW_DIR"/*.dylib; do
  [ -f "$lib" ] && codesign --force --sign - "$lib"
done
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

# Smoke test the packaged .app directly (without KNIT_WEB override)
sh scripts/test-smoke.sh "$BIN"

echo "[6/6] Creating DMG archive..."
DMG_PATH="$ROOT/dist/Knit-macos-${ARCH}.dmg"
STAGING="$(mktemp -d)"
cp -R "$APP_DIR" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG_PATH"
for attempt in 1 2 3 4; do
  if hdiutil create -volname "Knit" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null 2>&1; then
    break
  fi
  sleep "$attempt"
  rm -f "$DMG_PATH"
done
test -f "$DMG_PATH" || hdiutil create -volname "Knit" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$STAGING"

echo ""
echo "Build complete:"
ls -ldh "$APP_DIR"
ls -lh "$DMG_PATH"
echo "Linked libraries:"
otool -L "$BIN"
