# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class ConsoleStartTest < ConsoleTestCase
    def program
      <<~RUBY
       1| a = 1
       2| b = 2
       3| require "debug"
       4| DEBUGGER__.start
       5| c = 3
       6| binding.break
       7| "foo"
      RUBY
    end

    def test_debugger_session_starts_correctly
      run_ruby(program) do
        assert_line_num(5)
        type 'c'
        assert_line_num(6)
        type 'c'
      end
    end
  end

  class RequireStartTest
    class OptionRequireTest < ConsoleTestCase
      def program
        <<~RUBY
         1| a = 1
         2| b = 2
         3| binding.break
         4| "foo"
        RUBY
      end

      def test_debugger_session_starts_correctly
        run_ruby(program, options: "-r debug/start") do
          assert_line_num(1)
          type 'c'
          assert_line_num(3)
          type 'c'
        end
      end
    end

    class CodeRequireTest < ConsoleTestCase
      def program
        <<~RUBY
         1| a = 1
         2| b = 2
         3| require "debug/start"
         4|
         5| c = 3
         6| binding.break
         7| "foo"
        RUBY
      end

      def test_debugger_session_starts_correctly
        run_ruby(program) do
          assert_line_num(5)
          type 'c'
          assert_line_num(6)
          type 'c'
        end
      end
    end
  end

  # An object with only write and puts as $stdout, as some loggers and test runners set.
  class StdoutAdapterTest < ConsoleTestCase
    def test_require_and_output_with_an_adapter_as_stdout
      # debug/color.rb loads irb/color, which loads Reline even with RUBY_DEBUG_NO_RELINE.
      omit 'forwardable of Ruby < 3.4 calls $stdout.flush while Reline loads' if RUBY_VERSION < '3.4'

      program = <<~RUBY
        adapter = Object.new
        def adapter.write(*args); STDOUT.write(*args); end
        def adapter.puts(*args); STDOUT.puts(*args); end
        $stdout = adapter
        require 'debug'
        debugger do: 'p :in_debugger'
        puts :after_debugger
      RUBY
      lib = File.expand_path('../../lib', __dir__)
      out = IO.popen({'RUBY_DEBUG_TEST_UI' => nil}, [RUBY, "-I#{lib}", '-e', program], err: [:child, :out]) do |io|
        Timeout.timeout(TIMEOUT_SEC) { io.read }
      end
      assert_true $?.success?, out
      assert_match(/=> :in_debugger\nafter_debugger\n/, out)
    end
  end
end
