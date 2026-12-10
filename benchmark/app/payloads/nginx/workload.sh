#!/bin/sh
set -eu
requests=${1:-20}
case "$requests" in ''|*[!0-9]*|0) exit 2;; esac
/sbin/ifconfig lo0 inet 127.0.0.1 up
work=$(mktemp -d /tmp/app-nginx.XXXXXX)
timer_pid=
cleanup() {
    if [ -s "$work/nginx.pid" ]; then
        kill -QUIT "$(cat "$work/nginx.pid")" 2>/dev/null || true
    fi
    if [ -n "$timer_pid" ]; then wait "$timer_pid" 2>/dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT HUP INT TERM
mkdir "$work/html" "$work/logs"
dd if=/dev/zero of="$work/html/data.bin" bs=1024 count=1 2>/dev/null
cat > "$work/nginx.conf" <<'EOF'
pid nginx.pid;
error_log logs/error.log notice;
events { worker_connections 128; }
http {
    access_log off;
    server {
        listen 127.0.0.1:8080;
        location / { root html; }
    }
}
EOF
/usr/bin/time -l -o "$work/server.time" ./nginx -p "$work/" -c nginx.conf \
    -g 'daemon off; master_process off;' > "$work/server.log" 2>&1 &
timer_pid=$!
attempt=0
until fetch -q -T 2 -o "$work/received" http://127.0.0.1:8080/data.bin; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ] || ! kill -0 "$timer_pid" 2>/dev/null; then
        cat "$work/server.log" "$work/logs/error.log" 2>/dev/null || true
        exit 1
    fi
    sleep 1
done
cmp "$work/html/data.bin" "$work/received"
completed=0
while [ "$completed" -lt "$requests" ]; do
    fetch -q -T 5 -o "$work/received" http://127.0.0.1:8080/data.bin
    cmp "$work/html/data.bin" "$work/received"
    completed=$((completed + 1))
done
kill -QUIT "$(cat "$work/nginx.pid")"
wait "$timer_pid"
timer_pid=
awk '/maximum resident set size/ { print "APP_SERVER_RSS_KIB", $1 }' "$work/server.time"
echo "APP_OK nginx requests=$completed bytes=1024"
