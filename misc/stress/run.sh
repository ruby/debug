#!/bin/sh
# Run stress.rb for a range of seeds in parallel, each under a memory limit and a time limit.
# usage: run.sh <prepared lib dir> <first seed> <last seed> <steps> <parallel> <work dir> [RDBG_FUZZ seconds]
# Logs go to <work dir>/logs/<seed>.txt; <work dir>/summary.txt has a line per seed and ends with a DONE line.
here=$(cd "$(dirname "$0")" && pwd)
lib=${1:?lib dir}; work=${6:?work dir}
mkdir -p "$work/logs"
fz=""
[ -n "$7" ] && fz="-E RDBG_FUZZ=$7"
seq "$2" "$3" | xargs -P "$5" -I{} systemd-run --user --scope -q -p MemoryMax=2G -p MemorySwapMax=0 $fz \
  timeout -s KILL 1200 ruby "$here/stress.rb" "$lib" {} "$4" "$work/logs/{}.txt" > "$work/summary.txt" 2>&1
echo "DONE $(grep -c 'result=ok$' "$work/summary.txt") ok of $(($3 - $2 + 1))" >> "$work/summary.txt"
