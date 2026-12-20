# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  class IrbTest < ConsoleTestCase
    def setup
      @original_pager = ENV["PAGER"]
      @original_home = ENV["HOME"]
      @original_xdg_config_home = ENV["XDG_CONFIG_HOME"]
      @original_irbrc = ENV["IRBRC"]

      ENV["PAGER"] = "cat"
      ENV["HOME"] = ENV["XDG_CONFIG_HOME"] = Dir.mktmpdir
      ENV["IRBRC"] = nil
    end

    def teardown
      ENV["PAGER"] = @original_pager
      ENV["HOME"] = @original_home
      ENV["XDG_CONFIG_HOME"] = @original_xdg_config_home
      ENV["IRBRC"] = @original_irbrc
    end

    def program
      <<~RUBY
      1| a = 1
      2| b = 2
      RUBY
    end

    def test_irb_command_is_disabled_in_remote_mode
      debug_code(program, remote: :remote_only) do
        type 'irb'
        assert_line_text 'IRB is not supported on the remote console.'
        type 'q!'
      end

      debug_code(program, remote: :remote_only) do
        type 'config set irb_console true'
        assert_line_text 'IRB is not supported on the remote console.'
        type 'q!'
      end
    end

    def test_irb_command_switches_console_to_irb
      debug_code(program, remote: false) do
        type 'irb'
        type '123'
        assert_raw_line_text 'irb:rdbg(main):002> 123'
        type 'irb_info'
        assert_line_text('IRB version:')
        type 'next'
        type 'info'
        assert_line_text([/a = 1/, /b = nil/])

        # disable irb console
        type 'config set irb_console false'
        type '456'
        assert_raw_line_text '(rdbg) 456'
        type 'q!'
      end
    end

    def test_irb_console_config_activates_irb
      ENV["RUBY_DEBUG_IRB_CONSOLE"] = "true"

      debug_code(program, remote: false) do
        type '123'
        assert_raw_line_text 'irb:rdbg(main):002> 123'
        type 'irb_info'
        assert_line_text('IRB version:')
        type 'next'
        type 'info'
        assert_line_text([/a = 1/, /b = nil/])

        # disable irb console
        type 'config set irb_console false'
        type '456'
        assert_raw_line_text '(rdbg) 456'
        type 'q!'
      end
    ensure
      ENV["RUBY_DEBUG_IRB_CONSOLE"] = nil
    end

    # IRB::Context keeps the irb console's patch. An IRB of the program (IRB.start) evaluates
    # on its own thread, as without the debugger: the threads are not paused at each line after it.
    def test_an_irb_of_the_program_leaves_the_threads_running
      code = <<~RUBY
        1| require File.join(File.dirname($LOADED_FEATURES.grep(%r{/debug/session\\.rb\\z}).first), 'irb_integration')
        2| context = Class.new { def evaluate(*); :evaluated; end }.prepend(DEBUGGER__::IrbPatch).new
        3| p context.evaluate(nil, 1)
        4| p DEBUGGER__::SESSION.instance_variable_get(:@thread_stopper).enabled?
        5| binding.b
      RUBY
      debug_code(code, remote: false) do
        type 'c'
        assert_line_text(/:evaluated\s+false\b/)
        type 'c'
      end
    end

    private

    # assert_line_text ignores the prompt line, so we can't use it to assert the prompt transition
    # assert_raw_line_text is a workaround for that
    def assert_raw_line_text(expectation)
      @scenario.push(Proc.new do |test_info|
        assert_include(test_info.last_backlog.join, expectation)
      end)
    end
  end
end
