#!/bin/bash
# First use on both Macs, with made-up facts, in light and dark:
#
# 1. Paperboat Host's setup window in each of its states (`--setup-test`, see
#    MadeUpSetup in Sources/PaperboatHost/SetupWindow.swift), captured, and its
#    buttons pressed; its pairing question (`--pairing-prompt-test`).
# 2. Paperboat's window list before a host is chosen (`--network-fixture`,
#    `--picker-shot`): still looking, nothing found, a paired Mac not found,
#    the local network refused, a Mac found; then, with `--picker-script`
#    (see Sources/Paperboat/PickerTest.swift), the rows for Tailscale, for an
#    address and for sharing this Mac opened, connecting, pairing, not connected, replaced
#    by another device, and its buttons pressed.
#
#   Scripts/first-use-test.sh [out-dir]          default build/evidence/first-use
#
# PAPERBOAT_TEST_LANGUAGE=en (or zh-Hans) runs both apps in that language instead
# of this Mac's.
#
# Nothing reaches the system: no permission is asked, no login item is
# changed, the host opens no listener and the client looks for no host. Both
# are copies of the built apps under identifiers of their own with home
# folders of their own (Scripts/test-bundle.sh), and neither takes the
# keyboard. The host's states land in <out-dir>/host/<appearance>/<state>/
# (window.png, state.json), its button presses in <out-dir>/host/buttons/;
# the client's in <out-dir>/client/<appearance>/<state>/ (picker-window.png,
# picker.json) and <out-dir>/client/<appearance>/<run>/<shot>.png, its button
# presses in <out-dir>/client/buttons/. Run Scripts/build.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=${1:-build/evidence/first-use}
mkdir -p "$ROOT/host" "$ROOT/client"
ROOT=$(cd "$ROOT" && pwd)
OUT=$ROOT/host
APP=$(Scripts/test-bundle.sh "build/Paperboat.app/Contents/Library/LoginItems/Paperboat Host.app" "$OUT/app" com.whyeung.ferry.host.test)
CLIENT=$(Scripts/test-bundle.sh build/Paperboat.app "$ROOT/client/app" com.whyeung.ferry.test)
mkdir -p "$OUT/home"
LANGUAGE=()
[ -n "${PAPERBOAT_TEST_LANGUAGE:-}" ] && LANGUAGE=(-AppleLanguages "($PAPERBOAT_TEST_LANGUAGE)")
HOST=
trap '[ -n "$HOST" ] && kill $HOST 2>/dev/null || true' EXIT

# <dir> <python expression that must hold for state.json, as s>
wait_for() {
    for _ in $(seq 1 60); do
        python3 -c "import json,sys; s=json.load(open(sys.argv[1])); sys.exit(0 if ($2) else 1)" "$1/state.json" 2>/dev/null && return 0
        sleep 0.25
    done
    echo "FAILED: $1: $2" >&2
    return 1
}

SEQ=0
press() { # <dir> <button> [shot name]
    SEQ=$((SEQ + 1))
    if [ "$2" = shot ]; then
        # A picture left by an earlier run would pass for this one's.
        for old in "$1/$3.png" "$1/$3-popover.png"; do
            [ -f "$old" ] && mv "$old" "${old%.png}.previous.png"
        done
        echo "{\"seq\": $SEQ, \"press\": \"shot\", \"name\": \"$3\"}" > "$1/command.json"
        for _ in $(seq 1 40); do [ -f "$1/$3.png" ] && return 0; sleep 0.25; done
        echo "FAILED: no picture $1/$3.png" >&2
        return 1
    fi
    echo "{\"seq\": $SEQ, \"press\": \"$2\"}" > "$1/command.json"
    sleep 1.2
}

start() { # <dir> <appearance>
    SEQ=0
    # A command left by an earlier run would hide this run's, which count from 1 again.
    [ -f "$1/command.json" ] && mv "$1/command.json" "$1/command.previous.json"
    CFFIXED_USER_HOME="$OUT/home" "$APP/Contents/MacOS/PaperboatHost" --setup-test "$1" --appearance "$2" \
        ${LANGUAGE[@]+"${LANGUAGE[@]}"} > "$1/stderr.log" 2>&1 &
    HOST=$!
}

