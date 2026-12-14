#!/bin/bash
# Every 5 seconds, record the load, the swap and the busiest processes, to see what makes a runner slow.
while true; do
  echo "@ $(date -u +%H:%M:%S) load=$(sysctl -n vm.loadavg) swap=$(sysctl -n vm.swapusage | sed 's/  */ /g') $(vm_stat | awk '/Pages free|Pageouts|Swapouts/ {printf "%s%s ", $1 $2, $NF}')"
  ps -Ao %cpu,%mem,rss,comm -r | sed -n 2,5p | sed 's/^/    /'
  sleep 5
done
