#!/bin/sh
# Run TLC on one config of a model: run-tlc.sh <model dir> <cfg name without .cfg> [workers]
# e.g. run-tlc.sh thread-control small
# The model dir holds one .tla file. Output goes to out/<model dir>-<cfg name>.log;
# the last line is "EXIT <code>" (0: no error, 11: deadlock, 12: invariant violated).
# Needs tools/tla2tools.jar (not in git): see README.md.
set -u
dir=$(cd "$(dirname "$0")" && pwd)
model=${1%/}
name=$2
workers=${3:-2}
jar="$dir/tools/tla2tools.jar"
if [ ! -f "$jar" ]; then
  echo "$jar not found; see README.md" >&2
  exit 2
fi
set -- "$dir/$model"/*.tla
if [ $# -ne 1 ] || [ ! -f "$1" ]; then
  echo "$dir/$model must hold exactly one .tla file" >&2
  exit 2
fi
spec=$(basename "$1")
out="$dir/out"
mkdir -p "$out"
log="$out/$model-$name.log"
meta="$out/states-$model-$name"
rm -rf "${meta:?}"
cd "$dir/$model" || exit 1
java -Xmx3g -XX:+UseParallelGC -jar "$jar" \
  -config "$name.cfg" -workers "$workers" -metadir "$meta" \
  -noGenerateSpecTE "$spec" > "$log" 2>&1
code=$?
echo "EXIT $code" >> "$log"
rm -rf "${meta:?}"
exit $code
