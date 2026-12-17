# Copy a checkout's lib and exe to <dir> and add test hooks to the copy:
#   RDBG_FUZZ=<seconds>  a random sleep up to that long at the hand-offs of the thread control
#   RDBG_DUMP=<path>     when <path>.req appears, write the threads' backtraces and the session's state to <path>
# and pass a width to PP.pp where a copy still calls pretty_inspect (it requires io/console, which raises in a trap handler).
# usage: ruby prep-lib.rb <checkout> <dir>
require 'fileutils'

src, dst = ARGV
abort "usage: ruby prep-lib.rb <checkout> <dir>" unless src && dst
abort "#{src}/lib/debug/debug.so is missing: build it first (rake compile)" unless File.exist?(File.join(src, 'lib/debug/debug.so'))
FileUtils.rm_rf(dst)
FileUtils.mkdir_p(dst)
FileUtils.cp_r([File.join(src, 'lib'), File.join(src, 'exe')], dst)

def edit(path, pairs)
  t = File.read(path)
  pairs.each do |a, b|
    n = t.scan(a).size
    raise "#{path}: #{a.lines.first.strip} matches #{n} times" unless n == 1
    t = t.sub(a) { b }
  end
  File.write(path, t)
end

d = File.join(dst, 'lib/debug')
edit("#{d}/thread_client.rb", [
  ["  class ThreadClient\n", <<~'RUBY'.gsub(/^(?=.)/, '  ') + "  class ThreadClient\n"],
    FUZZ = ENV['RDBG_FUZZ']&.to_f
    def self.fuzz
      sleep(rand * FUZZ) if FUZZ && rand < 0.5
    end

  RUBY
  ["    def event! ev, *args\n", "    def event! ev, *args\n      DEBUGGER__.fuzz\n"],
  ["          cmds = @q_cmd.pop\n", "          cmds = @q_cmd.pop\n          DEBUGGER__.fuzz\n"],
])
edit("#{d}/session.rb", [
  ["        next if tc.executing?\n\n        tc.on_pause", "        next if tc.executing?\n\n        DEBUGGER__.fuzz\n        tc.on_pause"],
  ["        return evt if receive_event(evt)", "        DEBUGGER__.fuzz\n        return evt if receive_event(evt)"],
  ["        thc = get_thread_client Thread.current\n        thc.mark_as_management\n", <<~'RUBY'.gsub(/^(?=.)/, '        ')],
            thc = get_thread_client Thread.current
            thc.mark_as_management
            if (dump_path = ENV['RDBG_DUMP'])
              sess = self
              dump_th = Thread.new do
                loop do
                  sleep 0.2
                  next unless File.exist?(dump_path + '.req')
                  File.delete(dump_path + '.req')
                  d = +''
                  Thread.list.each{|th| d << "#{th.inspect} #{th.name}\n  " << (th.backtrace || []).first(30).join("\n  ") << "\n"}
                  %i[@tc @waits @sent @subsession_stack @deferred_suspends @deferred_results @held_events].each{|iv|
                    d << "#{iv} = #{sess.instance_variable_get(iv).inspect[0, 4000]}\n"
                  }
                  File.write(dump_path, d)
                end
              end
              get_thread_client(dump_th).mark_as_management
            end
  RUBY
])
color = "#{d}/color.rb"
File.write(color, File.read(color).gsub('obj.pretty_inspect', "PP.pp(obj, ''.dup, width)"))
puts "prepared #{dst}"
