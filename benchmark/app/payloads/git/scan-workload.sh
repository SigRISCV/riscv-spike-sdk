#!/bin/sh
set -eu
binary="$(pwd)/git"
work=$(mktemp -d /tmp/app-git-scan.XXXXXX)
trap 'rm -rf "$work"' EXIT HUP INT TERM
export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
cd scan-fixture
"$binary" -c safe.directory='*' ls-files --stage > "$work/index"
cmp ../scan-index.expected "$work/index"
"$binary" hash-object --stdin-paths < ../scan-paths.txt > "$work/hashes"
cmp ../scan-hashes.expected "$work/hashes"
echo 'APP_OK git scan_files=2048 bytes=16777216 git_invocations=2'
