# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class BreakWithLogTest < ConsoleTestCase
    def program
      <<~RUBY
         1| def foo(n)
         2|   n * 2
         3| end
         4|
         5| 3.times do |i|
         6|   foo(i)
         7| end
         8| a = 1
      RUBY
    end

    def test_line_breakpoint_logs_without_stopping
      debug_code(program) do
        type 'break 2 log: n =  {n}, {n.inspect.size}  x if: n > 0'
        assert_line_text(/BP - Line .* if: n > 0 log: n =  \{n\}, \{n\.inspect\.size\}  x/)
        type 'break 8'
        type 'c'
        assert_line_text([/DEBUGGER \(log@\S+:2\): n =  1, 1  x\r?\n/, /DEBUGGER \(log@\S+:2\): n =  2, 1  x\r?\n/])
        assert_no_line_text(/n =  0/)
        assert_line_num 8
        type 'c'
      end
    end

    def test_method_breakpoint_logs_without_stopping
      debug_code(program) do
        type 'break Object#foo log: foo({n})'
        assert_line_text(/BP - Method \(pending\)  Object#foo log: foo\(\{n\}\)/)
        type 'break 8'
        type 'c'
        # A method breakpoint's place is where the method is defined.
        assert_line_text([/DEBUGGER \(log@\S+:1\): foo\(0\)\r?\n/, /foo\(1\)\r?\n/, /foo\(2\)\r?\n/])
        assert_line_num 8
        type 'c'
      end
    end

    def test_log_with_an_error_and_braces
      debug_code(program) do
        type 'break 2 log: {no_such_name} {{n => 1}[n]}'
        type 'break 8'
        type 'c'
        assert_line_text(/#<NameError: .*no_such_name.*> 1\r?\n/)
        assert_line_num 8
        type 'c'
      end
    end

    def test_log_with_values_in_incompatible_encodings
      debug_code(program) do
        type 'break 2 log: a{"é"}b{[200].pack("C")}c if: n == 0'
        type 'break 8'
        type 'c'
        assert_line_text(/DEBUGGER \(log@\S+:2\): aéb\u{FFFD}c\r?\n/)
        assert_line_num 8
        type 'c'
      end
    end

    def test_log_and_condition_with_an_error_whose_message_raises
      program = <<~RUBY
         1| class BrokenMessage < StandardError
         2|   def message; raise 'broken message'; end
         3|   def to_s; raise 'broken to_s'; end
         4| end
         5|
         6| x = 1
         7| x += 1
         8| x += 1
         9| x
      RUBY
      debug_code(program) do
        type 'break 7 log: x={raise BrokenMessage} {x}'
        type 'break 8 if: raise(BrokenMessage)'
        type 'break 9'
        type 'c'
        assert_line_text(/x=#<BrokenMessage: \(#message raised RuntimeError\)> 1\r?\n/)
        assert_debuggee_line_text(/err: \(#to_s raised RuntimeError\) \(BrokenMessage\)/)
        assert_line_num 9
        type 'c'
      end
    end

    def test_log_that_cannot_be_set
      debug_code(program) do
        type 'break 2 log:'
        assert_line_text(/log: needs a message/)
        type 'break 2 log: x do: p 1'
        assert_line_text(/log: can not be used with do: or pre:/)
        type 'break if: true log: x'
        assert_line_text(/log: needs a line or a method/)
        type 'catch RuntimeError log: x'
        assert_line_text(/log: can not be used with catch/)
        type 'break'
        assert_no_line_text(/BP -/)
        type 'c'
      end
    end

    # As in v1.11.2, which had no log:, a log: after do: or pre: is part of that command.
    def test_log_keyword_in_a_do_or_pre_command
      debug_code(program) do
        type 'break 2 do: p "foo log: bar"'
        type 'break 8 pre: p "pre log: x"'
        type 'c'
        assert_line_text(/"foo log: bar"/)
        assert_line_num 8
        assert_line_text(/"pre log: x"/)
        type 'c'
      end
    end

    # The debugger wraps such a method; the wrapper's place is not the method's.
    def test_method_log_on_a_c_method_and_an_attr_reader
      program = <<~RUBY
         1| class Foo
         2|   attr_reader :v
         3| end
         4| x = 0
         5| 'a'.upcase
         6| Foo.new.v
         7| a = 1
      RUBY
      debug_code(program) do
        type 'break 4'
        type 'c'
        type 'break String#upcase log: up'
        assert_line_text(/BP - Method  String#upcase log: up/)
        type 'break Foo#v log: v'
        type 'break 7'
        type 'c'
        assert_line_text([/DEBUGGER \(log\): up\r?\n/, /DEBUGGER \(log@\S+:2\): v\r?\n/])
        assert_line_num 7
        type 'c'
      end
    end
  end
end
