# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class ErbBreakpointTest < ConsoleTestCase
    ERB_PATH = File.expand_path("../../tmp-erb-view/index.html.erb", __dir__)

    def write_temp_file(program)
      FileUtils.mkdir_p(File.dirname(ERB_PATH))
      File.write(ERB_PATH, "placeholder")
      super
    end

    def remove_temp_file
      super
      FileUtils.rm_f(ERB_PATH)
      Dir.rmdir(File.dirname(ERB_PATH)) rescue nil
    end

    def program
      <<~RUBY
         1| eval(<<~'SRC', binding, #{ERB_PATH.inspect})
         2| def render
         3|   a = 1
         4|   b = a + 1
         5|   b
         6| end
         7| SRC
         8| render
      RUBY
    end

    def test_breakpoint_on_eval_source_keeps_its_path
      debug_code program do
        type "b #{ERB_PATH}:3"
        type 'c'
        assert_line_text(/BP - Line  #{Regexp.escape(ERB_PATH)}:3/)
        type 'c'
      end
    end
  end
end
