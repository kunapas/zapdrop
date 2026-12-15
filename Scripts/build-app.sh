#!/usr/bin/env bash
# Builds a universal Zapdrop.app with SwiftPM — the Command Line Tools are enough (no Xcode needed).
#   Scripts/build-app.sh                      ad-hoc signed app in dist/ (runs on this Mac)
#   ZAPDROP_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" Scripts/build-app.sh   release signing
#   ZAPDROP_MOCK_ONLY=1 Scripts/build-app.sh    demo build with the simulated phone only (no libmtp needed)
set -euo pipefail
source "$(dirname "$0")/config.sh"
cd "$ROOT_DIR"

# Removes every library search path (LC_RPATH) from a binary except ones relative to the app (@executable_path,
# @loader_path) and /usr/lib/swift, and fails if any other is still there afterwards.
# The paths themselves, whole: they may contain spaces.
list_rpaths() {
  otool -l "$1" | sed -n 's/^ *path \(.*\) (offset [0-9]*)$/\1/p' | sort -u
}

strip_dev_rpaths() {
  local binary="$1" path left
  # Listed into a variable first: piping otool straight into `grep -q` under `pipefail` reports failure when grep
  # stops reading early, which would make a check like this pass by accident.
  local all
  all="$(list_rpaths "$binary")"
  while IFS= read -r path; do
    case "$path" in
      ""|@*|/usr/lib/swift) ;;
      *) install_name_tool -delete_rpath "$path" "$binary" ;;
    esac
  done <<< "$all"
  all="$(list_rpaths "$binary")"
  left="$(grep -v -e '^@' -e '^/usr/lib/swift$' <<< "$all" || true)"
  if [[ -n "$left" ]]; then
    echo "error: $binary still has a development library path (LC_RPATH):" >&2
    echo "$left" | sed 's/^/  /' >&2
    exit 1
  fi
}

IDENTITY="${ZAPDROP_SIGN_IDENTITY:--}"
MOCK="${ZAPDROP_MOCK_ONLY:-0}"
APP="$DIST_DIR/$APP_NAME.app"
ARCHS="${ZAPDROP_ARCHS:-arm64 x86_64}"

if [[ "$MOCK" != "1" && ! -f "$DEPS_PREFIX/lib/$LIBMTP_DYLIB" ]]; then
  echo "libmtp not built yet — running Scripts/build-deps.sh"
  "$ROOT_DIR/Scripts/build-deps.sh"
fi

# Where SwiftPM puts the product differs between toolchains, and newer ones use one folder for every architecture.
# So ask for the path after each build, set that architecture's binary aside at once, and check it is the
# architecture that was asked for: a leftover binary from somewhere else must never be packaged by mistake.
slices="$(mktemp -d)"
trap 'rm -rf "$slices"' EXIT
binaries=()
for arch in $ARCHS; do
  echo "==> swift build ($arch)"
  swift build -c release --triple "$arch-apple-macosx$MIN_MACOS" --product ZapdropApp
  built="$(swift build -c release --triple "$arch-apple-macosx$MIN_MACOS" --product ZapdropApp --show-bin-path)/ZapdropApp"
  [[ -f "$built" ]] || { echo "error: no ZapdropApp at $built" >&2; exit 1; }
  [[ "$(lipo -archs "$built")" == "$arch" ]] || { echo "error: $built is $(lipo -archs "$built"), not $arch" >&2; exit 1; }
  cp "$built" "$slices/ZapdropApp-$arch"
  binaries+=("$slices/ZapdropApp-$arch")
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
lipo -create "${binaries[@]}" -output "$APP/Contents/MacOS/$APP_NAME"
# The shipped app may look for libraries only inside its own bundle and in the system's Swift. Development paths
# (the Vendor prefix, Xcode's toolchain folder) are removed, then checked: none may be left.
strip_dev_rpaths "$APP/Contents/MacOS/$APP_NAME"

sed -e "s/\$(EXECUTABLE_NAME)/$APP_NAME/g" \
    -e "s/\$(PRODUCT_NAME)/$APP_NAME/g" \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/g" \
    -e "s/\$(MARKETING_VERSION)/$APP_VERSION/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$APP_BUILD/g" \
    -e "s/\$(MACOSX_DEPLOYMENT_TARGET)/$MIN_MACOS/g" \
    -e "s|\$(ZAPDROP_SUPPORT_URL)|${SUPPORT_URL//&/\\&amp;}|g" \
    "$ROOT_DIR/App/Support/Info.plist" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp "$ROOT_DIR/App/Zapdrop/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns" # made by Scripts/make-icon.sh

if [[ "$MOCK" == "1" ]]; then
  ZAPDROP_MOCK_ONLY=1 "$ROOT_DIR/Scripts/embed-dylibs.sh" "$APP" "$IDENTITY"
else
  "$ROOT_DIR/Scripts/embed-dylibs.sh" "$APP" "$IDENTITY"
fi

signing=(--options runtime --timestamp)
# Ad-hoc signatures have no Team ID, so Hardened Runtime's library validation refuses the bundled dylibs.
[[ "$IDENTITY" == "-" ]] && signing=(--timestamp=none)
codesign --force "${signing[@]}" --entitlements "$ROOT_DIR/App/Support/Zapdrop.entitlements" \
  --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
otool -L "$APP/Contents/MacOS/$APP_NAME" | grep -E "mtp|usb" || true
echo "Built $APP"
[[ "$IDENTITY" == "-" ]] && echo "Ad-hoc signed: fine on this Mac; use a Developer ID + Scripts/notarize.sh to distribute."
