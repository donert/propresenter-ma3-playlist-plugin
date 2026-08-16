#!/bin/bash
# Integration tests against the mock ProPresenter server, run in two
# scenarios: "normal" (playlist/active populated) and "focusedonly"
# (playlist/active null, playlist identity comes from playlist/focused —
# the ProPresenter 21.3 behavior seen in live testing).
# Run from the repo root:  bash tests/run_integration_mock.sh
# Requires: lua 5.4 with luasocket (luarocks install luasocket), python3.
set -u
PORT=10250

eval "$(luarocks path)"

overall=0

run_scenario() {
    local scenario=$1
    python3 tests/mock_propresenter.py $PORT "$scenario" &
    local mock_pid=$!

    for _ in $(seq 1 100); do
        if curl -s -m 1 "http://127.0.0.1:$PORT/version" >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done

    OUTPUT=$(lua tests/integration_live.lua 127.0.0.1 $PORT 5)
    local rc=$?
    echo "$OUTPUT"
    kill $mock_pid 2>/dev/null
    wait $mock_pid 2>/dev/null

    local fail=0
    assert_contains() {
        if ! echo "$OUTPUT" | grep -qF "$1"; then
            echo "ASSERT FAIL [$scenario]: missing '$1'"
            fail=1
        fi
    }
    assert_contains "INTEGRATION PASS"
    assert_contains "TITLE:  MA3 Plugin Test Playlist"
    assert_contains "> | MA3 Plugin Test - 3 slides"
    assert_contains "|   1 |   3"        # active row: slide 1 of 3
    assert_contains "Header 1"
    assert_contains "MA3 Plugin Test - 0 slides"
    assert_contains "very long name"
    # Live sync (TC-I01): the phantom sequence is materialized once the
    # slide counts are in, and the live slide (index 0 -> cue 3.01) is
    # highlighted by a driven Goto.
    assert_contains "SYNC: Delete Sequence 9001 /NoConfirm"
    assert_contains "SYNC: Store Sequence 9001 Cue 3.01 /NoConfirm"
    assert_contains "SYNC: Goto Sequence 9001 Cue 3.01 /NoConfirm"

    if [ $rc -ne 0 ] || [ $fail -ne 0 ]; then
        echo "SCENARIO $scenario: FAIL (rc=$rc)"
        overall=1
    else
        echo "SCENARIO $scenario: PASS"
    fi
}

echo "===== scenario: normal ====="
run_scenario normal
echo "===== scenario: focusedonly ====="
run_scenario focusedonly

if [ $overall -eq 0 ]; then
    echo "MOCK INTEGRATION PASS"
    exit 0
fi
echo "MOCK INTEGRATION FAIL"
exit 1
