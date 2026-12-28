#!/bin/bash
# Builds the apps into build/ and signs them: build/Paperboat.app, with Paperboat Host
# inside it (Contents/Library/LoginItems/Paperboat Host.app, the helper that runs
# once the user turns on sharing this Mac's windows), and build/Paperboat Probe.app,
# a test app.
#
#   Scripts/build.sh            release build
#   CONFIG=debug Scripts/build.sh
#
# Version, build number and bundle identifiers come from Support/Release.conf
# and are written into each app's Info.plist. Only with PAPERBOAT_UPDATES=1
# (Scripts/package.sh sets it) does Paperboat also get the update feed and
# Sparkle's public key; any other build never looks for updates. Paperboat Host
# never has a feed: it is updated with the Paperboat it lives in.
#
# Every build but a release (PAPERBOAT_UPDATES=1) is compiled with
# PAPERBOAT_DEV_SECRET: it accepts and uses the secret Scripts/deploy.sh puts on
# both Macs (PaperboatSecurity.developmentKey). A release has no such code and
# only ever connects through pairing.
#
# Built-in Tailscale is in Paperboat Host once its framework has been built
# (Packages/PaperboatTailnet/Scripts/build-frameworks.sh, which needs Go);
# without it everything else is the same and Paperboat Host does not offer it.
# PAPERBOAT_TAILNET=0 leaves it out, =1 insists on it (Scripts/package.sh does).
#
# Signing uses a real identity when there is one: macOS ties the Screen
# Recording and Accessibility grants to the signature, and an ad-hoc signature
# changes with every build, which throws the grants away each time. The first
# "Developer ID Application" identity in the keychain is used, else the first
# "Apple Development" one, else an ad-hoc signature.
# PAPERBOAT_SIGN_IDENTITY names an identity; PAPERBOAT_SIGN_IDENTITY=- signs ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
source Support/Release.conf

