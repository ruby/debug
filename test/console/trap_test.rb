# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class TrapTest < ConsoleTestCase
    def program
      <<~RUBY
     1| trap('SIGINT'){ puts "SIGINT" }
     2| Process.kill('SIGINT', Process.pid)
     3| p :ok
      RUBY
    end

    def test_sigint
      debug_code program, remote: false do
        type 'b 3'
        type 'c'
        assert_line_text(/is registered as SIGINT handler/)
        type 'sigint'
        assert_line_num 3
        assert_line_text(/SIGINT/)
        type 'c'
      end
    end

    def test_debugger_in_trap_handler
      debug_code %q{
        1| trap(:USR1){
        2|   debugger
        3|   _ = 1
        4| }
        5| Process.kill(:USR1, Process.pid)
        6| _ = 2
      }, remote: false do
        type 'c'
        assert_line_num 2
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 'c'
      end
    end

    # The debuggee thread stops in the SIGINT handler of the debugger; an evaluation there must not take a lock.
    def test_evaluation_at_a_sigint_stop
      debug_code %q{
        1| x = 42
        2| Process.kill(:INT, Process.pid)
        3| sleep 0.1
        4| puts "after #{x}"
        5| _ = 1
      }, remote: false do
        type 'b 5'
        type 'c'
        assert_line_text(/Stop by SIGINT/)
        # pp requires io/console on its first use unless given a width, which a trap handler cannot.
        type 'p x + 1'
        assert_line_text(/=> 43/)
        assert_no_line_text(/DEBUGGER Exception/)
        type 'c'
        assert_line_num 5
        assert_line_text(/after 42/)
        type 'c'
      end
    end

    def test_evaluation_in_a_trap_handler
      debug_code %q{
        1| trap(:USR1){
        2|   binding.b(do: 'puts 40 + 2')
        3|   _ = 1
        4| }
        5| Process.kill(:USR1, Process.pid)
        6| sleep 0.1
        7| binding.b(do: 'p :main_do')
        8| _ = 2
      }, remote: false do
        type 'b 8'
        type 'c'
        assert_line_num 8
        assert_line_text(/\b42\b/)
        assert_line_text(/=> :main_do/)
        assert_no_line_text(/DEBUGGER Exception/)
        type 'c'
      end
    end

    def test_trap_with
      debug_code %q{
        1| trap(:INT){} # Symbol
        2| _ = 1
      }, remote: false do
        type 'n'
        type 'n'
      end

      debug_code %q{
        1| trap('INT'){} # String
        2| _ = 1
      }, remote: false do
        type 'n'
        type 'n'
      end

      debug_code %q{
        1| trap(Signal.list['INT']){} if Signal.list['INT'] # Integer
        2| _ = 1
      }, remote: false do
        type 'n'
        type 'n'
      end
    end
  end
end

