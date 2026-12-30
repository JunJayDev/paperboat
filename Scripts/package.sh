#!/bin/bash
# Makes a release of the Mac app in build/dist/:
#
#   Paperboat-<version>.dmg     Paperboat (with Paperboat Host inside) and a link to /Applications
#   Paperboat.dmg               the same file under a name that stays: the website's and the
#                               README's download buttons point at it, so every release needs it
#   paperboat-appcast.xml       the update feed, signed with the update key
#   ferry-appcast.xml           the same feed under the name copies of Ferry
#                               (the app's name until 0.5.0) look for
# and writes the disk image's version and checksum into Casks/paperboat.rb.
#
# They go to $PAPERBOAT_DOWNLOADS (Support/Release.conf), side by side; Paperboat
# looks for updates there. Paperboat Host has no feed of its own: it is updated
# with the Paperboat it lives in.
#
#   Scripts/package.sh
#   PAPERBOAT_NOTARY_PROFILE=<profile> Scripts/package.sh
#
# The app is signed for distribution: Developer ID, hardened runtime,
# secure timestamp. With a notary profile the app and the disk image are
# also notarized by Apple and stapled, so that they open on another Mac
# without a warning. That uploads them to Apple. <profile> is a notarytool
# keychain profile, made once with
#   xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>
#
# The update key: Support/Release.conf holds the public half; the private
# half is read from the login keychain (item PAPERBOAT_SPARKLE_ACCOUNT, made by
# Sparkle's generate_keys), or from the file PAPERBOAT_SPARKLE_KEY_FILE names.
#
# Built-in Tailscale must be in it: Packages/PaperboatTailnet/Scripts/build-frameworks.sh
# once before (PAPERBOAT_TAILNET=0 makes a package without, for tests).
#
# PAPERBOAT_SIGN_IDENTITY=- signs ad-hoc and without a timestamp: a package for
# trying the update on this Mac only (Scripts/update-test.sh), never for
# anyone else.
#
# PAPERBOAT_SIGN_TIMESTAMP=none leaves the secure timestamp out of a Developer ID
# signature (nothing goes to Apple): also for tests on this Mac only. Sparkle
# installs an update only when its signature matches the installed app's, and
# two ad-hoc signatures never match, so the update test installs Developer
# ID packages made this way.
set -euo pipefail
cd "$(dirname "$0")/.."
source Support/Release.conf
SPARKLE_BIN=.build/artifacts/sparkle/Sparkle/bin

