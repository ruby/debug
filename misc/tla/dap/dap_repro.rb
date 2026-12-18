# Raw DAP client to check what the DapServer model found: dap_repro.rb <wrongref|after_continue|thread_end>
require 'socket'
require 'json'
require 'tmpdir'

LIB = File.expand_path('~/ruby/debug/lib')
RDBG = File.expand_path('~/ruby/debug/exe/rdbg')
scenario = ARGV.fetch(0)

PROGRAMS = {
  'wrongref' => <<~RUBY,
    def m(x)
      y = x * 2
      y
    end
    outer = 10
    outer
  RUBY
  'after_continue' => <<~RUBY,
    a = 1
    p a
    loop do
      sleep 0.1
    end
  RUBY
  'thread_end' => <<~RUBY,
    worker = Thread.new do
      a = 1
    end
    worker.join
    b = 2
    b
  RUBY
}
BPS = {'wrongref' => [2, 6], 'after_continue' => [2], 'thread_end' => [2, 6]}

dir = Dir.mktmpdir
target = File.join(dir, 'target.rb')
File.write(target, PROGRAMS.fetch(scenario))
sock_path = File.join(dir, 'sock')
pid = spawn('ruby', '-I', LIB, RDBG, '-O', "--sock-path=#{sock_path}", target, out: File.join(dir, 'out.log'), err: File.join(dir, 'err.log'))
50.times { break if File.exist?(sock_path); sleep 0.1 }
S = UNIXSocket.new(sock_path)
$seq = 0
$msgs = Queue.new
Thread.new do
  while (line = S.gets)
    next unless line =~ /Content-Length: (\d+)/
    S.read(2)
    $msgs << JSON.parse(S.read($1.to_i))
  end
end

def req(cmd, args = {})
  $seq += 1
  str = JSON.dump(seq: $seq, type: 'request', command: cmd, arguments: args)
  S.write "Content-Length: #{str.bytesize}\r\n\r\n#{str}"
  puts "> #{$seq} #{cmd} #{args.inspect}"
  $seq
end

$seen = []
def wait_for(timeout = 5, &pred)
  deadline = Time.now + timeout
  loop do
    if (m = $seen.find(&pred))
      $seen.delete(m)
      return m
    end
    left = deadline - Time.now
    return nil if left <= 0
    m = $msgs.pop(timeout: left) or return nil
    summary = m['type'] == 'response' ? "response #{m['request_seq']} #{m['command']} success=#{m['success']} #{m['message']}" : "event #{m['event']} #{m['body']&.slice('reason', 'threadId').inspect}"
    puts "< #{summary}" unless m['event'] == 'output'
    $seen << m
  end
end
def resp(seq, timeout = 5) = wait_for(timeout) { |m| m['type'] == 'response' && m['request_seq'] == seq }
def stopped(timeout = 5) = wait_for(timeout) { |m| m['event'] == 'stopped' }

resp req('initialize', adapterID: 'rdbg', linesStartAt1: true, columnsStartAt1: true)
resp req('attach', {})
resp req('setBreakpoints', source: {path: target}, breakpoints: BPS[scenario].map { {line: _1} })
resp req('configurationDone')
stopped or abort 'no first stop'
resp req('continue', threadId: 1)
st = stopped or abort 'no stop at the breakpoint'
tid = st['body']['threadId']
frames = resp(req('stackTrace', threadId: tid))['body']['stackFrames']
f0 = frames[0]['id']
puts "stop at line #{frames[0]['line']}, frame #{f0}"

case scenario
when 'wrongref'
  # Sent together, as a client does when it evaluates a watch and shows the variables.
  ev = req('evaluate', expression: 'm(5)', frameId: f0, context: 'watch')
  sc = req('scopes', frameId: f0)
  r = resp(sc) or abort 'no scopes response'
  ref = r['body']['scopes'][0]['variablesReference']
  v = resp(req('variables', variablesReference: ref))
  puts "RESULT scopes of frame #{f0} (sent at line 6) gave: #{v['body']['variables'].map { "#{_1['name']}=#{_1['value']}" }.join(', ')}"
  puts "expected: outer=10"
  resp req('continue', threadId: tid)
  resp ev
when 'after_continue'
  # A watch evaluation sent just after continue, before its response.
  req('continue', threadId: tid)
  ev = req('evaluate', expression: '1 + 1', frameId: f0, context: 'watch')
  r = resp(ev, 5)
  puts "RESULT evaluate sent after continue: #{r ? "answered success=#{r['success']} #{r['message']}" : 'no response in 5 s'}"
when 'thread_end'
  k = req('evaluate', expression: '(Thread.new(Thread.current) { |w| sleep 0.5; w.kill }; sleep 0.1; :killer)', frameId: f0, context: 'repl')
  resp k
  sleep 1
  e = req('evaluate', expression: ':not_run', frameId: f0, context: 'repl')
  r = resp(e, 5)
  puts "RESULT evaluate read when its thread ended: #{r ? "answered success=#{r['success']} #{r['message']}" : 'no response in 5 s'}"
end
Process.kill(:KILL, pid)
Process.wait(pid)
