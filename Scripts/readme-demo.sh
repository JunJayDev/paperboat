#!/bin/bash
# Makes the README's animation, public/.github/assets/demo-{light,dark}.gif:
# two screens, one behind the other, the Mac mini running Paperboat Host behind
# and this Mac with Paperboat in front, from pictures of the real client on this
# Mac and of the mock host's windows: no second Mac, nothing of the screen but
# Paperboat's own windows. Both READMEs use the same English animation.
#
#   Scripts/readme-demo.sh [work-dir]          default build/readme-demo
#
# For each appearance, Scripts/mock-test.sh runs the client in English
# against the mock host's demo windows (PaperboatMock --demo) through
# Scripts/readme-demo.json, which takes pictures of the window list, the
# fetched windows and the bar (the "shots" step) and notes the menus. The
# client's windows show on this Mac's screen meanwhile. PaperboatMock
# --demo-pictures writes the same demo windows' pictures and menus into
# <work-dir>/<appearance>/mini/ for the Mac mini's own screen.
# Scripts/readme-demo.swift then draws both desktops around those pictures
# (wallpaper, menu bar, Dock, this Mac's pointer), each in a display, and
# ffmpeg makes them a GIF. The pictures and frames stay in
# <work-dir>/<light|dark>/.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=${1:-build/readme-demo}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
command -v ffmpeg > /dev/null || { echo "readme-demo: ffmpeg is needed (brew install ffmpeg)" >&2; exit 1; }
Scripts/build.sh
BIN=$(swift build -c release --show-bin-path)
cp Scripts/readme-demo.swift "$WORK/main.swift"   # two files: the one with the script has to be main.swift
swiftc -O -o "$WORK/readme-demo" "$WORK/main.swift" Sources/PaperboatKit/PaperboatGlyph.swift
for appearance in light dark; do
    dir="$WORK/$appearance"
    mkdir -p "$dir"
    PAPERBOAT_CLIENT_ARGS="--appearance $appearance -AppleLanguages (en)" \
        Scripts/mock-test.sh Scripts/readme-demo.json "$dir" --demo --appearance "$appearance" > /dev/null
    "$BIN/PaperboatMock" --demo-pictures "$dir/mini" --appearance "$appearance"
    "$WORK/readme-demo" "$dir" "$dir/frames" "$appearance" build/Paperboat.app
    gif="public/.github/assets/demo-$appearance.gif"
    # Ordered dithering keeps what does not move the same from frame to
    # frame, so only what changes is stored again.
    ffmpeg -y -loglevel error -framerate 20 -i "$dir/frames/frame-%04d.png" \
        -vf "split[a][b];[a]palettegen=max_colors=256:stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle" \
        "$gif"
    echo "$gif: $(( $(stat -f%z "$gif") / 1024 )) KB"
done
