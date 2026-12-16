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

      def test_break_option_needs_a_file_for_a_line
        run_rdbg(program, options: "--nonstop --break '3' --catch RuntimeError") do
          assert_line_text(/break 3: give the file too, as FILE:3/)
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
end