CONFIG=${CONFIG:-release}
IDENTITY=${PAPERBOAT_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/{print $2; exit}')}
if [ -z "$IDENTITY" ]; then
    IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
fi
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
    [ -z "$IDENTITY" ] && echo -n "No code signing identity found; " >&2
    IDENTITY=-
    echo "signing ad-hoc. macOS forgets Paperboat Host's Screen Recording and" \
        "Accessibility permissions after every such build." >&2
fi
if [ "${PAPERBOAT_UPDATES:-0}" = 1 ] && [ -z "$PAPERBOAT_SPARKLE_PUBLIC_KEY" ]; then
    echo "PAPERBOAT_UPDATES=1 needs PAPERBOAT_SPARKLE_PUBLIC_KEY (Support/Release.conf)" >&2
    exit 1
fi

DEV=(-Xswiftc -DPAPERBOAT_DEV_SECRET)
[ "${PAPERBOAT_UPDATES:-0}" = 1 ] && DEV=()

TAILSCALE=Packages/PaperboatTailnet/build/TailscaleKit.xcframework/macos-arm64/TailscaleKit.framework
if [ -z "${PAPERBOAT_TAILNET:-}" ]; then
    PAPERBOAT_TAILNET=0
    [ -d "$TAILSCALE" ] && PAPERBOAT_TAILNET=1
fi
if [ "$PAPERBOAT_TAILNET" = 1 ] && [ ! -d "$TAILSCALE" ]; then
    echo "built-in Tailscale needs its framework: run Packages/PaperboatTailnet/Scripts/build-frameworks.sh first, or set PAPERBOAT_TAILNET=0" >&2
    exit 1
fi
export PAPERBOAT_TAILNET

# Keep the compiler's full output in build/build.log; print only the errors.
mkdir -p build
if ! swift build -c "$CONFIG" ${DEV[@]+"${DEV[@]}"} > build/build.log 2>&1; then
    sed -E $'s/\x1b\\[[0-9;]*m//g' build/build.log | grep -E -A6 '(error|fatal):' | grep -vE '^(Failed frontend command|/Applications/Xcode)' | cut -c1-240 | head -80
    echo "build failed; full output: build/build.log" >&2
    exit 1
fi
BIN=$(swift build -c "$CONFIG" ${DEV[@]+"${DEV[@]}"} --show-bin-path)

SPARKLE=.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework

# Writes Release.conf's values into a copied Info.plist.
# <plist> <bundle identifier> <former identifier or -> <appcast name or ->
stamp() {
    local plist=$1 id=$2 former=$3 feed=$4
    pb() { /usr/libexec/PlistBuddy -c "$1" "$plist" >/dev/null; }
    put() { # <key> <type> <value>: added, or replaced when there
        /usr/libexec/PlistBuddy -c "Delete :$1" "$plist" >/dev/null 2>&1 || true
        pb "Add :$1 $2 $3"
    }
    put CFBundleIdentifier string "$id"
    put CFBundleShortVersionString string "$PAPERBOAT_VERSION"
    put CFBundleVersion string "$PAPERBOAT_BUILD"
    put LSMinimumSystemVersion string "$PAPERBOAT_MINIMUM_MACOS"
    [ "$former" != - ] && put PaperboatFormerBundleIdentifier string "$former"
    if [ "$feed" != - ] && [ "${PAPERBOAT_UPDATES:-0}" = 1 ]; then
        put SUFeedURL string "$PAPERBOAT_DOWNLOADS/$feed"
        put SUPublicEDKey string "$PAPERBOAT_SPARKLE_PUBLIC_KEY"
        put SUEnableAutomaticChecks bool true
    fi
    return 0
}

sign() { # <path>
    codesign --force --sign "$IDENTITY" "$1" 2>&1 | grep -v 'replacing existing signature' || true
}

# Makes an app bundle at <path>, not yet signed.
# <path> <executable> <Info.plist> <bundle identifier> <former identifier or -> <appcast name or ->
bundle() {
    local app=$1
    mkdir -p "$app/Contents/MacOS"
    cp "$BIN/$2" "$app/Contents/MacOS/$2"
    cp "$3" "$app/Contents/Info.plist"
    stamp "$app/Contents/Info.plist" "$4" "$5" "$6"
    # The icon the Info.plist names, kept in Support/.
    local icon
    icon=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$3" 2>/dev/null || true)
    if [ -n "$icon" ]; then
        mkdir -p "$app/Contents/Resources"
        cp "Support/$icon.icns" "$app/Contents/Resources/$icon.icns"
    fi
    # The Info.plist's texts in each language (Support/Localization/<Client
    # or Host>/<language>.lproj/InfoPlist.strings). Traditional Chinese gets
    # the simplified texts, as the interface does (Language in PaperboatKit).
    local texts
    texts="Support/Localization/$(basename "$3" -Info.plist)"
    if [ -d "$texts" ]; then
        mkdir -p "$app/Contents/Resources"
        rsync -a "$texts/" "$app/Contents/Resources/"
        rsync -a "$texts/zh-Hans.lproj/" "$app/Contents/Resources/zh-Hant.lproj/"
    fi
}

for exe in PaperboatHost Paperboat PaperboatProbe PaperboatDockTile; do
    [ -x "$BIN/$exe" ] || { echo "build failed: $exe missing" >&2; exit 1; }
done
if otool -L "$BIN/PaperboatHost" | grep -q Sparkle.framework; then
    echo "build failed: PaperboatHost links Sparkle; it is updated with Paperboat, never by itself" >&2
    exit 1
fi

# Paperboat, signed from the inside out: Paperboat Host, the Dock tiles' program,
# Sparkle's parts, then Paperboat itself, whose signature covers them all.
APP=build/Paperboat.app
HELPER="$APP/Contents/Library/LoginItems/Paperboat Host.app"
bundle "$APP" Paperboat Support/Client-Info.plist "$PAPERBOAT_ID" "$PAPERBOAT_FORMER_ID" paperboat-appcast.xml
# The Dock icon while another Mac's windows are here (ClientApp.showControlling).
cp Support/PaperboatControlling.png "$APP/Contents/Resources/PaperboatControlling.png"
# Whose code is inside, and under which licenses.
cp THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"
# Paperboat Host keeps its own identifier, so that the Screen Recording and
# Accessibility permissions a Mac gave it stay; macOS starts it as Paperboat's
# login item (SMAppService.loginItem) once sharing is on.
bundle "$HELPER" PaperboatHost Support/Host-Info.plist "$PAPERBOAT_HOST_ID" "$PAPERBOAT_FORMER_HOST_ID" -
rm -rf "$HELPER/Contents/Frameworks" "$HELPER/Contents/Resources/Tailscale-Notices.txt"
if [ "$PAPERBOAT_TAILNET" = 1 ]; then
    install_name_tool -add_rpath @executable_path/../Frameworks "$HELPER/Contents/MacOS/PaperboatHost" 2>/dev/null || true
    mkdir -p "$HELPER/Contents/Frameworks"
    # What only a compiler needs stays behind.
    rsync -a --exclude Headers --exclude Modules "$TAILSCALE" "$HELPER/Contents/Frameworks/"
    cp Support/Tailscale-Notices.txt "$HELPER/Contents/Resources/Tailscale-Notices.txt"
    sign "$HELPER/Contents/Frameworks/TailscaleKit.framework"
fi
sign "$HELPER"
# macOS keeps the place of a login item from the first time it was turned on,
# also through turning it off and on again. On a Mac that shared with Ferry
# (until 0.5.0) that place is Ferry Host.app, and without it Paperboat Host
# does not start at login: launchd tries every 10 s and gets 78 (EX_CONFIG).
ln -sfn "Paperboat Host.app" "$APP/Contents/Library/LoginItems/Ferry Host.app"
mkdir -p "$APP/Contents/Helpers"
cp "$BIN/PaperboatDockTile" "$APP/Contents/Helpers/PaperboatDockTile"
sign "$APP/Contents/Helpers/PaperboatDockTile"
# Sparkle (updates): embedded without the XPC services only sandboxed apps
# need, and signed from the inside out.
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Paperboat" 2>/dev/null || true
mkdir -p "$APP/Contents/Frameworks"
rsync -a --delete --exclude XPCServices "$SPARKLE" "$APP/Contents/Frameworks/"
FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for part in "$FW/Autoupdate" "$FW/Updater.app" "$APP/Contents/Frameworks/Sparkle.framework"; do
    sign "$part"
done
sign "$APP"

bundle "build/Paperboat Probe.app" PaperboatProbe Support/Probe-Info.plist "$PAPERBOAT_PROBE_ID" - -
sign "build/Paperboat Probe.app"
echo "built $PAPERBOAT_VERSION ($PAPERBOAT_BUILD): build/Paperboat.app (with Paperboat Host inside$([ "$PAPERBOAT_TAILNET" = 1 ] && echo ", and built-in Tailscale in it")), build/Paperboat Probe.app"