stop() {
    kill $HOST 2>/dev/null || true
    wait $HOST 2>/dev/null || true
    HOST=
}

# <name> <facts.json> <store.json>
STATES=(
    "first|{\"screenRecording\": \"missing\", \"accessibility\": \"missing\"}|{}"
    "screen-asked|{\"screenRecording\": \"missing\", \"accessibility\": \"missing\"}|{\"asked\": [\"screenRecording\"]}"
    "screen-restart|{\"screenRecording\": \"restart\", \"accessibility\": \"missing\"}|{\"asked\": [\"screenRecording\"]}"
    "accessibility-asked|{\"screenRecording\": \"granted\", \"accessibility\": \"missing\"}|{\"asked\": [\"screenRecording\", \"accessibility\"]}"
    "ready|{\"screenRecording\": \"granted\", \"accessibility\": \"granted\", \"localHostName\": \"Mac-mini.local\"}|{\"record\": \"shown\"}"
    "ready-login|{\"screenRecording\": \"granted\", \"accessibility\": \"granted\", \"loginItem\": true, \"localHostName\": \"Mac-mini.local\"}|{\"record\": \"shown\"}"
)
for appearance in light dark; do
    for entry in "${STATES[@]}"; do
        IFS='|' read -r name facts store <<< "$entry"
        dir="$OUT/$appearance/$name"
        mkdir -p "$dir"
        echo "$facts" > "$dir/facts.json"
        echo "$store" > "$dir/store.json"
        [ -f "$dir/state.json" ] && mv "$dir/state.json" "$dir/state.previous.json"
        start "$dir" "$appearance"
        wait_for "$dir" "s['shown']"
        sleep 0.8
        press "$dir" shot window
        stop
        echo "$appearance/$name: $(python3 -c "import json,sys; s=json.load(open(sys.argv[1])); print(', '.join('%s %s -> %s (%s)' % (r['permission'], r['grant'], r['action'] or 'nothing', r['shows']) for r in s['rows']))" "$dir/state.json")"
    done
    # Just asked: the row waits for the system, then offers System Settings.
    dir="$OUT/$appearance/screen-waiting"
    mkdir -p "$dir"
    echo '{"screenRecording": "missing", "accessibility": "missing"}' > "$dir/facts.json"
    echo '{}' > "$dir/store.json"
    [ -f "$dir/state.json" ] && mv "$dir/state.json" "$dir/state.previous.json"
    start "$dir" "$appearance"
    wait_for "$dir" "s['shown']"
    press "$dir" screenRecording
    wait_for "$dir" "s['rows'][0]['shows'] == 'waiting'"
    press "$dir" shot window
    wait_for "$dir" "s['rows'][0]['shows'] == 'openSettings'"
    stop
    echo "$appearance/screen-waiting: waiting, then openSettings"
done

# The question a pairing asks on the host.
for appearance in light dark; do
    dir="$OUT/$appearance/pairing"
    mkdir -p "$dir"
    CFFIXED_USER_HOME="$OUT/home" "$APP/Contents/MacOS/PaperboatHost" --pairing-prompt-test "$dir/window.png" \
        --appearance "$appearance" ${LANGUAGE[@]+"${LANGUAGE[@]}"} > "$dir/stderr.log" 2>&1 || true
    [ -f "$dir/window.png" ] || { echo "FAILED: no picture of the pairing question ($appearance)" >&2; exit 1; }
    echo "$appearance/pairing: captured"
done

# When it comes up by itself: not once everything was in place before, nor
# for a host from before the window that has everything.
for entry in "done|{\"record\": \"done\"}" "earlier-host|{\"earlierHost\": true}"; do
    IFS='|' read -r name store <<< "$entry"
    dir="$OUT/launch/$name"
    mkdir -p "$dir"
    echo '{"screenRecording": "granted", "accessibility": "granted"}' > "$dir/facts.json"
    echo "$store" > "$dir/store.json"
    [ -f "$dir/state.json" ] && mv "$dir/state.json" "$dir/state.previous.json"
    start "$dir" light
    wait_for "$dir" "not s['shown'] and s['record'] == 'done'"
    stop
    echo "launch/$name: not shown"
