# Prints how much slower a fixed CPU-bound job gets when one runs on every core at once.
# About 1.0 on a healthy machine; larger when the cores are not really available.
work = -> { t = Process.clock_gettime(Process::CLOCK_MONOTONIC); i = 0; i += 1 while i < 30_000_000; Process.clock_gettime(Process::CLOCK_MONOTONIC) - t }
single = work.call
ncpu = `sysctl -n hw.ncpu 2>/dev/null || nproc`.to_i
t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
ncpu.times.map { fork { work.call } }.each { |pid| Process.wait pid }
parallel = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
puts "calib: single=%.2f sec, %d in parallel=%.2f sec, ratio=%.2f" % [single, ncpu, parallel, parallel / single]
