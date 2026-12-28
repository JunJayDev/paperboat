#!/bin/bash
# Builds build/TailscaleKit.xcframework, the embedded Tailscale node this
# package links: TailscaleKit from github.com/tailscale/libtailscale at the
# commit pinned below, for iPhone and iPad, the iOS simulator and macOS (Paperboat
# Host, and the package's own tests).
#
#   Scripts/build-frameworks.sh            build, or say it is up to date
#   Scripts/build-frameworks.sh --force    build again whatever is there
#   Scripts/build-frameworks.sh --macos    build the Mac's part again and keep
#                                          the others as they are
#
# Package.swift names build/TailscaleKit.xcframework, so run this once after a
# fresh checkout before the package (and an app that uses it) can be built.
# Nothing under build/ is committed.
#
# What it needs: Xcode, git, and any Go from 1.21 on (see go-env.sh: it fetches
# the Go version libtailscale asks for into build/go and leaves the Mac's own
# Go alone). The first run downloads about 1 GB and takes several minutes.
#
# To move to another libtailscale: change LIBTAILSCALE_COMMIT, run this, run
# Scripts/third-party.sh and bring THIRD-PARTY.md up to date with what it
# prints, then run the tests (Tests/servers/tailnet/run.sh, swift test).
#
# Running it again never deletes anything: the sources and Xcode's files of one
# commit live in folders named after it, and a framework that is replaced is
# moved to build/replaced/.
set -euo pipefail

LIBTAILSCALE_REPO=https://github.com/tailscale/libtailscale
LIBTAILSCALE_COMMIT=6e39932dde8ba75d13a79281cb0792d78e74e79f
IOS_MIN=18.0
MACOS_MIN=15.0
# Parts of Tailscale left out of the Go library with its own build tags (the
# sources stay as they are; `go run tailscale.com/cmd/featuretags --list` in
# the libtailscale folder names them all):
#   logtail, netlog  a node would otherwise upload its logs to
#                    log.tailscale.com; an app that embeds it has no say in
#                    that at run time, so it is left out here
#   webclient        Tailscale's web interface and its prebuilt JavaScript,
#                    which nothing here shows
#   captiveportal    asking controlplane.tailscale.com and login.tailscale.com
#                    over plain HTTP whether a Wi-Fi sign-in page is in the
#                    way, whichever control server the node uses; nothing here
#                    shows the answer
#   debugportmapper  a debugging aid nothing here calls
# Everything else is what libtailscale builds by default.
OMIT=ts_omit_logtail,ts_omit_netlog,ts_omit_webclient,ts_omit_captiveportal,ts_omit_debugportmapper
# "ios" as libtailscale's own Makefile passes it.
GO_TAGS_IOS=ios,$OMIT
# The simulator's library only ever runs on a developer's Mac, in trial runs,
# and those must not ask the router of that Mac's network to open a port
# (NAT-PMP, PCP, UPnP). The node on a real iPhone does ask, as every Tailscale
# node does, to be reached directly instead of through a relay, and so does the
# one in Paperboat Host; the tests on a Mac run with TS_DISABLE_PORTMAPPER=1,
# Tailscale's own switch for it, and are skipped without.
GO_TAGS_IOS_SIM=$GO_TAGS_IOS,ts_omit_portmapper
GO_TAGS_MACOS=$OMIT

FORCE=0
MACOS_ONLY=0
for argument in "$@"; do
    case "$argument" in
        --force) FORCE=1 ;;
        --macos) FORCE=1; MACOS_ONLY=1 ;;
        *) echo "usage: $0 [--force | --macos]" >&2; exit 2 ;;
    esac
done

unset GIT_DIR GIT_WORK_TREE
PACKAGE="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$PACKAGE/build"
SHORT="${LIBTAILSCALE_COMMIT:0:12}"
SRC="$BUILD/libtailscale-$SHORT"
DERIVED="$BUILD/derived-$SHORT"
LOGS="$BUILD/logs"
OUT="$BUILD/TailscaleKit.xcframework"
STAMP="$BUILD/TailscaleKit.stamp"
mkdir -p "$BUILD" "$LOGS"

# One line that changes whenever the result would: the pin, the targets, and
# this script itself.
WANT="libtailscale=$LIBTAILSCALE_COMMIT ios=$IOS_MIN macos=$MACOS_MIN tags=$GO_TAGS_IOS/$GO_TAGS_IOS_SIM/$GO_TAGS_MACOS script=$(shasum -a 256 "$0" | cut -c1-16)"

