# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class NoArgumentTest < ConsoleTestCase
    def test_shows_help_on_a_terminal
      PTY.open do |master, slave|
        master.write "\x04" # EOF if rdbg tries to read a script
        output = IO.popen({'RUBY' => 'cat'}, RDBG_EXECUTABLE, in: slave, &:read)
        assert_match(/Debug console mode:/, output)
      end
    end

    def test_forwards_piped_input_to_ruby
      IO.popen({'RUBY' => 'cat'}, RDBG_EXECUTABLE, 'r+') do |io|
        io.puts 'puts :piped'
        io.close_write
        assert_equal "puts :piped\n", io.read
      end
    end
  end

  class RUBYOPTHandlingTest < ConsoleTestCase
    def program
      <<~RUBY
      1| a = 1
      RUBY
    end

    def test_debugger_removes_rubyopt_added_by_rdbg
      run_rdbg(program) do
        type "ENV['RUBYOPT']"
        assert_no_line_text(/debug\/start/)
        type "c"
      end
    end

    def test_debugger_respects_other_rubyopt
      run_rdbg(program, rubyopt: "-rreline") do
        type "ENV['RUBYOPT']"
        assert_no_line_text(/debug\/start/)
        assert_line_text(/-rreline/)
        type "c"
      end
    end
  end

  class DebugCommandOptionTest < ConsoleTestCase
    def program
      <<~RUBY
      1| raise "foo"
      RUBY
    end

    def test_debug_command_is_executed
      run_rdbg(program, options: "-e 'catch RuntimeError'") do
        type "c"
        assert_line_text(/Stop by #0  BP - Catch  "RuntimeError"/)
        type 'kill!'
      end
    end
  end

  class NonstopOptionTest < ConsoleTestCase
    def program
      <<~RUBY
      1| a = "foo"
      2| binding.b
      RUBY
    end

    def test_debugger_doesnt_stop
      run_rdbg(program, options: "--nonstop") do
        type "a + 'bar'"
        assert_line_text(/foobar/)
        type "c"
      end
    end
  end

  class StopAtLoadOptionTest < ConsoleTestCase
    def program
      <<~RUBY
      1| a = "foo"
      2| binding.b
      RUBY
    end

    def test_debugger_stops_immediately
      run_rdbg(program, options: "--stop-at-load") do
        # stops at the earliest possible location
        assert_line_text(/\[C\] Kernel[#\.]require/)
        type "c"
        type "a + 'bar'"
        assert_line_text(/foobar/)
        type "c"
      end
    end
  end

  class RCFileTest < ConsoleTestCase
    def rc_filename
      File.join(pty_home_dir, ".rdbgrc")
    end

    def rc_script
      "config set skip_path /foo/bar/"
    end

    def program
      <<~RUBY
      1| a = 1
      RUBY
    end

    def with_rc_script
      begin
        File.open(rc_filename, "w") { |f| f.write(rc_script) }
      rescue Errno::EPERM, Errno::EACCES
        omit "Skip test with rc files. Cannot create rcfiles in HOME directory."
      end

      yield
    ensure
      if File.exist?(rc_filename)
        File.delete(rc_filename)
      end
    end

    def test_debugger_loads_the_rc_file_by_default
      with_rc_script do
        run_rdbg(program) do
          type "config skip_path"
          assert_line_text(/foo\\\/bar/)
          type "c"
        end
      end
    end

    def test_debugger_doesnt_load_the_rc_file_with_no_rc
      with_rc_script do
        run_rdbg(program, options: "--no-rc") do
          type "config skip_path"
          assert_no_line_text(/foo\\\/bar/)
          type "c"
        end
      end
    end
  end

  class InitScriptTest < ConsoleTestCase
    TEMPFILE_BASENAME = __FILE__.hash.abs.to_s(16)

    def with_init_script(filename)
      t = Tempfile.create(filename).tap do |f|
        f.write(init_script)
        f.close
      end
      yield t
    ensure
      File.unlink t if t
    end

    class CommandScriptTest < InitScriptTest
      def init_script
        <<~CMD
        catch RuntimeError
        CMD
      end

      def program
        <<~RUBY
        1| raise "foo"
        RUBY
      end

      def test_debugger_executes_the_file_as_commands
        with_init_script([TEMPFILE_BASENAME]) do |init_script|
          run_rdbg(program, options: "-x #{init_script.path}") do
            type "c"
            assert_line_text(/Stop by #0  BP - Catch  "RuntimeError"/)
            type 'kill!'
          end
        end
      end
    end

    class BreakOptionTest < ConsoleTestCase
      def program
        <<~RUBY
        1| def add(sum, i); sum + i; end
        2| sum = 0
        3| 3.times { |i| sum = add(sum, i) }
        4| raise "sum=\#{sum}"
        RUBY
      end

      def test_break_option_sets_breakpoints_without_stopping_at_start
        run_rdbg(program, options: "--nonstop --break 'Object#add log: i={i}' --catch RuntimeError") do
          assert_line_text([/DEBUGGER \(log@\S+:1\): i=0\r?\n/, /i=1\r?\n/, /i=2\r?\n/])
          assert_line_text(/Stop by #1  BP - Catch  "RuntimeError"/)
          type 'kill!'
        end
      end

      def test_break_option_in_ruby_debug_opt_and_on_the_command_line
        ENV['RUBY_DEBUG_OPT'] = %q(--break 'Object#add if: i == 1 do: p i ;; p sum')
        run_rdbg(program, options: "--nonstop --catch RuntimeError") do
          assert_line_text(/\(rdbg:break\) p i\s+=> 1\s+\(rdbg:break\) p sum\s+=> 0/)
          assert_line_text(/Stop by #1  BP - Catch  "RuntimeError"/)
          type 'kill!'
        end
      ensure
        ENV.delete('RUBY_DEBUG_OPT')
      end

      def test_break_option_runs_to_the_breakpoint
        run_rdbg(program, options: "--break 'Object#add'") do
          assert_line_text(/Stop by #0  BP - Method  Object#add/)
          assert_line_num 1
          type 'kill!'
        end
      end

      # --break skips the stop at the beginning, so -e runs at the start, not at the first hit.
      def test_break_option_runs_e_commands_at_the_beginning
        run_rdbg(program, options: "--break 'Object#add do: p i' --catch RuntimeError -e 'p :e'") do
          assert_line_text(/\(rdbg:commands\) p :e\s+=> :e\s+.*\(rdbg:break\) p i\s+=> 0\s+.*\(rdbg:break\) p i\s+=> 1\s+.*\(rdbg:break\) p i\s+=> 2/m)
          assert_line_text(/Stop by #1  BP - Catch  "RuntimeError"/)
          type 'kill!'
        end
      end
    end

    class RubyScriptTest < InitScriptTest
      def init_script
        <<~CMD
        def foo
          "foo"
        end
        CMD
      end

      def program
        <<~RUBY
        1| 123
        RUBY
      end

      def test_debugger_executes_the_file_as_ruby
        with_init_script([TEMPFILE_BASENAME, ".rb"]) do |init_script|
          run_rdbg(program, options: "-x #{init_script.path}") do
            type "foo + 'bar'"
            assert_line_text(/foobar/)
            type 'kill!'
          end
        end
      end
    end
  end

  class BatchOptionTest < ConsoleTestCase
    # stdin stays open: batch mode must end without reading it.
    def run_batch program, options, env: {}
      Tempfile.create(['batch', '.rb']) do |f|
        f.write program
        f.close
        # Other console tests leave RUBY_DEBUG_TEST_UI set, which adds INTERNAL_INFO lines.
        IO.popen({'RUBY_DEBUG_TEST_UI' => nil}.merge(env), "#{RDBG_EXECUTABLE} #{options} -- #{f.path}", 'r+', err: [:child, :out]) do |io|
          Timeout.timeout(TIMEOUT_SEC) { io.read }
        rescue Timeout::Error
          Process.kill(:KILL, io.pid)
          flunk 'rdbg --batch did not end'
        end
      end
    end

    def test_batch_takes_e_commands_at_a_stop_then_quits
      out = run_batch(<<~RUBY, "--batch --catch RuntimeError -e 'p x ;; bt 1'")
        x = 1
        begin; raise 'boom'; rescue; end
        puts :after_rescue
      RUBY
      assert_match(/\(rdbg:batch\) p x\s+=> 1\s+\(rdbg:batch\) bt 1\s+=>#0/, out)
      assert_match(/\(rdbg:batch\) quit\s+Really quit\? \[Y\/n\] \(batch: default\)/, out)
      assert_not_match(/^after_rescue$/, out)
    end

    def test_batch_runs_debugger_do_and_ends_at_a_plain_debugger
      out = run_batch(<<~RUBY, "--batch -n")
        x = 1
        debugger do: 'p x'
        puts :after_do
        debugger
        puts :after_plain
      RUBY
      assert_match(/=> 1\s+after_do/, out)
      assert_match(/\(rdbg:batch\) quit/, out)
      assert_not_match(/^after_plain$/, out)
    end

    WIDTH_PROGRAM = <<~RUBY
      s = 'x' * 500 + 'END'
      l = 'y' * 2000 + 'END'
      debugger
    RUBY

    def test_batch_fits_the_output_in_1000_columns_by_default
      out = run_batch(WIDTH_PROGRAM, "--batch -n -e 'info locals'")
      assert_match(/^s = "x{500}END"$/, out)
      assert_match(/^l = "y{992}\.\.\.$/, out) # 1000 columns
    end

    def test_batch_with_width_0_does_not_cut_the_output
      out = run_batch(WIDTH_PROGRAM, "--batch -n -e 'info locals'", env: {'RUBY_DEBUG_WIDTH' => '0'})
      assert_match(/^l = "y{2000}END"$/, out)
    end

    def test_batch_with_width_fits_the_output_in_it
      out = run_batch(WIDTH_PROGRAM, "--batch -n -e 'info locals'", env: {'RUBY_DEBUG_WIDTH' => '30'})
      assert_match(/^s = "x{22}\.\.\.$/, out) # 30 columns
    end

    # Each stop runs its own do: commands, also one that waits for another thread's stop.
    def test_batch_runs_do_commands_at_each_thread_stop
      out = run_batch(<<~RUBY, "--batch -e 'b 2 do: p [:hit, i] ;; c'")
        def work(i)
          i
        end
        workers = 2.times.map { |i| Thread.new { 3.times { work(i) } } }
        workers.each(&:join)
        puts :all_done
      RUBY
      # A stop may come while another one evaluates its command, so the lines can interleave.
      assert_equal 6, out.scan(/^Stop by #0 /).size, out
      assert_equal 6, out.scan(/^\(rdbg:break\) p \[:hit, i\]$/).size, out
      assert_equal %w[0 0 0 1 1 1], out.scan(/^=> \[:hit, (\d)\]$/).flatten.sort, out
      assert_match(/^all_done$/, out)
    end

    # As `rdbg --batch ... | head -3`: the debugger's output goes into a closed pipe.
    def test_batch_ends_quietly_when_the_reader_closes_the_pipe
      Tempfile.create(['batch', '.rb']) do |f|
        f.write "def foo(x)\n  x + 1\nend\n2000.times { |i| foo(i) }\n"
        f.close
        Tempfile.create('batch_err') do |err|
          r, w = IO.pipe
          pid = spawn({'RUBY_DEBUG_TEST_UI' => nil}, "#{RDBG_EXECUTABLE} --batch --break '#{f.path}:2 do: p x' -- #{f.path}",
                      in: File::NULL, out: w, err: err.path)
          w.close
          r.gets
          r.close
          Timeout.timeout(TIMEOUT_SEC) { Process.wait pid }
          stderr = File.read(err.path)
          # Only the program's own EPIPE, which Ruby 2.7 reports as any uncaught exception.
          assert_not_match(/terminated with exception|^@@@ |DEBUGGER Exception/, stderr)
          assert_not_match(/EPIPE/, stderr) if RUBY_VERSION >= '3.1'
        rescue Timeout::Error
          Process.kill(:KILL, pid)
          flunk 'rdbg --batch did not end'
        end
      end
    end

    # As `rdbg -e '...' target.rb | head -2`: as in v1.11.2, the program runs on without the console's output.
    def test_program_runs_on_when_the_reader_closes_the_pipe
      Tempfile.create(['pipe', '.rb']) do |f|
        Tempfile.create('pipe_mark') do |mark|
          f.write "def f(x)\n  x + 1\nend\na = f(1)\nb = f(2)\nFile.write(#{mark.path.dump}, 'finished')\n"
          f.close
          Tempfile.create('pipe_err') do |err|
            r, w = IO.pipe
            pid = spawn({'RUBY_DEBUG_TEST_UI' => nil}, "#{RDBG_EXECUTABLE} -e 'b 2 ;; c ;; bt ;; c ;; c' #{f.path}",
                        in: File::NULL, out: w, err: err.path)
            w.close
            r.gets
            r.close
            Timeout.timeout(TIMEOUT_SEC) { Process.wait pid }
            assert_equal 'finished', File.read(mark.path)
            assert_not_match(/terminated with exception|^@@@ |DEBUGGER Exception|EPIPE/, File.read(err.path))
          rescue Timeout::Error
            Process.kill(:KILL, pid)
            flunk 'rdbg did not end'
          end
        end
      end
    end

    def test_batch_without_a_stop_runs_to_the_end
      out = run_batch(<<~RUBY, "--batch -n")
        puts :at_the_end
      RUBY
      assert_match(/^at_the_end$/, out)
      assert_not_match(/rdbg:batch/, out)
    end

    # As gdb --batch -ex 'catch throw' -ex run -ex 'print x': the first stop is before the program runs.
    def test_batch_takes_e_commands_from_the_beginning
      out = run_batch(<<~RUBY, "--batch -e 'catch RuntimeError ;; c ;; p x'")
        x = 1
        begin; raise 'boom'; rescue; end
        puts :after_rescue
      RUBY
      assert_match(/\(rdbg:batch\) catch RuntimeError\s.*\(rdbg:batch\) c\s.*Stop by #0  BP - Catch  "RuntimeError"\s+\(rdbg:batch\) p x\s+=> 1\s+\(rdbg:batch\) quit/m, out)
      assert_not_match(/^after_rescue$/, out)
    end

    def test_e_commands_come_after_those_of_the_environment
      out = run_batch("x = 1\n", "--batch -e 'p 3'", env: {'RUBY_DEBUG_COMMANDS' => 'p 1;; p 2'})
      assert_match(/\(rdbg:batch\) p 2\s+=> 2\s+\(rdbg:batch\) p 3\s+=> 3\s+\(rdbg:batch\) quit/, out)
    end

    def test_batch_alone_ends_at_the_beginning
      out = run_batch(<<~RUBY, "--batch")
        puts :at_the_end
      RUBY
      assert_match(/\(rdbg:batch\) quit/, out)
      assert_not_match(/^at_the_end$/, out)
    end

    def run_rdbg_to_end options, env: {}, success: false
      IO.popen({'RUBY_DEBUG_TEST_UI' => nil}.merge(env), "#{RDBG_EXECUTABLE} #{options}", err: [:child, :out]) do |io|
        out = Timeout.timeout(TIMEOUT_SEC) { io.read }
        io.close
        assert_equal success, $?.success?, out
        out
      rescue Timeout::Error
        Process.kill(:KILL, io.pid)
        flunk "rdbg #{options} did not end"
      end
    end

    def run_rdbg_to_fail options, env: {}
      run_rdbg_to_end options, env: env
    end

    # Options the mode does not use are an error, not silently ignored.
    def test_batch_does_not_run_the_program_without_its_breakpoints
      ["--break 2", "--break no_such_file.rb:1", "--break 'foo bar'", "--break foo.rb", "--catch 'Foo log: x'"].each do |bp|
        out = run_rdbg_to_end("--batch #{bp} --catch RuntimeError -- -e 'puts :ran'")
        assert_match(/\(rdbg:breakpoints\) quit! 1/, out)
        assert_not_match(/^ran$/, out)
      end
    end

    # Without --batch as well: --break skips the first stop, so the program would run with no breakpoint.
    def test_does_not_run_the_program_without_its_breakpoints
      out = run_rdbg_to_end("--break 2 -- -e 'puts :ran'")
      assert_match(/break 2: give the file too, as FILE:2\s+\(rdbg:breakpoints\) quit! 1/m, out)
      assert_not_match(/^ran$/, out)
    end

    # A file without a line is taken as a method breakpoint (foo.rb as foo#rb), which is refused later.
    def test_does_not_run_the_program_with_a_file_and_no_line
      out = run_rdbg_to_end("--break foo.rb -- -e 'puts :ran'")
      assert_match(/Not a constant name: "foo"\s+\(rdbg:breakpoints\) quit! 1/m, out)
      assert_not_match(/^ran$/, out)
    end

    BATCH_IGNORED = /^DEBUGGER: batch mode is ignored with a remote console$/

    # Batch mode stands in for the local console's input; a remote client reads the commands.
    def test_batch_with_open_warns_and_runs
      out = run_rdbg_to_end("-O --batch -e c -- -e 'p :ran'", success: true)
      assert_equal 1, out.scan(BATCH_IGNORED).size, out
      assert_match(/^:ran$/, out)
    end

    def test_break_with_attach_is_an_error
      out = run_rdbg_to_fail("-A --break foo.rb:1 --catch RuntimeError --batch")
      assert_match(/-A \(--attach\) does not use --break, --catch, --batch/, out)
    end

    # The -e commands still run: `c` lets the program run with no client attached.
    def test_open_ignores_batch_in_the_environment
      %w[1 0].each do |value|
        out = run_rdbg_to_end("-O -e c -- -e 'p :ran'", env: {'RUBY_DEBUG_BATCH' => value}, success: true)
        assert_not_match(/does not use/, out)
        assert_equal (value == '1' ? 1 : 0), out.scan(BATCH_IGNORED).size, out
        assert_match(/^:ran$/, out, "RUBY_DEBUG_BATCH=#{value}")
      end
    end

    def test_require_debug_open_ignores_batch_in_the_environment
      env = {'RUBY_DEBUG_TEST_UI' => nil, 'RUBY_DEBUG_BATCH' => '1', 'RUBY_DEBUG_COMMANDS' => 'c'}
      lib = File.expand_path('../../lib', __dir__)
      IO.popen(env, [RUBY, '-I', lib, '-r', 'debug/open', '-e', 'p :ran'], err: [:child, :out]) do |io|
        out = Timeout.timeout(TIMEOUT_SEC) { io.read }
        io.close
        assert_equal 1, out.scan(BATCH_IGNORED).size, out
        assert_match(/^:ran$/, out)
      rescue Timeout::Error
        Process.kill(:KILL, io.pid)
        flunk "ruby -r debug/open did not end"
      end
    end

    def test_attach_ignores_batch_in_the_environment
      out = run_rdbg_to_fail("-A no_such_debuggee_session", env: {'RUBY_DEBUG_BATCH' => '1'})
      assert_not_match(/does not use/, out)
    end

    # IRB would read stdin itself.
    def test_batch_ignores_irb_console
      out = run_batch(<<~RUBY, "--batch --catch RuntimeError -e 'p x'", env: {'RUBY_DEBUG_IRB_CONSOLE' => 'true'})
        x = 1
        begin; raise 'boom'; rescue; end
        puts :after_rescue
      RUBY
      assert_match(/\(rdbg:batch\) p x\s+=> 1\s+\(rdbg:batch\) quit/, out)
      assert_not_match(/^after_rescue$/, out)
    end

    def test_config_option_sets_configurations
      out = run_batch("x = 1\n", "--batch --config show_src_lines=3 --config no_hint=true -e 'config show_src_lines ;; config no_hint'")
      assert_match(/^show_src_lines = 3\b/, out)
      assert_match(/^no_hint = true\b/, out)
    end

    def test_config_option_wins_over_the_environment
      out = run_batch("x = 1\n", "--batch --config show_src_lines=3 -e 'config show_src_lines'", env: {'RUBY_DEBUG_SHOW_SRC_LINES' => '5'})
      assert_match(/^show_src_lines = 3\b/, out)
    end

    def test_config_option_with_an_unknown_name_is_an_error
      out = run_rdbg_to_fail("--batch --config no_such_config=1 -- -e 'p :ran'")
      assert_match(/invalid argument: --config no_such_config=1 \(unknown configuration: no_such_config\)/, out)
      assert_not_match(/^:ran$/, out)
    end

    def test_config_option_without_a_value_is_an_error
      out = run_rdbg_to_fail("--batch --config show_frames -- -e 'p :ran'")
      assert_match(/invalid argument: --config show_frames \(give NAME=VALUE\)/, out)
      assert_not_match(/^:ran$/, out)
    end

    def test_config_option_with_a_wrong_value_is_an_error
      out = run_rdbg_to_fail("--batch --config log_level=LOUD -- -e 'p :ran'")
      assert_match(/invalid argument: --config log_level=LOUD \(Unknown loglevel: LOUD\)/, out)
      assert_not_match(/^:ran$/, out)
    end
  end
end
