#!/bin/bash
# Integration test against the mock ProPresenter server.
# Run from the repo root:  bash tests/run_integration_mock.sh
# Requires: lua 5.4 with luasocket (luarocks install luasocket), python3.
set -u
PORT=10250

eval "$(luarocks path)"

python3 tests/mock_propresenter.py $PORT normal &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null' EXIT

# Wait until the mock actually accepts requests (up to 10s)
for _ in $(seq 1 100); do
    if curl -s -m 1 "http://127.0.0.1:$PORT/version" >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done

OUTPUT=$(lua tests/integration_live.lua 127.0.0.1 $PORT 5)
RC=$?
echo "$OUTPUT"

# Content assertions on the final rendered state
FAIL=0
assert_contains() {
    if ! echo "$OUTPUT" | grep -qF "$1"; then
        echo "ASSERT FAIL: missing '$1'"
        FAIL=1
    fi
}
assert_contains "INTEGRATION PASS"
assert_contains "TITLE:  MA3 Plugin Test - 3 slides"
assert_contains "> | MA3 Plugin Test - 3 slides"
assert_contains "|   1 |   3"        # active row: slide 1 of 3
assert_contains "Header 1"
assert_contains "MA3 Plugin Test - 0 slides"
assert_contains "very long name"

if [ $RC -eq 0 ] && [ $FAIL -eq 0 ]; then
    echo "MOCK INTEGRATION PASS"
    exit 0
fi
echo "MOCK INTEGRATION FAIL (rc=$RC)"
exit 1