IDENTITY=${PAPERBOAT_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/{print $2; exit}')}
if [ -z "$IDENTITY" ]; then
    echo "Distribution needs a Developer ID Application certificate. Set PAPERBOAT_SIGN_IDENTITY." >&2
    exit 1
fi
if [ -z "$PAPERBOAT_SPARKLE_PUBLIC_KEY" ]; then
    echo "No update key: set PAPERBOAT_SPARKLE_PUBLIC_KEY in Support/Release.conf (README: \"The update key\")." >&2
    exit 1
fi
if [ "$IDENTITY" = - ]; then
    # The hardened runtime would refuse to load Sparkle: it only loads
    # libraries signed by the app's own team, and ad-hoc has none.
    SIGNING=(--timestamp=none)
    [ -n "${PAPERBOAT_NOTARY_PROFILE:-}" ] && { echo "An ad-hoc signature cannot be notarized." >&2; exit 1; }
else
    SIGNING=(--options runtime --timestamp)
    DMG_TIMESTAMP=--timestamp
    if [ "${PAPERBOAT_SIGN_TIMESTAMP:-}" = none ]; then
        SIGNING=(--options runtime --timestamp=none)
        DMG_TIMESTAMP=--timestamp=none
        [ -n "${PAPERBOAT_NOTARY_PROFILE:-}" ] && { echo "Notarization needs a secure timestamp." >&2; exit 1; }
    fi
fi
if [ -n "${PAPERBOAT_SPARKLE_KEY_FILE:-}" ]; then
    KEY=(--ed-key-file "$PAPERBOAT_SPARKLE_KEY_FILE")
else
    KEY=(--account "$PAPERBOAT_SPARKLE_ACCOUNT")
fi

PAPERBOAT_TAILNET=${PAPERBOAT_TAILNET:-1} PAPERBOAT_UPDATES=1 PAPERBOAT_SIGN_IDENTITY=$IDENTITY Scripts/build.sh
# A release connects only through pairing: the development secret's code
# (PAPERBOAT_DEV_SECRET, see Scripts/build.sh) must not be in it.
for exe in build/Paperboat.app/Contents/MacOS/Paperboat "build/Paperboat.app/Contents/Library/LoginItems/Paperboat Host.app/Contents/MacOS/PaperboatHost" \
           build/Paperboat.app/Contents/Helpers/PaperboatDockTile; do
    # -a and the C locale: a plain grep finds nothing in a binary here.
    if LC_ALL=C grep -a -q "PAPERBOAT_DEV_SECRET build" "$exe"; then
        echo "package failed: $exe would accept the development secret" >&2
        exit 1
    fi
done

OUT=${PAPERBOAT_DIST:-build/dist}
mkdir -p "$OUT"
# An appcast from an earlier run is moved aside first: if this run fails
# before writing its own, an old feed must not sit next to the new disk image
# looking like this release's.
for feed in paperboat-appcast.xml ferry-appcast.xml; do
    [ -f "$OUT/$feed" ] && mv -f "$OUT/$feed" "$OUT/$feed.previous"
done

sign() { # <path> [codesign options...]
    local path=$1
    shift
    codesign --force "${SIGNING[@]}" "$@" --sign "$IDENTITY" "$path"
}

notarize() { # <file to submit>
    xcrun notarytool submit "$1" --keychain-profile "$PAPERBOAT_NOTARY_PROFILE" --wait
}

work=$(mktemp -d "${TMPDIR:-/tmp}/paperboat-package.XXXXXX")
mkdir -p "$work/dmg" "$work/feed"
app="$work/dmg/Paperboat.app"
rsync -a build/Paperboat.app "$work/dmg/"

# From the inside out: Paperboat Host, the Dock tiles' program, Sparkle's parts,
# then Paperboat. Paperboat records the microphone for the other Mac's apps.
helper="$app/Contents/Library/LoginItems/Paperboat Host.app"
[ -d "$helper/Contents/Frameworks/TailscaleKit.framework" ] && sign "$helper/Contents/Frameworks/TailscaleKit.framework"
sign "$helper"
for helper in "$app/Contents/Helpers/"*; do
    [ -f "$helper" ] && sign "$helper"
done
fw="$app/Contents/Frameworks/Sparkle.framework"
sign "$fw/Versions/B/Autoupdate"
sign "$fw/Versions/B/Updater.app"
sign "$fw"
sign "$app" --entitlements Support/Client.entitlements
codesign --verify --deep --strict "$app"
# The place where macOS looks for the login item on a Mac that shared with Ferry
# (Scripts/build.sh).
if [ ! -x "$app/Contents/Library/LoginItems/Ferry Host.app/Contents/MacOS/PaperboatHost" ]; then
    echo "package failed: no Ferry Host.app beside Paperboat Host.app; sharing would not start at login on Macs updated from Ferry" >&2
    exit 1
fi
# Paperboat Host is never updated by itself.
if /usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$app/Contents/Library/LoginItems/Paperboat Host.app/Contents/Info.plist" >/dev/null 2>&1; then
    echo "Paperboat Host must not have an update feed" >&2
    exit 1
fi

if [ -n "${PAPERBOAT_NOTARY_PROFILE:-}" ]; then
    ditto -c -k --keepParent "$app" "$work/notarize.zip"
    notarize "$work/notarize.zip"
    xcrun stapler staple "$app"
fi

dmg="$OUT/Paperboat-$PAPERBOAT_VERSION.dmg"
ln -s /Applications "$work/dmg/Applications"
hdiutil create -quiet -volname "Paperboat $PAPERBOAT_VERSION" -srcfolder "$work/dmg" -format UDZO -ov "$dmg"
if [ "$IDENTITY" != - ]; then
    codesign --force "$DMG_TIMESTAMP" --sign "$IDENTITY" "$dmg"
fi
if [ -n "${PAPERBOAT_NOTARY_PROFILE:-}" ]; then
    notarize "$dmg"
    xcrun stapler staple "$dmg"
fi

# The Homebrew cask points at this disk image among the release's files on
# GitHub; its checksum is taken after stapling, which changes the file.
case "$PAPERBOAT_DOWNLOADS" in
https://github.com/*/releases/latest/download)
    sum=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
    sed -i '' -E "s/^  version \".*\"/  version \"$PAPERBOAT_VERSION\"/; s/^  sha256 \".*\"/  sha256 \"$sum\"/" Casks/paperboat.rb
    echo "Casks/paperboat.rb: $PAPERBOAT_VERSION, $sum (copy it to the tap repository with the release)" ;;
esac

cp "$dmg" "$OUT/Paperboat.dmg"

# The feed lists this release only: its disk image is the one next to it.
cp "$dmg" "$work/feed/"
"$SPARKLE_BIN/generate_appcast" "${KEY[@]}" --download-url-prefix "$PAPERBOAT_DOWNLOADS/" \
    --maximum-deltas 0 -o "$work/feed/appcast.xml" "$work/feed" > "$work/appcast.log" 2>&1 \
    || { cat "$work/appcast.log" >&2; exit 1; }
cp "$work/feed/appcast.xml" "$OUT/paperboat-appcast.xml"
# Ferry 0.5.0 and earlier look for ferry-appcast.xml at the same place: GitHub
# sends the repository's former address on to the renamed one, so the same
# feed under that name brings them this release.
cp "$work/feed/appcast.xml" "$OUT/ferry-appcast.xml"
echo "packaged: $dmg, $OUT/Paperboat.dmg, $OUT/paperboat-appcast.xml, $OUT/ferry-appcast.xml"
echo "release $PAPERBOAT_VERSION ($PAPERBOAT_BUILD) in $OUT/; it goes to $PAPERBOAT_DOWNLOADS/"
[ -n "${PAPERBOAT_NOTARY_PROFILE:-}" ] || echo "not notarized: another Mac will refuse to open these until PAPERBOAT_NOTARY_PROFILE is given"
