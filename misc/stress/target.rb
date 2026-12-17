# Debuggee for stress.rb: looping workers (one holds a Mutex that Locky#inspect needs), short-lived threads, a main loop.
$q = Queue.new
$m = Mutex.new
class Locky
  def inspect = $m.synchronize { "locky" }
end
def hit(j)
  y = j # HIT
  y
end
def short_lived(j)
  z = j # SHORT
  z
end
def worker(i)
  Thread.new(i) do |j|
    Thread.current[:fz] = true
    loop do
      x = j # LOOP
      $m.synchronize { sleep 0.002 } if j == 1
      sleep 0.001
      $q << j if x == 0 && rand < 0.01
    end
  end
end
$workers = 3.times.map { |i| worker(i) }
spawner = Thread.new do
  Thread.current[:fz] = true
  loop do
    Thread.new { Thread.current[:fz] = true; short_lived(rand(100)) }.join
    sleep 0.02
  end
end
locky = Locky.new
n = 0
loop do
  n += 1 # MAIN
  sleep 0.01
  $q.clear if n % 100 == 0
  $workers.map!.with_index { |t, i| t.alive? ? t : worker(i) } if n % 20 == 0
end
