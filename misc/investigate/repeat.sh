#!/bin/bash
# usage: repeat.sh <count> -- run the console tests <count> times in the LOCAL mode only and count the timeouts
count=$1
mkdir -p logs
for i in $(seq "$count"); do
  ruby misc/investigate/calib.rb
  start=$(date +%s)
  RUBY_DEBUG_TEST_TIMING=1 RUBY_DEBUG_TEST_NO_REMOTE=1 bundle exec rake test_console > "logs/run-$i.log" 2>&1
  status=$?
  echo "run $i: status=$status $(( $(date +%s) - start )) sec, timeouts=$(grep -c '^TIMEOUT' "logs/run-$i.log"), $(grep ' tests, ' "logs/run-$i.log" | tail -1)"
  grep -A40 '=== timing of' "logs/run-$i.log" | grep -v '^rake\|^Tasks\|^(See\|^Command failed'
done
echo "=== every timeout ==="
grep -h -A14 '^TIMEOUT' logs/run-*.log | grep -E '^TIMEOUT|^ +[0-9.]+ sec: |^--' || echo "(none)"
echo "=== failures ==="
grep -h -A30 '^Failure: \|^Error: ' logs/run-*.log | head -200 || true
echo "total timeouts: $(cat logs/run-*.log | grep -c '^TIMEOUT')"
