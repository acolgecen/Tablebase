#!/usr/bin/env bash
# Build the native macOS app into dist/Tablebase.app.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
app="$root/dist/Tablebase.app"
manifest="$root/core/Cargo.toml"
identity="${SIGNING_IDENTITY:-${APPLE_SIGNING_IDENTITY:--}}"
build=1
sign=1
universal=0
icon=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-sign) sign=0; shift ;;
    --skip-build) build=0; shift ;;
    --universal) universal=1; shift ;;
    --icon) icon="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: build/build.sh [--universal] [--no-sign] [--skip-build] [--icon PATH.png]"
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ "$(uname -s)" == Darwin ]] || { echo "Tablebase requires macOS." >&2; exit 1; }
if [[ -z "${NO_SCCACHE:-}" ]] && command -v sccache >/dev/null; then
  export RUSTC_WRAPPER=sccache
  export CC="${CC:-sccache cc}" CXX="${CXX:-sccache c++}"
fi

mkdir -p "$root/dist"
stage="$(mktemp -d "$root/dist/.tablebase.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

if [[ -n "$icon" ]]; then
  [[ -f "$icon" ]] || { echo "Missing icon: $icon" >&2; exit 1; }
  mkdir -p "$stage/icon.iconset"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon" --out "$stage/icon.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size*2))" "$((size*2))" "$icon" --out "$stage/icon.iconset/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$stage/icon.iconset" -o macos/icon.icns
fi

if (( build )); then
  contents="$stage/Tablebase.app/Contents"
  mkdir -p "$contents/MacOS" "$contents/Resources/frontend"
  cp macos/Info.plist "$contents/Info.plist"
  cp macos/icon.icns "$contents/Resources/"
  cp frontend/index.html frontend/styles.css frontend/logo.png "$contents/Resources/frontend/"
  cp -R frontend/js "$contents/Resources/frontend/"
  version="$(sed -nE 's/^version = "([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' "$manifest")"
  [[ -n "$version" ]] || { echo "Missing stable Cargo version." >&2; exit 1; }
  /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $version" "$contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $version" "$contents/Info.plist"

  if [[ -n "${TABLEBASE_UPDATE_FEED:-}" || -n "${TABLEBASE_UPDATE_KEY:-}" ]]; then
    [[ "${TABLEBASE_UPDATE_FEED:-}" == https://* && -n "${TABLEBASE_UPDATE_KEY:-}" ]] ||
      { echo "Supply an HTTPS feed and updater public key together." >&2; exit 1; }
    /usr/libexec/PlistBuddy -c "Add :TablebaseUpdateFeed string $TABLEBASE_UPDATE_FEED" "$contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :TablebaseUpdateKey string $TABLEBASE_UPDATE_KEY" "$contents/Info.plist"
  fi

  host="$(rustc -vV | sed -n 's/^host: //p')"
  target_dir="${CARGO_TARGET_DIR:-core/target}"
  build_arch() {
    local arch="$1" rust_target="$2" output="$3"
    local library="$target_dir/release/libtablebase.a"
    local deployment=11.0
    [[ "$arch" != x86_64 ]] || deployment=10.13
    local -a link=( -Xlinker -rpath -Xlinker @executable_path/../Frameworks )
    if [[ "$rust_target" == "$host" ]]; then
      MACOSX_DEPLOYMENT_TARGET="$deployment" cargo build --manifest-path "$manifest" --release --locked
    else
      MACOSX_DEPLOYMENT_TARGET="$deployment" cargo build --manifest-path "$manifest" --release --locked --target "$rust_target"
      library="$target_dir/$rust_target/release/libtablebase.a"
    fi
    swiftc -O -swift-version 5 -target "$arch-apple-macosx$deployment" \
      -import-objc-header macos/Backend.h macos/*.swift "$library" \
      -lc++ -liconv -framework Security -framework CoreFoundation "${link[@]}" -o "$output"
  }
  if (( universal )); then
    build_arch arm64 aarch64-apple-darwin "$stage/tablebase-arm64"
    build_arch x86_64 x86_64-apple-darwin "$stage/tablebase-x86_64"
    lipo -create "$stage/tablebase-arm64" "$stage/tablebase-x86_64" -output "$contents/MacOS/tablebase"
  elif [[ "$host" == aarch64-apple-darwin ]]; then
    build_arch arm64 "$host" "$contents/MacOS/tablebase"
  else
    build_arch x86_64 "$host" "$contents/MacOS/tablebase"
  fi
  if (( universal )) || [[ "$host" == x86_64-apple-darwin ]]; then
    swift_tool="$(xcrun --find swift-stdlib-tool)"
    swift_compatibility_libs="$(dirname "$swift_tool")/../lib/swift-5.0/macosx"
    xcrun swift-stdlib-tool --copy --platform macosx --source-libraries "$swift_compatibility_libs" \
      --scan-executable "$contents/MacOS/tablebase" --destination "$contents/Frameworks"
  fi
  bundle="$stage/Tablebase.app"
else
  [[ -d "$app" ]] || { echo "Build Tablebase before using --skip-build." >&2; exit 1; }
  bundle="$app"
fi

if (( sign )); then
  options=(--force --options runtime --sign "$identity")
  [[ "$identity" == "-" ]] || options+=(--timestamp)
  for library in "$bundle"/Contents/Frameworks/*.dylib; do
    [[ ! -f "$library" ]] || codesign "${options[@]}" "$library"
  done
  codesign "${options[@]}" "$bundle"
  codesign --verify --strict "$bundle"
fi

if (( build )); then
  rm -rf "$app"
  mv "$bundle" "$app"
fi
echo "$app"
