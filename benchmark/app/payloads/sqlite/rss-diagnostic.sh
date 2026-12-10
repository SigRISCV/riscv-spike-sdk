#!/bin/sh
set -eu
transactions=${1:-2000}
work=$(mktemp -d /tmp/sqlite-rss-diag.XXXXXX)
trap 'rm -rf "$work"' EXIT
/usr/bin/time -l -o "$work/time" /bin/sh -c \
    'echo $$ > "$1"; exec ./sqlite "$2"' sqlite-rss "$work/pid" "$transactions" \
    > "$work/output" 2> "$work/error" &
timer_pid=$!
attempt=0
until [ -s "$work/pid" ]; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 100 ] || exit 1
    sleep 0.01
done
sqlite_pid=$(cat "$work/pid")
sample=0
while kill -0 "$sqlite_pid" 2>/dev/null && [ "$sample" -lt 60 ]; do
    echo "DIAG_VM_BEGIN $sample"
    /usr/bin/procstat -v "$sqlite_pid" || true
    echo "DIAG_VM_END $sample"
    sample=$((sample + 1))
    sleep 0.05
done
wait "$timer_pid"
echo DIAG_SQLITE_TIME_BEGIN
cat "$work/time"
echo DIAG_SQLITE_TIME_END
cat "$work/error"
cat "$work/output"
