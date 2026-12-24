#!/bin/bash
# Builds build/Tunlock.app: the menu bar app with the backend scripts inside.
# Needs Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
OUT=$ROOT/build
APP=$OUT/Tunlock.app
VERSION=${TUNLOCK_BUILD_VERSION:-$(awk -F= '$1 == "VERSION" { print $2; exit }' bin/tunlock)}
if [[ ! $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Invalid Tunlock build version: $VERSION" >&2
  exit 1
fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Command Line Tools 16.x ship a duplicate SwiftBridging module map that
# breaks every Foundation import. Hide it for this build only.
FLAGS=()
CLT_MAP=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
if [[ $(xcode-select -p) == /Library/Developer/CommandLineTools && -s $CLT_MAP ]]; then
  : > "$TMP/empty.modulemap"
  cat > "$TMP/overlay.yaml" <<YAML
{"version":0,"case-sensitive":"false","roots":[{"type":"directory","name":"${CLT_MAP%/*}","contents":[{"type":"file","name":"module.modulemap","external-contents":"$TMP/empty.modulemap"}]}]}
YAML
  FLAGS=(-vfsoverlay "$TMP/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$TMP/overlay.yaml")
fi

# Sparkle updates the app from the menu: pinned release, checked by SHA-256.
bash tools/fetch-sparkle.sh "$TMP/sparkle"
# Sparkle verifies updates with the public half of the release key, the same
# key that signs SHA256SUMS.txt. A build without docs/tunlock-release.pem gets
# no key and hides "Check for Updates…".
ED_KEY=
if [[ -f docs/tunlock-release.pem ]]; then
  grep -v -- ----- docs/tunlock-release.pem | tr -d '\n' | base64 -d > "$TMP/release-pub.der"
  # An Ed25519 public key in DER is 44 bytes: a fixed 12-byte header, then the raw key.
  [[ $(wc -c < "$TMP/release-pub.der") -eq 44 ]] || { echo "docs/tunlock-release.pem is not an Ed25519 public key" >&2; exit 1; }
  ED_KEY=$(tail -c 32 "$TMP/release-pub.der" | base64)
fi

compile() { # arch
  swiftc -O -swift-version 5 -parse-as-library -target "$1-apple-macos13.0" ${FLAGS[@]+"${FLAGS[@]}"} \
    -framework SystemConfiguration -framework ServiceManagement -framework UserNotifications \
    -F "$TMP/sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    app/Sources/Tunlock/*.swift -o "$TMP/Tunlock-$1"
}
echo "Compiling Tunlock ${VERSION}..."
compile arm64
compile x86_64

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/backend/bin/codex-zsh" "$APP/Contents/Resources/backend/launchd"
lipo -create "$TMP/Tunlock-arm64" "$TMP/Tunlock-x86_64" -output "$APP/Contents/MacOS/Tunlock"
# The guard's sleep helper (IOKit): closes the tunnel before the Mac sleeps.
printf 'let embeddedReleasePublicKeyBase64 = "%s"\n' "$ED_KEY" > "$TMP/ReleaseKey.swift"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" ${FLAGS[@]+"${FLAGS[@]}"} -framework IOKit \
    app/Helpers/SleepWatch.swift -o "$TMP/sleepwatch-$arch"
  swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" ${FLAGS[@]+"${FLAGS[@]}"} -framework SystemConfiguration \
    app/Helpers/TUNResolver.swift -o "$TMP/tun-dns-$arch"
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" ${FLAGS[@]+"${FLAGS[@]}"} -framework CryptoKit \
    app/Helpers/VerifyUpdate.swift "$TMP/ReleaseKey.swift" -o "$TMP/verify-$arch"
done
sed -e "s/@VERSION@/$VERSION/g" -e "s|@ED_KEY@|$ED_KEY|g" app/Info.plist > "$APP/Contents/Info.plist"
cp app/Resources/AppIcon.icns "$TMP/sparkle/Sparkle.LICENSE" "$APP/Contents/Resources/"
ditto "$TMP/sparkle/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
B=$APP/Contents/Resources/backend
sed "s/^VERSION=.*/VERSION=$VERSION/" bin/tunlock > "$B/bin/tunlock"
cp bin/codex-zsh/.zshenv "$B/bin/codex-zsh/"
lipo -create "$TMP/sleepwatch-arm64" "$TMP/sleepwatch-x86_64" -output "$B/bin/tunlock-sleepwatch"
lipo -create "$TMP/tun-dns-arm64" "$TMP/tun-dns-x86_64" -output "$B/bin/tunlock-tun-dns"
lipo -create "$TMP/verify-arm64" "$TMP/verify-x86_64" -output "$B/bin/tunlock-verify"
# The built-in TUN engine: pinned sing-box release, checked by SHA-256.
bash tools/fetch-sing-box.sh "$B/bin"
cp install.sh uninstall.sh tunlock.conf.example "$B/"
cp launchd/*.plist "$B/launchd/"
chmod 755 "$B/bin/tunlock" "$B/bin/tunlock-sleepwatch" "$B/bin/tunlock-tun-dns" "$B/bin/tunlock-verify" "$B/bin/sing-box" "$B/install.sh" "$B/uninstall.sh"
codesign --force --deep --sign - "$APP"
echo "Built $APP"
echo "Install: cp -R \"$APP\" /Applications/ && open /Applications/Tunlock.app"
