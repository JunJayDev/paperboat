#!/bin/bash
# Makes the public README's screenshots of the first-use screens,
# public/.github/assets/{setup,choose,pair}-{en,zh}-{light,dark}.png, from
# Scripts/first-use-test.sh's pictures of the real apps (made-up facts, no
# network): the setup window of sharing this Mac's windows (Paperboat Host's
# first state), the Macs found, and the boxes for the other
# Mac's pairing number.
#
#   Scripts/readme-shots.sh [work-dir]          default build/readme-shots
#
# The test's windows show on this Mac's screen while it runs.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=${1:-build/readme-shots}
mkdir -p "$WORK"
swiftc -O -o "$WORK/readme-shots" Scripts/readme-shots.swift
for language in en zh; do
    [ "$language" = en ] && locale=en || locale=zh-Hans
    PAPERBOAT_TEST_LANGUAGE=$locale Scripts/first-use-test.sh "$WORK/$language" > /dev/null
    for appearance in light dark; do
        out=public/.github/assets
        "$WORK/readme-shots" "$WORK/$language/host/$appearance/first/window.png" "$out/setup-$language-$appearance.png" "$appearance"
        "$WORK/readme-shots" "$WORK/$language/client/$appearance/found/picker-window.png" "$out/choose-$language-$appearance.png" "$appearance"
        "$WORK/readme-shots" "$WORK/$language/client/$appearance/screens-found/pairing-number.png" "$out/pair-$language-$appearance.png" "$appearance"
    done
done
echo "wrote public/.github/assets/{setup,choose,pair}-{en,zh}-{light,dark}.png"
