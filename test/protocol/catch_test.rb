# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class CatchTest < ProtocolTestCase
    PROGRAM = <<~RUBY
     1| def foo
     2|   a = 1
     3|   raise "foo"
     4| end
     5|
     6| foo
    RUBY

    def test_set_exception_breakpoints_sets_exception_breakpoints
      run_protocol_scenario PROGRAM do
        req_set_exception_breakpoints([{ name: "RuntimeError" }])
        req_continue
        assert_line_num 3
        req_terminate_debuggee
      end
    end

    def test_set_exception_breakpoints_unsets_exception_breakpoints
      run_protocol_scenario PROGRAM, cdp: false do
        req_set_exception_breakpoints([{ name: "RuntimeError" }])
        req_set_exception_breakpoints([])
        req_terminate_debuggee
      end
    end

    def test_set_exception_breakpoints_accepts_condition
      run_protocol_scenario PROGRAM, cdp: false do
        req_set_exception_breakpoints([{ name: "RuntimeError", condition: "a == 2" }])
        req_terminate_debuggee
      end

      run_protocol_scenario PROGRAM, cdp: false do
        req_set_exception_breakpoints([{ name: "RuntimeError", condition: "a == 1" }])
        req_continue
        assert_line_num 3
        req_terminate_debuggee
      end
    end
  end

  class CatchExceptionOptionsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
     1| class MyError < StandardError; end
     2| class MySubError < MyError; end
     3|
     4| def foo
     5|   raise MySubError, "foo"
     6| end
     7|
     8| foo rescue nil
     9| :done
    RUBY

    def set_exception_options *options
      send_dap_request 'setExceptionBreakpoints', filters: [], exceptionOptions: options
    end

    # Stops at line 9 only if no exception breakpoint stopped at line 5.
    def assert_not_stopped_at_raise
      req_add_breakpoint 9
      req_continue
      assert_line_num 9
    end

    def test_exception_options_catches_a_specific_exception_class
      run_protocol_scenario PROGRAM, cdp: false do
        res = set_exception_options({ path: [{ names: ["MyError"] }], breakMode: "always" })
        assert_equal true, res.dig(:body, :breakpoints, 0, :verified)
        req_continue
        assert_line_num 5
        req_terminate_debuggee
      end
    end

    def test_exception_options_breakpoints_are_replaced_by_the_next_request
      run_protocol_scenario PROGRAM, cdp: false do
        set_exception_options({ path: [{ names: ["MyError"] }], breakMode: "always" })
        send_dap_request 'setExceptionBreakpoints', filters: []
        assert_not_stopped_at_raise
        req_terminate_debuggee
      end
    end

    def test_invalid_exception_options_preserve_the_current_breakpoints
      run_protocol_scenario PROGRAM, cdp: false do
        set_exception_options({ path: [{ names: ['MyError'] }], breakMode: 'always' })
        response = send_custom_dap_request 'setExceptionBreakpoints', filters: [], exceptionOptions: [{ path: [nil], breakMode: 'always' }]
        assert_equal false, response.fetch(:success)

        req_continue
        assert_line_num 5
        req_terminate_debuggee
      end
    end

    {
      'never'         => { path: [{ names: ["MyError"] }], breakMode: "never" },
      'unhandled'     => { path: [{ names: ["MyError"] }], breakMode: "unhandled" },
      'userUnhandled' => { path: [{ names: ["MyError"] }], breakMode: "userUnhandled" },
      'negate'        => { path: [{ negate: true, names: ["MyError"] }], breakMode: "always" },
      'two_segments'  => { path: [{ names: ["Ruby Exceptions"] }, { names: ["MyError"] }], breakMode: "always" },
      'no_path'       => { breakMode: "always" },
      'no_names'      => { path: [{ names: [] }], breakMode: "always" },
    }.each do |name, option|
      define_method "test_exception_options_unsupported_#{name}" do
        run_protocol_scenario PROGRAM, cdp: false do
          res = set_exception_options(option)
          assert_equal false, res.dig(:body, :breakpoints, 0, :verified)
          assert_not_stopped_at_raise
          req_terminate_debuggee
        end
      end
    end
  end

  class CatchShareWithConsoleTest < ProtocolTestCase
    PROGRAM = <<~RUBY
     1| def foo
     2|   a = 1
     3|   raise "foo"
     4| end
     5|
     6| foo rescue nil
     7| :done
    RUBY

    def add_console_catch(arg)
      send_dap_request 'evaluate', expression: ",catch #{arg}", context: 'repl'
      assert_line_num 1
    end

    def set_runtime_error_filter(**filter_option)
      res = send_dap_request 'setExceptionBreakpoints', filters: [], filterOptions: [{filterId: 'RuntimeError', **filter_option}]
      assert_equal true, res.dig(:body, :breakpoints, 0, :verified)
    end

    # Stops at line 3 by an exception breakpoint, then at line 7 by a line breakpoint.
    def assert_one_exception_stop
      req_add_breakpoint 7
      stop = req_continue
      assert_equal 'exception', stop.dig(:body, :reason)
      assert_line_num 3
      req_continue
      assert_line_num 7
    end

    # The scenario starts with the client's own RuntimeError filter, as VS Code sets it.
    def test_dap_exception_filter_keeps_a_console_catch_on_the_same_class
      run_protocol_scenario PROGRAM, cdp: false do
        add_console_catch 'RuntimeError'
        set_runtime_error_filter condition: 'a == 2'
        assert_one_exception_stop
        req_terminate_debuggee
      end
    end

    def test_dap_exception_filter_does_not_take_a_console_catch_condition
      run_protocol_scenario PROGRAM, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: []
        add_console_catch 'RuntimeError if: a == 2'
        set_runtime_error_filter
        assert_one_exception_stop
        req_terminate_debuggee
      end
    end

    def test_dap_and_console_catch_breakpoints_share_a_stop
      run_protocol_scenario PROGRAM, cdp: false do
        add_console_catch 'RuntimeError'
        set_runtime_error_filter
        assert_one_exception_stop
        req_terminate_debuggee
      end
    end
  end
end
