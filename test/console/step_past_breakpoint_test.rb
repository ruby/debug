# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class StepPastBreakpointTest < ConsoleTestCase
    # Tempfile lives under /var, which is a symlink to /private/var. The
    # breakpoint key uses the real path and the trace point uses the other,
    # so this bug does not show up there. Write the script on a real path.
    def write_temp_file(program)
      @temp_dir = Dir.mktmpdir("debug-step", File.realpath(File.join(__dir__, "..", "..")))
      path = File.join(@temp_dir, "target.rb")
      File.write(path, program)
      @temp_file = File.open(path)
    end

    def remove_temp_file
      super
      FileUtils.remove_entry(@temp_dir) if @temp_dir
      @temp_dir = nil
    end

    def program
      <<~RUBY
         1| def calc(x)
         2|   a = x + 1
         3|   b = a + 1
         4|   c = b + 1
         5|   c
         6| end
         7|
         8| calc(1)
      RUBY
    end

    def test_next_stops_when_the_line_breakpoint_condition_is_false
      debug_code program do
        type 'b 4 if: false'
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 'n'
        assert_line_num 4
        type 'c'
      end
    end

    def test_next_stops_when_the_line_has_a_call_breakpoint
      debug_code program do
        type 'b 1'
        type 'c'
        assert_line_num 2
        type 'n'
        assert_line_num 3
        type 'c'
      end
    end
  end
end
