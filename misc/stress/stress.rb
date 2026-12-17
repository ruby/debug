# Stress the thread control: drive `rdbg -O target.rb` by `rdbg -A` with random commands.
# usage: ruby stress.rb <lib dir prepared by prep-lib.rb> <seed> <steps> <log>
# Results:
#   ok          every command got a prompt, every probe answered, and the end check passed
#   hang        no prompt within 20 s after a command
#   bad_probe   `p :alive_N` got a prompt but neither its answer nor a stop/end in between
#   end_fail    after deleting breakpoints and continuing, a SIGURG gave no working prompt
#   no_first_prompt / client_gone
# A server_problem flag is added when the debuggee's output has an internal error of the debugger.
require 'pty'
require 'tmpdir'
require 'fileutils'

libdir, seed, steps, log = ARGV
seed = seed.to_i
rng = Random.new(seed)
target = File.expand_path('target.rb', __dir__)
lines = File.readlines(target)
line_of = ->(tag){ lines.index{|l| l.include?("# #{tag}")} + 1 }
rdbg = [RbConfig.ruby, '-I', File.join(libdir, 'lib'), File.join(libdir, 'exe/rdbg')]
dir = Dir.mktmpdir('st')
sock = File.join(dir, 'sock')
srv_out = File.join(dir, 'server.out')
env = {'NO_COLOR' => '1', 'RDBG_DUMP' => File.join(dir, 'dump')}
env['RDBG_FUZZ'] = ENV['RDBG_FUZZ'] if ENV['RDBG_FUZZ']
srv = Process.spawn(env, *rdbg, '-O', '--sock-path', sock, target, out: srv_out, err: [:child, :out])
50.times{ break if File.exist?(sock); sleep 0.1 }

