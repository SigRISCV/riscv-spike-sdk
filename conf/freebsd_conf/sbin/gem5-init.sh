#!/bin/sh
# Fast gem5 guest init_script (runs right after /sbin/init opens /dev/console,
# skipping slow /etc/rc daemons; completely unused unless init_script= is passed).
export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
export LD_LIBRARY_PATH=/usr/local/lib

mount -u -w /
mkdir -p /tmp /bench
mount -t tmpfs tmpfs /tmp 2>/dev/null || true

if [ "$(kenv gem5_ckpt 2>/dev/null)" = "1" ]; then
    sync
    /sbin/m5 checkpoint
fi

if [ -e /dev/vtbd1p1 ]; then
    mount -o ro /dev/vtbd1p1 /bench || true
fi

/sbin/m5 readfile > /tmp/gem5_run.sh
if [ -s /tmp/gem5_run.sh ]; then
    chmod 700 /tmp/gem5_run.sh
    /bin/sh /tmp/gem5_run.sh
fi

/sbin/m5 exit