done

# The buttons: the system's question, then the way to System Settings; the
# login item; Done; the menu's item brings it back.
dir="$OUT/buttons"
mkdir -p "$dir"
echo '{"screenRecording": "missing", "accessibility": "missing"}' > "$dir/facts.json"
echo '{}' > "$dir/store.json"
[ -f "$dir/state.json" ] && mv "$dir/state.json" "$dir/state.previous.json"
start "$dir" light
wait_for "$dir" "s['shown'] and s['rows'][0]['action'] == 'ask screenRecording'"
press "$dir" screenRecording
wait_for "$dir" "s['rows'][0]['action'] == 'open settings for screenRecording' and s['rows'][0]['offersRelaunch']"
press "$dir" screenRecording
press "$dir" login
wait_for "$dir" "s['loginItem']"
press "$dir" login
wait_for "$dir" "not s['loginItem']"
press "$dir" shot after-presses
echo '{"screenRecording": "granted", "accessibility": "granted"}' > "$dir/facts.json"
wait_for "$dir" "s['ready']"
press "$dir" link
press "$dir" done
wait_for "$dir" "not s['shown']"
press "$dir" menu
wait_for "$dir" "s['shown']"
stop
# Reopen: quits, to be opened again.
echo '{"screenRecording": "restart", "accessibility": "granted"}' > "$dir/facts.json"
start "$dir" light
wait_for "$dir" "s['shown'] and s['rows'][0]['shows'] == 'reopen'"
press "$dir" screenRecording
wait $HOST 2>/dev/null || true
HOST=
grep -E "setup(-test)?:" "$OUT/home/Library/Logs/Paperboat/host.log" | tail -40 | cut -c14- > "$dir/log.txt"
cat "$dir/log.txt"
for wanted in "would ask the system for screenRecording" "would open x-apple.systempreferences" "would turn the login item on" \
              "would turn the login item off" "would open https://github.com/JunJayDev/paperboat" "setup: done" "would quit and open"; do
    grep -q "$wanted" "$dir/log.txt" || { echo "FAILED: the host's buttons: no \"$wanted\" in $dir/log.txt" >&2; exit 1; }
done

# 2. The client's window list. <name> <fixture> <paired: yes|no> <what the list must show>
CLIENT_STATES=(
    "searching|{\"status\": null, \"hasApp\": false, \"searching\": true}|no|searching"
    "none|{\"status\": null, \"hasApp\": false, \"searching\": false}|no|none install"
    "paired-not-found|{\"status\": null, \"hasApp\": false, \"searching\": false}|yes|none notFound"
    "local-network-denied|{\"status\": null, \"hasApp\": false, \"searching\": false, \"localNetworkDenied\": true}|no|denied localNetworkDenied"
    "found|{\"status\": null, \"hasApp\": false, \"searching\": false, \"lan\": [{\"id\": \"0E0D3C55-8B1A-4C35-9A55-3F0F3C7C2B10\", \"name\": \"Mac mini\", \"address\": \"mac-mini.local\"}]}|no|list choose"
)
for appearance in light dark; do
    for entry in "${CLIENT_STATES[@]}"; do
        IFS='|' read -r name fixture paired expected <<< "$entry"
        dir="$ROOT/client/$appearance/$name"
        home="$dir/home"
        mkdir -p "$home"
        echo "$fixture" > "$dir/fixture.json"
        if [ "$paired" = yes ]; then
            mkdir -p "$home/Library/Application Support/Paperboat/paired"
            python3 -c 'import base64,json,os,sys; json.dump({"id": "7B4E2A10-5C3D-4E8F-9A1B-2C3D4E5F6A7B", "name": "Mac mini", "key": base64.b64encode(os.urandom(32)).decode(), "added": "2026-11-24T00:00:00Z"}, open(sys.argv[1], "w"))' \
                "$home/Library/Application Support/Paperboat/paired/7B4E2A10-5C3D-4E8F-9A1B-2C3D4E5F6A7B.json"
        fi
        [ -f "$dir/picker.json" ] && mv "$dir/picker.json" "$dir/picker.previous.json"
        [ -f "$dir/picker-window.png" ] && mv "$dir/picker-window.png" "$dir/picker-window.previous.png"
        CFFIXED_USER_HOME="$home" "$CLIENT/Contents/MacOS/Paperboat" --network-fixture "$dir/fixture.json" --dump "$dir" \
            --picker-shot 2 --quit-after 20 --quiet --mute --appearance "$appearance" ${LANGUAGE[@]+"${LANGUAGE[@]}"} > "$dir/stderr.log" 2>&1 || true
        shown=$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(s["nearby"], s["guide"])' "$dir/picker.json")
        # "<nearby> <guide>", or the nearby part alone.
        if [ "$shown" != "$expected" ] && [ "${shown%% *}" != "$expected" ]; then
            echo "FAILED: client $appearance/$name shows $shown, not $expected" >&2
            exit 1
        fi
        [ -f "$dir/picker-window.png" ] || { echo "FAILED: no picture of client $appearance/$name" >&2; exit 1; }
        echo "client $appearance/$name: $shown"
    done
