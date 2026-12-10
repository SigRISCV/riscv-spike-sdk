#!/bin/sh
set -eu
requests=${1:-20}
case "$requests" in ''|*[!0-9]*|0) exit 2;; esac
/sbin/ifconfig lo0 inet 127.0.0.1 up
work=$(mktemp -d /tmp/app-memcached.XXXXXX)
timer_pid=
server_pid=
cleanup() {
    if [ -n "$server_pid" ]; then kill -TERM "$server_pid" 2>/dev/null || true; fi
    if [ -n "$timer_pid" ]; then wait "$timer_pid" 2>/dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT HUP INT TERM
/usr/bin/time -l -o "$work/server.time" /bin/sh -c \
    'echo $$ > "$1"; exec ./memcached -u root -l 127.0.0.1 -p 11211 -U 0 -t 1 -m 32 -c 64' \
    app-server "$work/server.pid" > "$work/server.log" 2>&1 &
timer_pid=$!
attempt=0
while :; do
    if [ -s "$work/server.pid" ]; then server_pid=$(cat "$work/server.pid"); fi
    printf 'version\r\nquit\r\n' | nc -w 2 127.0.0.1 11211 > "$work/probe" || true
    if grep -q '^VERSION 1.6.38' "$work/probe"; then break; fi
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ] || ! kill -0 "$timer_pid" 2>/dev/null; then
        cat "$work/server.log"
        exit 1
    fi
    sleep 1
done
value=0123456789abcdef0123456789abcdef
: > "$work/input"
: > "$work/expected"
key=0
while [ "$key" -lt 32 ]; do
    printf 'set key%s 0 0 32\r\n%s\r\n' "$key" "$value" >> "$work/input"
    printf 'STORED\r\n' >> "$work/expected"
    key=$((key + 1))
done
completed=0
while [ "$completed" -lt "$requests" ]; do
    key=$((completed % 32))
    printf 'set key%s 0 0 32\r\n%s\r\nget key%s\r\n' "$key" "$value" "$key" >> "$work/input"
    printf 'STORED\r\nVALUE key%s 0 32\r\n%s\r\nEND\r\n' "$key" "$value" >> "$work/expected"
    completed=$((completed + 1))
done
printf 'quit\r\n' >> "$work/input"
nc -w 10 127.0.0.1 11211 < "$work/input" > "$work/received"
cmp "$work/expected" "$work/received"
kill -TERM "$server_pid"
wait "$timer_pid"
server_pid=
timer_pid=
awk '/maximum resident set size/ { print "APP_SERVER_RSS_KIB", $1 }' "$work/server.time"
echo "APP_OK memcached pairs=$completed preload=32 value_bytes=32"
