#!/bin/bash
# Runs the Mac client against two mock hosts at once, as two Macs, and takes
# one of them away and brings it back while the client runs:
#
#   Scripts/multi-mock-test.sh <dump-dir> [script.json]
#
# The script (Tests/e2e/mock-multi.json) fetches windows from both, dumps
# "both", and waits for the second Mac to drop; this script stops that mock
# once "both" is written and starts it again, with the same identity, once
# the client has dumped "b-down". What the dumps should show: windows of both
# Macs at once; in "b-down" the same three windows in the same places, the
# second Mac's two with "waiting" true and the first Mac's with false; in
# "b-back" all three again, none of them waiting, with nothing fetched by the
# script in between. Then the script connects a third Mac, a fourth
# that does not answer and a fifth, which is one too many, and leaves the
# fourth.
#
# "Mock A" is reached as localhost on port 27440, "Mock B" as 127.0.0.1 on
# 27442, "Mock C" as ::1 on 27444 (the script names these ports): the client
# keeps which Mac answers at an address, without its port, so mocks on one
# Mac need an address each. Each mock keeps its identity in
# <dump-dir>/state-a, -b or -c, its output in mock-a.log, -b or -c.
# The client is the copy Scripts/mock-test.sh makes, with a home folder of
# its own. Run Scripts/build.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
DUMP=$1
SCRIPT=${2:-Tests/e2e/mock-multi.json}
mkdir -p "$DUMP"
case "$DUMP" in /*) ;; *) DUMP="$PWD/$DUMP" ;; esac
case "$SCRIPT" in /*) ;; *) SCRIPT="$PWD/$SCRIPT" ;; esac
PORT_A=27440
PORT_B=27442
PORT_C=27444
BIN=$(swift build -c release --show-bin-path)
APP=$(Scripts/test-bundle.sh build/Paperboat.app "$DUMP/app" com.whyeung.ferry.test)
mkdir -p "$DUMP/home" "$DUMP/state-a" "$DUMP/state-b" "$DUMP/state-c"

"$BIN/PaperboatMock" --port "$PORT_A" --name "Mock A" --state "$DUMP/state-a" > "$DUMP/mock-a.log" 2>&1 &
MOCK_A=$!
"$BIN/PaperboatMock" --port "$PORT_B" --name "Mock B" --state "$DUMP/state-b" > "$DUMP/mock-b.log" 2>&1 &
MOCK_B=$!
"$BIN/PaperboatMock" --port "$PORT_C" --name "Mock C" --state "$DUMP/state-c" > "$DUMP/mock-c.log" 2>&1 &
MOCK_C=$!
CLIENT=
trap 'kill $MOCK_A $MOCK_B $MOCK_C $CLIENT 2>/dev/null || true' EXIT
sleep 1.5

CFFIXED_USER_HOME="$DUMP/home" "$APP/Contents/MacOS/Paperboat" \
    --host localhost --port "$PORT_A" --host 127.0.0.1 --port "$PORT_B" --dump "$DUMP" \
    --script "$SCRIPT" --pair --quit-after 120 --mute --quiet ${PAPERBOAT_CLIENT_ARGS:-} >/dev/null 2>&1 &
CLIENT=$!

# <file> <seconds>: whether the client wrote it in time.
wait_for() {
    local i
    for ((i = 0; i < $2 * 5; i++)); do
        [ -f "$DUMP/$1" ] && return 0
        kill -0 "$CLIENT" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

if wait_for both.json 60; then
    echo "$(date +%T) stopping Mock B" | tee -a "$DUMP/events.log"
    kill "$MOCK_B" 2>/dev/null || true
    wait "$MOCK_B" 2>/dev/null || true
    if wait_for b-down.json 40; then
        echo "$(date +%T) starting Mock B again" | tee -a "$DUMP/events.log"
        "$BIN/PaperboatMock" --port "$PORT_B" --name "Mock B" --state "$DUMP/state-b" >> "$DUMP/mock-b.log" 2>&1 &
        MOCK_B=$!
    else
        echo "the client never dumped b-down" | tee -a "$DUMP/events.log"
    fi
else
    echo "the client never dumped both" | tee -a "$DUMP/events.log"
fi
wait "$CLIENT" 2>/dev/null || true
CLIENT=
echo "test finished: $SCRIPT"