done
# The rest of the client's screens, through --picker-script: its buttons only
# log what they would do. <run> <fixture> <steps>
RUNNING='{"BackendState": "Running", "Self": {"HostName": "MacBook", "DNSName": "macbook.example.ts.net.", "OS": "macOS", "Online": true}, "Peer": {}}'
MINI='{"id": "0E0D3C55-8B1A-4C35-9A55-3F0F3C7C2B10", "name": "Mac mini", "address": "mac-mini.local"}'
STUDIO='{"id": "5A1C2B3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D", "name": "Studio", "address": "studio.example.ts.net"}'
REASON=$(python3 -c 'import sys; print("连不上对方 Mac，请确认两台 Mac 在同一个网络。" if sys.argv[1].startswith("zh") else "Can\x27t reach the other Mac. Check that both Macs are on the same network.")' "${PAPERBOAT_TEST_LANGUAGE:-en}")
CLIENT_RUNS=(
    "screens-found|{\"status\": $RUNNING, \"hasApp\": true, \"searching\": false, \"lan\": [$MINI], \"hosts\": [$MINI, $STUDIO]}|[{\"wait\": 1.5}, {\"shot\": \"found-both\"}, {\"press\": \"tailscale\"}, {\"wait\": 0.6}, {\"shot\": \"tailscale-open\"}, {\"press\": \"tailscale\"}, {\"press\": \"share\"}, {\"wait\": 0.6}, {\"shot\": \"share-open\"}, {\"press\": \"share\"}, {\"press\": \"address\"}, {\"type\": \"mac-mini.local\"}, {\"wait\": 0.6}, {\"shot\": \"address-open\"}, {\"state\": {\"status\": \"connecting\", \"address\": \"mac-mini.local\"}}, {\"shot\": \"connecting\"}, {\"state\": {\"status\": \"contacting\", \"host\": \"mac-mini.local\"}}, {\"shot\": \"pairing-contacting\"}, {\"state\": {\"status\": \"confirming\", \"code\": \"482913\", \"host\": \"Mac mini\"}}, {\"shot\": \"pairing-code\"}, {\"state\": {\"status\": \"askingNumber\", \"host\": \"Mac mini\"}}, {\"wait\": 0.6}, {\"shot\": \"pairing-number\"}, {\"state\": {\"status\": \"failed\", \"reason\": \"$REASON\", \"address\": \"mac-mini.local\"}}, {\"shot\": \"failed\"}, {\"state\": {\"status\": \"replaced\", \"hostName\": \"Mac mini\"}}, {\"shot\": \"replaced\"}, {\"quit\": true}]"
    "screens-none|{\"status\": null, \"hasApp\": false, \"searching\": false}|[{\"wait\": 1.5}, {\"press\": \"tailscale\"}, {\"wait\": 0.6}, {\"shot\": \"tailscale-not-installed\"}, {\"state\": {\"status\": \"failed\", \"reason\": \"$REASON\", \"address\": \"mac-mini.local\"}}, {\"shot\": \"failed-none\"}, {\"state\": {\"status\": \"choosing\", \"sharing\": true, \"sharingReady\": false}}, {\"wait\": 0.6}, {\"shot\": \"sharing-missing\"}, {\"state\": {\"status\": \"choosing\", \"sharing\": true, \"sharingReady\": true}}, {\"wait\": 0.6}, {\"shot\": \"sharing-ready\"}, {\"quit\": true}]"
)
for appearance in light dark; do
    for entry in "${CLIENT_RUNS[@]}"; do
        IFS='|' read -r name fixture steps <<< "$entry"
        dir="$ROOT/client/$appearance/$name"
        mkdir -p "$dir/home"
        echo "$fixture" > "$dir/fixture.json"
        echo "$steps" > "$dir/steps.json"
        for shot in $(python3 -c 'import json,sys; print(" ".join(s["shot"] for s in json.load(open(sys.argv[1])) if "shot" in s))' "$dir/steps.json"); do
            [ -f "$dir/$shot.png" ] && mv "$dir/$shot.png" "$dir/$shot.previous.png"
        done
        CFFIXED_USER_HOME="$dir/home" "$CLIENT/Contents/MacOS/Paperboat" --network-fixture "$dir/fixture.json" --dump "$dir" \
            --picker-script "$dir/steps.json" --quit-after 40 --quiet --mute --appearance "$appearance" \
            ${LANGUAGE[@]+"${LANGUAGE[@]}"} > "$dir/stderr.log" 2>&1 || true
        for shot in $(python3 -c 'import json,sys; print(" ".join(s["shot"] for s in json.load(open(sys.argv[1])) if "shot" in s))' "$dir/steps.json"); do
            [ -f "$dir/$shot.png" ] || { echo "FAILED: no picture of client $appearance/$name/$shot" >&2; exit 1; }
        done
        echo "client $appearance/$name: $(ls "$dir" | grep -c '\.png$') pictures"
    done
