# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class MultilineInputTest < ConsoleTestCase
    def setup
      require 'irb/ruby-lex'
      omit 'irb has no IRB::RubyLex#check_code_state' unless defined?(IRB::RubyLex) && IRB::RubyLex.method_defined?(:check_code_state)
    rescue LoadError
      omit 'no irb'
    end

    def program
      <<~RUBY
     1| a = 10
     2| b = 20
     3| __END__
      RUBY
    end

    def test_ruby_input_continues_until_it_is_complete
      debug_code(program) do
        type "[1,\n2].map do |x|\nx * 10\nend"
        assert_line_text(/\[10, 20\]/)
        type 'c'
      end
    end

    def test_p_continues_until_its_expression_is_complete
      debug_code(program) do
        type "p [3,\n4]"
        assert_line_text(/\[3, 4\]/)
        type 'c'
      end
    end

    def test_a_local_variable_decides_how_the_input_is_parsed
      debug_code(program) do
        type 'n'
        # `a /2` begins a regexp unless `a` is a local variable.
        type 'a /2 * 111'
        assert_line_text(/555/)
        type 'c'
      end
    end

    def test_a_syntax_error_ends_the_input
      debug_code(program) do
        type 'foo)'
        assert_line_text(/syntax error/)
        type 'p :next'
        assert_line_text(/:next/)
        type 'c'
      end
    end

    def test_a_command_is_one_line
      debug_code(program) do
        type 'b 2 if: [1,'
        type 'p :next'
        assert_line_text(/:next/)
        type 'c'
      end
    end
  end
end
