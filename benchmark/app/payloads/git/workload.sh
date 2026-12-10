#!/bin/sh
set -eu
records=${1:-16}
rounds=${2:-1}
case "$records:$rounds" in *[!0-9:]*|0:*|*:0|:*|*:) exit 2;; esac
binary="$(pwd)/git"
work=$(mktemp -d /tmp/app-git.XXXXXX)
trap 'rm -rf "$work"' EXIT HUP INT TERM
export HOME="$work" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=Benchmark GIT_COMMITTER_NAME=Benchmark
export GIT_AUTHOR_EMAIL=bench@example.invalid GIT_COMMITTER_EMAIL=bench@example.invalid
export GIT_AUTHOR_DATE=2001-01-01T00:00:00Z GIT_COMMITTER_DATE=2001-01-01T00:00:00Z
export GIT_EXEC_PATH="$(pwd)"
"$binary" -c init.templateDir= init --initial-branch=main "$work/repo" > /dev/null
git_run() { "$binary" -C "$work/repo" "$@"; }
record=0
while [ "$record" -lt "$records" ]; do
    printf 'record %s deterministic application benchmark\n' "$record" > "$work/content"
    blob=$(git_run hash-object -w --stdin < "$work/content")
    git_run update-index --add --cacheinfo "100644,$blob,record-$record"
    record=$((record + 1))
done
tree=$(git_run write-tree)
commit=$(printf 'benchmark snapshot\n' | git_run commit-tree "$tree")
git_run update-ref HEAD "$commit"
git_run rev-list --objects --all | sort > "$work/expected"
test "$(wc -l < "$work/expected")" -eq "$((records + 2))"
completed=0
while [ "$completed" -lt "$rounds" ]; do
    git_run pack-objects --stdout --all --threads=1 < /dev/null > "$work/objects.pack"
    git_run index-pack --stdin < "$work/objects.pack" > "$work/index-result"
    git_run prune-packed
    git_run fsck --full --strict > "$work/fsck" 2>&1
    git_run rev-list --objects --all | sort > "$work/received"
    cmp "$work/expected" "$work/received"
    git_run cat-file -p HEAD:record-0 > "$work/content"
    printf 'record 0 deterministic application benchmark\n' > "$work/expected-content"
    cmp "$work/expected-content" "$work/content"
    completed=$((completed + 1))
done
echo "APP_OK git records=$records rounds=$completed objects=$((records + 2))"
