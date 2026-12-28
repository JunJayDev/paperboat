#!/bin/bash
# Paperboat and Paperboat Host in English and in Chinese, in light and dark, on this
# Mac alone: Scripts/first-use-test.sh (the host's setup window and pairing
# question, the client's list before a host is chosen) and, against the mock
# host, Tests/e2e/mock-language.json (the list while connected, the bar
# outside a window, the note on reaching the host from elsewhere, the
# explanation for a host without a virtual microphone).
#
#   Scripts/language-test.sh [out-dir]          default build/evidence/english
#
# With ImageMagick (montage), a contact sheet per part goes into <out-dir>:
# host-sheet.png, client-sheet.png, list-sheet.png.
#
# Each language's pictures land in <out-dir>/<en|zh-Hans>/: first-use/ as
# first-use-test.sh lays them out, connected-<appearance>/ with the mock
# run's dump. Checks that the app menu speaks the language asked for. Run
# Scripts/build.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=${1:-build/evidence/english}
mkdir -p "$ROOT"
ROOT=$(cd "$ROOT" && pwd)
for language in en zh-Hans; do
    PAPERBOAT_TEST_LANGUAGE=$language Scripts/first-use-test.sh "$ROOT/$language/first-use" | tail -1
    for appearance in light dark; do
        dir="$ROOT/$language/connected-$appearance"
        PAPERBOAT_CLIENT_ARGS="--appearance $appearance -AppleLanguages ($language)" \
            Scripts/mock-test.sh Tests/e2e/mock-language.json "$dir" > /dev/null
        expected=$([ "$language" = en ] && echo "About Paperboat" || echo "关于 Paperboat")
        python3 - "$dir/here.json" "$expected" <<'EOF'
import json, sys
state = json.load(open(sys.argv[1]))
menu = state["appMenu"]
if menu[:1] != [sys.argv[2]]:
    sys.exit(f"FAILED: {sys.argv[1]}: the app menu starts {menu[:1]}, not {sys.argv[2]!r}")
print(f"{sys.argv[1]}: {' | '.join(menu)}")
print(f"  dock menu: {' | '.join(state['dockMenu'])}")
EOF
        for picture in list list-here away microphone-help bar; do
            [ -f "$dir/$picture.png" ] || echo "missing: $dir/$picture.png" >&2
        done
    done
done

# One contact sheet per part, when ImageMagick's montage is there: a row per
# language and appearance (en light, en dark, zh-Hans light, zh-Hans dark).
if command -v montage > /dev/null; then
    # <sheet> <picture paths relative to <out-dir>/<language>/, with APPEARANCE for light or dark>
    sheet() {
        local out=$1 pictures=() language appearance picture
        shift
        for language in en zh-Hans; do
            for appearance in light dark; do
                for picture in "$@"; do
                    picture="$ROOT/$language/${picture//APPEARANCE/$appearance}"
                    if [ -f "$picture" ]; then pictures+=("$picture"); else pictures+=("xc:#888"); echo "missing: $picture" >&2; fi
                done
            done
        done
        montage "${pictures[@]}" -tile "$#x4" -geometry 520x640+10+10 -background '#8a8f94' "$ROOT/$out"
        echo "contact sheet: $ROOT/$out"
    }
    H=first-use/host/APPEARANCE
    sheet host-sheet.png $H/first/window.png $H/screen-waiting/window.png $H/screen-asked/window.png \
        $H/screen-restart/window.png $H/accessibility-asked/window.png $H/ready/window.png $H/ready-login/window.png
    C=first-use/client/APPEARANCE
    sheet client-sheet.png $C/searching/picker-window.png $C/found/picker-window.png $C/screens-found/found-both.png \
        $C/screens-found/tailscale-open.png $C/screens-found/address-open.png $C/none/picker-window.png \
        $C/paired-not-found/picker-window.png $C/local-network-denied/picker-window.png \
        $C/screens-none/tailscale-not-installed.png $C/screens-found/connecting.png $C/screens-found/pairing-contacting.png \
        $C/screens-found/pairing-code.png $C/screens-found/failed.png $C/screens-none/failed-none.png $C/screens-found/replaced.png
    sheet list-sheet.png connected-APPEARANCE/list.png connected-APPEARANCE/list-here.png \
        connected-APPEARANCE/away.png connected-APPEARANCE/microphone-help.png
fi
echo "language test finished: $ROOT"