done

# The client's buttons: each logs what it would do.
dir="$ROOT/client/buttons"
mkdir -p "$dir/home"
echo "{\"status\": null, \"hasApp\": true, \"searching\": false, \"lan\": [$MINI]}" > "$dir/fixture.json"
cat > "$dir/steps.json" <<EOF
[{"wait": 1.0}, {"press": "choose", "host": "Mac mini"}, {"press": "address"}, {"type": "studio.local"},
 {"press": "connect"}, {"press": "pair"}, {"press": "searchAgain"}, {"press": "openLocalNetwork"},
 {"press": "openTailscale"}, {"press": "checkTailscale"}, {"press": "link"},
 {"press": "share"}, {"press": "shareOn"}, {"press": "shareOff"},
 {"state": {"status": "confirming", "code": "123456", "host": "Mac mini"}}, {"press": "cancel"},
 {"state": {"status": "replaced", "hostName": "Mac mini", "address": "mac-mini.local"}}, {"press": "takeBack"},
 {"quit": true}]
EOF
CFFIXED_USER_HOME="$dir/home" "$CLIENT/Contents/MacOS/Paperboat" --network-fixture "$dir/fixture.json" --dump "$dir" \
    --picker-script "$dir/steps.json" --quit-after 40 --quiet --mute ${LANGUAGE[@]+"${LANGUAGE[@]}"} > "$dir/stderr.log" 2>&1 || true
grep "picker-test: would" "$dir/home/Library/Logs/Paperboat/client.log" | cut -c14- > "$dir/log.txt"
cat "$dir/log.txt"
for wanted in "would connect to Mac mini at mac-mini.local" "would connect to studio.local" "would pair with studio.local" \
              "would look for hosts again" "would open x-apple.systempreferences" "would open Tailscale" \
              "would check Tailscale again" "would open https://github.com/JunJayDev/paperboat" "would cancel pairing" \
              "would connect to mac-mini.local" "would turn sharing on" "would turn sharing off"; do
    grep -q "$wanted" "$dir/log.txt" || { echo "FAILED: the client's buttons: no \"$wanted\" in $dir/log.txt" >&2; exit 1; }
done
echo "first-use test passed: $ROOT"
