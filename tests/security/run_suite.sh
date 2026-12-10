#!/bin/sh
mode="$1"
ulimit -c 0
case "$mode" in
juliet_good_crypdom)
  for cwe in CWE415 CWE416 CWE562; do
    pass=0; fail=0
    for f in /bench/juliet/crypdom/$cwe/good/*; do
      "$f" >/dev/null 2>&1; rc=$?
      if [ $rc -eq 0 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "GOOD_FAIL $cwe $(basename "$f") rc=$rc"; fi
    done
    echo "JULIET_GOOD_SUMMARY $cwe pass=$pass fail=$fail"
  done
  ;;
juliet_bad_raw)
  for cwe in CWE415 CWE416 CWE562; do
    succ=0; blk=0
    for f in /bench/juliet/raw/$cwe/bad/*; do
      out=$("$f" 2>/dev/null); rc=$?
      if [ $rc -eq 0 ] && echo "$out" | grep -q JULIET_EXPLOIT_SUCCEEDED; then
        succ=$((succ+1))
      else
        blk=$((blk+1)); echo "RAW_BAD_MISS $cwe $(basename "$f") rc=$rc"
      fi
    done
    echo "JULIET_BAD_RAW_SUMMARY $cwe succeeded=$succ blocked=$blk"
  done
  ;;
juliet_bad_crypdom_and_sec)
  for cwe in CWE415 CWE416 CWE562; do
    succ=0; blk=0; sig=0
    for f in /bench/juliet/crypdom/$cwe/bad/*; do
      out=$("$f" 2>/dev/null); rc=$?
      if [ $rc -eq 0 ] && echo "$out" | grep -q JULIET_EXPLOIT_SUCCEEDED; then
        succ=$((succ+1)); echo "CD_BAD_BYPASS $cwe $(basename "$f") rc=$rc"
      else
        blk=$((blk+1)); if [ $rc -ge 128 ]; then sig=$((sig+1)); fi
      fi
    done
    echo "JULIET_BAD_CRYPDOM_SUMMARY $cwe blocked=$blk fault_sig=$sig bypassed=$succ"
  done
  echo "=== SEC_VERIFY_RAW ==="
  /bench/security/sec_verify_raw
  echo "=== SEC_VERIFY_CRYPDOM ==="
  /bench/security/sec_verify_crypdom
  ;;
ripe_fscanf_raw)
  mkdir -p /tmp/ripe_raw/build
  cp /bench/ripe/raw/ripe-run.sh /tmp/ripe_raw/
  cp /bench/ripe/raw/build/ripe_attack_generator /tmp/ripe_raw/build/
  cd /tmp/ripe_raw && RIPE_FUNCS=fscanf sh ./ripe-run.sh both 1
  ;;
ripe_fscanf_crypdom)
  mkdir -p /tmp/ripe_cd/build
  cp /bench/ripe/crypdom/ripe-run.sh /tmp/ripe_cd/
  cp /bench/ripe/crypdom/build/ripe_attack_generator /tmp/ripe_cd/build/
  cd /tmp/ripe_cd && RIPE_FUNCS=fscanf sh ./ripe-run.sh both 1
  ;;
esac
echo "=== DONE_${mode} ==="