sizes() {
    echo "TailscaleKit.xcframework, per slice (the framework's binary; what an app embeds):"
    local slice binary
    for slice in "$OUT"/*/; do
        binary="$slice/TailscaleKit.framework/TailscaleKit"
        [ -e "$binary" ] || continue
        printf '  %-24s %6.1f MB  %s, minimum OS %s\n' "$(basename "$slice")" \
            "$(echo "$(stat -L -f %z "$binary") / 1048576" | bc -l)" \
            "$(lipo -archs "$binary")" \
            "$(vtool -show-build "$binary" | awk '/minos/ { print $2; exit }')"
    done
}

if [ "$FORCE" = 0 ] && [ -d "$OUT" ] && [ "$(cat "$STAMP" 2>/dev/null || true)" = "$WANT" ]; then
    echo "up to date: $OUT"
    sizes
    exit 0
fi

if [ "$MACOS_ONLY" = 1 ] && [ ! -d "$OUT/ios-arm64" ]; then
    echo "error: --macos keeps the iPhone's part of $OUT, and there is none" >&2; exit 1
fi

source "$PACKAGE/Scripts/go-env.sh"

# 1. The sources, at the pinned commit and nothing else.
if [ ! -d "$SRC/.git" ] || [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$LIBTAILSCALE_COMMIT" ]; then
    echo "fetching libtailscale $SHORT"
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" remote add origin "$LIBTAILSCALE_REPO" 2>/dev/null || git -C "$SRC" remote set-url origin "$LIBTAILSCALE_REPO"
    git -C "$SRC" fetch -q --depth 1 origin "$LIBTAILSCALE_COMMIT"
    git -C "$SRC" checkout -q --detach FETCH_HEAD
fi
if [ "$(git -C "$SRC" rev-parse HEAD)" != "$LIBTAILSCALE_COMMIT" ]; then
    echo "error: $SRC is not at $LIBTAILSCALE_COMMIT" >&2; exit 1
fi
if [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no)" ]; then
    echo "error: the libtailscale sources in $SRC were changed; this build takes them as they are" >&2; exit 1
fi

# 2. The Go part, a static library per platform, where libtailscale's Xcode
# project looks for it (beside its swift folder). The C compiler is clang with
# the platform's SDK and our minimum OS, as in libtailscale's swift/script.
mkdir -p "$BUILD/cc"
compiler() { # name sdk arch flag
    local path="$BUILD/cc/$1"
    printf '#!/bin/sh\nexec "%s" -arch %s -isysroot "%s" %s "$@"\n' \
        "$(xcrun --sdk "$2" --find clang)" "$3" "$(xcrun --sdk "$2" --show-sdk-path)" "$4" > "$path"
    chmod +x "$path"
    # Go splits CC at spaces unless it is quoted.
    echo "\"$path\""
}
archive() { # output goos goarch tags cc
    echo "building $1 with $(cd "$SRC" && "$GO" version | cut -d' ' -f3)"
    # -trimpath: no folder names of this Mac in a binary that ships.
    # -ldflags=-w: no debug information, as libtailscale builds it for iOS.
    (cd "$SRC" && GOOS="$2" GOARCH="$3" CGO_ENABLED=1 CC="$5" \
        "$GO" build -trimpath -ldflags=-w -tags "$4" -buildmode=c-archive -o "$1" .) \
        > "$LOGS/go-$1.log" 2>&1 || { tail -40 "$LOGS/go-$1.log" >&2; echo "error: go build failed, see $LOGS/go-$1.log" >&2; exit 1; }
}
if [ "$MACOS_ONLY" = 0 ]; then
archive libtailscale_ios.a ios arm64 "$GO_TAGS_IOS" "$(compiler clang-iphoneos iphoneos arm64 "-mios-version-min=$IOS_MIN")"
# The simulator on a Mac with Apple silicon, and the Intel one Xcode still
# builds for a generic simulator destination.
archive libtailscale_ios_sim_arm64.a ios arm64 "$GO_TAGS_IOS_SIM" "$(compiler clang-iphonesimulator-arm64 iphonesimulator arm64 "-mios-simulator-version-min=$IOS_MIN")"
archive libtailscale_ios_sim_x86_64.a ios amd64 "$GO_TAGS_IOS_SIM" "$(compiler clang-iphonesimulator-x86_64 iphonesimulator x86_64 "-mios-simulator-version-min=$IOS_MIN")"
lipo -create -output "$SRC/libtailscale_ios_sim.a" "$SRC/libtailscale_ios_sim_arm64.a" "$SRC/libtailscale_ios_sim_x86_64.a"
fi
archive libtailscale.a darwin arm64 "$GO_TAGS_MACOS" "$(compiler clang-macosx macosx arm64 "-mmacos-version-min=$MACOS_MIN")"

# Every Go package that went into the iPhone's library and into the Mac's, with
# its folder, its module and the files of it that are compiled or linked: what
# Scripts/third-party.sh reads the licenses from.
packages() { # goos tags
    (cd "$SRC" && GOOS="$1" GOARCH=arm64 CGO_ENABLED=1 "$GO" list -deps -tags "$2" \
    -f '{{.ImportPath}}{{"\t"}}{{.Dir}}{{"\t"}}{{with .Module}}{{.Path}}{{"\t"}}{{.Version}}{{"\t"}}{{.Dir}}{{else}}{{"\t\t"}}{{end}}{{"\t"}}{{join .GoFiles " "}} {{join .CgoFiles " "}} {{join .SFiles " "}} {{join .CFiles " "}} {{join .HFiles " "}} {{join .SysoFiles " "}}' .)
}
packages ios "$GO_TAGS_IOS" > "$BUILD/go-packages-ios.tsv"
packages darwin "$GO_TAGS_MACOS" > "$BUILD/go-packages-macos.tsv"

# 3. TailscaleKit.framework around each library, with libtailscale's own Xcode
# project. Not signed: the app that embeds it signs it. Local symbols are
# stripped into the dSYM beside it.
framework() { # scheme destination products-folder settings...
    echo "building $1"
    local log="$LOGS/xcodebuild-$3.log"
    xcodebuild build -project "$SRC/swift/TailscaleKit.xcodeproj" -scheme "$1" \
        -derivedDataPath "$DERIVED" -configuration Release -destination "$2" \
        CODE_SIGNING_ALLOWED=NO DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=non-global "${@:4}" \
        > "$log" 2>&1 || { grep -E "error:|\*\* BUILD FAILED" "$log" | head -40 >&2; echo "error: xcodebuild failed, see $log" >&2; exit 1; }
    [ -e "$DERIVED/Build/Products/$3/TailscaleKit.framework/TailscaleKit" ] || { echo "error: no framework in $DERIVED/Build/Products/$3" >&2; exit 1; }
}
if [ "$MACOS_ONLY" = 0 ]; then
framework "TailscaleKit (iOS)" "generic/platform=iOS" Release-iphoneos "IPHONEOS_DEPLOYMENT_TARGET=$IOS_MIN"
framework "TailscaleKit (Simulator)" "generic/platform=iOS Simulator" Release-iphonesimulator "IPHONEOS_DEPLOYMENT_TARGET=$IOS_MIN"
fi
framework "TailscaleKit (macOS)" "platform=macOS,arch=arm64" Release "MACOSX_DEPLOYMENT_TARGET=$MACOS_MIN"

# 4. One xcframework, made under a name of its own and then moved into place.
STAGE="$BUILD/staging/$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$STAGE"
arguments=()
take() { # framework dSYM
    arguments+=(-framework "$1")
    if [ -d "$2" ]; then arguments+=(-debug-symbols "$2"); fi
}
if [ "$MACOS_ONLY" = 1 ]; then
    for slice in "$OUT"/ios-*/; do
        take "${slice%/}/TailscaleKit.framework" "${slice%/}/dSYMs/TailscaleKit.framework.dSYM"
    done
else
    for products in Release-iphoneos Release-iphonesimulator; do
        take "$DERIVED/Build/Products/$products/TailscaleKit.framework" "$DERIVED/Build/Products/$products/TailscaleKit.framework.dSYM"
    done
fi
take "$DERIVED/Build/Products/Release/TailscaleKit.framework" "$DERIVED/Build/Products/Release/TailscaleKit.framework.dSYM"
xcodebuild -create-xcframework "${arguments[@]}" -output "$STAGE/TailscaleKit.xcframework" > "$LOGS/xcframework.log" 2>&1 \
    || { cat "$LOGS/xcframework.log" >&2; exit 1; }
if [ -e "$OUT" ]; then
    mkdir -p "$BUILD/replaced"
    mv "$OUT" "$BUILD/replaced/$(basename "$STAGE")-TailscaleKit.xcframework"
    echo "the framework that was there is now in $BUILD/replaced/ and can be thrown away"
fi
mv "$STAGE/TailscaleKit.xcframework" "$OUT"
echo "$WANT" > "$STAMP"

echo "built: $OUT"
sizes
