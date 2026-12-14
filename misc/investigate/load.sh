#!/bin/bash
# usage: load.sh <kind>... -- start background load of each kind; the job's end stops them
for kind in "$@"; do
  case "$kind" in
  none) ;;
  cpu)  # CPU-bound processes, twice the number of cores
    for i in $(seq $(( $(sysctl -n hw.ncpu) * 2 ))); do ruby -e 'loop {}' & done ;;
  pty)  # open and close ptys all the time
    for i in 1 2 3; do ruby -rpty -e 'loop { PTY.spawn("true") { |r, w, pid| (r.read rescue nil); (Process.wait(pid) rescue nil) } }' & done ;;
  spawn)  # start and end processes all the time
    for i in 1 2 3; do ruby -e 'loop { system("true") }' & done ;;
  io)  # write and read files all the time
    for i in 1 2 3; do ruby -e 'f = "/tmp/load-#{$$}"; loop { File.write(f, "x" * 20_000_000); File.read(f) }' & done ;;
  *) echo "unknown load: $kind" && exit 1 ;;
  esac
done
sleep 2
echo "load: $* ($(jobs -p | wc -l | tr -d ' ') processes), ncpu=$(sysctl -n hw.ncpu)"