out = +''
lock = Mutex.new
transcript = []
marks = [] # [output offset, command] at each send
result = :ok
PROMPT = '(rdbg:remote)'
def clean(s) = s.gsub(/\e\[[0-9;?]*[a-zA-Z]/, '').gsub(/\r/, '')

PTY.spawn({'NO_COLOR' => '1'}, *rdbg, '-A', sock) do |r, w, pid|
  reader = Thread.new do
    loop { s = r.readpartial(4096); lock.synchronize{ out << s } }
  rescue EOFError, Errno::EIO
  end

  # Waits until the output grew past `from` and ends with a prompt, quiet for a while.
  wait_prompt = lambda do |from, limit|
    t0 = Time.now
    last_size = -1; quiet_since = Time.now
    loop do
      cur = lock.synchronize{ out.dup }
      if cur.size != last_size
        last_size = cur.size; quiet_since = Time.now
      elsif cur.size > from && clean(cur).rstrip.end_with?(PROMPT) && Time.now - quiet_since > 0.3
        return true
      end
      return false if Time.now - t0 > limit
      return false unless reader.alive?
      sleep 0.05
    end
  end
  since = ->(from){ clean(lock.synchronize{ out[from..] || '' }) }

  send = lambda do |cmd, limit = 20|
    from = lock.synchronize{ out.size }
    transcript << cmd
    marks << [from, cmd]
    w.puts cmd
    wait_prompt.(from, limit)
  end

  urg_after = lambda do |cmd, max_delay|
    from = lock.synchronize{ out.size }
    transcript << cmd << 'urg'
    marks << [from, "#{cmd} +urg"]
    w.puts cmd if cmd
    sleep rng.rand * max_delay
    Process.kill(:URG, srv) rescue nil
    sleep 0.3 unless cmd
    cmd ? wait_prompt.(from, 20) : wait_prompt.(0, 20)
  end

  # A command that asks [y/N] first: its question has no prompt.
  ask = lambda do |cmd|
    transcript << cmd
    marks << [lock.synchronize{ out.size }, cmd]
    w.puts cmd
    sleep 1
    send.('y')
  end

  probe_n = 0
  probe = lambda do
    probe_n += 1
    from = lock.synchronize{ out.size }
    return :hang unless send.("p :alive_#{probe_n}")
    s = since.(from)
    s.include?("=> :alive_#{probe_n}") || s.match?(/Stop by|ended|not controllable|\[\d+, \d+\] in/) ? :ok : :bad_probe
  end

  fz_kill = 'p (t = Thread.list.select{|t| t[:fz] && t != Thread.current}.sample) ? t.kill.class : :none'
  cmds = [
    ['c', 10], ['info threads', 3], ['info', 3], ['bt', 2], ['ls', 1], ['up', 1], ['down', 1],
    *(0..6).map{|i| ["thread #{i}", 2]},
    ['p 1+1', 2], ['p $q.size', 1], ['p hit(5)', 2], ['p Thread.new{ hit(7) }.join(1)', 2],
    ['p Thread.new{ Thread.new{ hit(8) }.join(1); hit(9) }.join(2)', 1],
    ['p Thread.new{ 1 }.value', 1], ['p $q.pop(timeout: 0.2)', 1], ['p $m.synchronize{ :locked }', 1],
    ['n', 2], ['s', 2], ['fin', 1], ['urg', 2], ['c+urg', 4], ['p+urg', 3], ['info+urg', 2],
    ['p sleep(0.3)', 2], ['p Thread.list.map(&:status)', 1],
    ['p Thread.current == Thread.main ? :main : Thread.current.kill', 1],
    [fz_kill, 2], ['display $q.size', 0.2], ['undisplay', 0.3], ['probe', 4],
  ]
  total = cmds.sum{|_, wt| wt}

  if !wait_prompt.(0, 20)
    result = :no_first_prompt
  else
    send.("b #{target}:#{line_of.('LOOP')} if: rand < 0.003")
    send.("b #{target}:#{line_of.('MAIN')} if: rand < 0.02")
    send.("b #{target}:#{line_of.('SHORT')} if: rand < 0.05")
    send.("b #{target}:#{line_of.('HIT')}")
    steps.to_i.times do
      x = rng.rand * total
      cmd = cmds.find{|_, wt| (x -= wt) < 0 }&.first || 'c'
      res = case cmd
          when 'urg' then urg_after.(nil, 0)
          when 'c+urg' then urg_after.('c', 0.3)
          when 'p+urg' then urg_after.('p sleep(0.3)', 0.4)
          when 'info+urg' then urg_after.('info', 0.2)
          when 'probe' then probe.()
          when 'undisplay' then ask.('undisplay')
          else send.(cmd)
          end
      res = :hang if res == false
      res = :client_gone if res == :hang && !reader.alive?
      if res != true && res != :ok
        result = res
        break
      end
    end
    if result == :ok
      # End check: with no breakpoints the threads run on; a pause by SIGURG must still give a working prompt.
      transcript << '--- end check'
      ok = ask.('undisplay') && ask.('del')
      # `c` may give no prompt now: send it, then pause by SIGURG.
      ok &&= urg_after.('c', 1.0)
      ok = probe.() == :ok if ok
      result = :end_fail unless ok
    end
  end
  if result == :hang || result == :end_fail
    # Ask the debuggee for its state (lib copies with dumphook.py only).
    File.write(File.join(dir, 'dump.req'), '')
    10.times{ break if File.exist?(File.join(dir, 'dump')); sleep 0.3 }
    sleep 0.3
  end
  final = lock.synchronize{ out.dup }
  timeline = marks.each_with_index.map{|(off, cmd), i|
    nxt = marks[i + 1]&.first || final.size
    ">>>>> #{cmd}\n#{clean(final[off...nxt] || '')}"
  }.last(60).join("\n")
  dump = File.read(File.join(dir, 'dump')) rescue nil
  File.write(log, "seed=#{seed} result=#{result}\n#{"--- state at the end\n#{dump}\n" if dump}--- commands\n#{transcript.join("\n")}\n--- timeline (output after each send, last 60)\n#{timeline}\n")
  Process.kill(:KILL, pid) rescue nil
  reader.kill
end
Process.kill(:KILL, srv) rescue nil
Process.wait(srv) rescue nil
server_text = File.read(srv_out) rescue ''
bad = server_text[/DEBUGGER Exception|\[BUG\]|^.*lib\/debug\/.*\.rb:\d+:in.*$/]
File.write(log, "server_problem=#{bad.inspect}\n--- server output (all)\n#{server_text}\n", mode: 'a') if bad
puts "seed=#{seed} result=#{result}#{" server_problem" if bad}"
FileUtils.rm_rf(dir)
exit(result == :ok && !bad ? 0 : 1)
