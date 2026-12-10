#!/bin/sh
set -eu
test "$(./jq --version)" = 'jq-1.7.1'
result=$(mktemp /tmp/app-jq.XXXXXX)
trap 'rm -f "$result"' EXIT HUP INT TERM
./jq -c '[length, (map(.value) | add)]' input.json > "$result"
cmp expected.json "$result"
echo 'APP_OK jq records=10000 sum=495000'
