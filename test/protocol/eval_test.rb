# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class EvalTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| a = 2
      2| b = 3
      3| c = 1
      4| d = 4
      5| e = 5
      6| f = 6
    RUBY

    def test_eval_evaluates_expressions
      run_protocol_scenario PROGRAM do
        req_add_breakpoint 5
        req_continue
        assert_repl_result({value: '2', type: 'Integer'}, 'a')
        assert_repl_result({value: '4', type: 'Integer'}, 'd')
        assert_repl_result({value: '3', type: 'Integer'}, '1+2')
        assert_repl_result({value: 'false', type: 'FalseClass'}, 'a == 1')
        req_terminate_debuggee
      end
    end

    def test_eval_executes_commands
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 3
        req_continue
        assert_repl_result({value: '(rdbg:command) b 5 ;; b 6', type: nil}, ",b 5 ;; b 6")
        req_continue
        assert_line_num 5
        req_continue
        assert_line_num 6
        req_terminate_debuggee
      end
    end
  end

  class EvaluateCommandThatAsksTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| a = 1
      2| b = 2
      3| c = 3
      4| d = 4
    RUBY

    # A DAP client cannot answer the confirmation, so nothing is removed.
    def test_command_that_asks_does_nothing
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_add_breakpoint 4
        req_continue
        assert_line_num 2

        assert_repl_result({value: '(rdbg:command) delete', type: nil}, ',delete')
        assert_repl_result({value: '(rdbg:command) undisplay', type: nil}, ',undisplay')

        req_continue
        assert_line_num 4
        req_terminate_debuggee
      end
    end
  end

  class EvaluateOnSomeFramesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| a = 2
      2| def foo
      3|   a = 4
      4| end
      5| foo
    RUBY

    def test_eval_evaluates_arithmetic_expressions
      omit 'this test is fragile on older versions' if RUBY_VERSION < '3.4.0'
      run_protocol_scenario PROGRAM do
        req_add_breakpoint 4
        req_continue
        assert_repl_result({value: '4', type: 'Integer'}, 'a', frame_idx: 0)
        assert_repl_result({value: '2', type: 'Integer'}, 'a', frame_idx: 1)
        req_terminate_debuggee
      end
    end
  end

  class DAPEvaluateArgumentsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| $dap_value = 10
      2| def foo
      3|   local_value = 5
      4|   __LINE__
      5| end
      6| foo
    RUBY

    def test_optional_frame_and_context
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        [{}, { expression: 1 }].each do |arguments|
          response = send_custom_dap_request 'evaluate', **arguments
          assert_equal false, response.fetch(:success)
          assert_match(/expression/i, response.fetch(:message))
        end

        [
          [{ expression: '$dap_value + 1' }, '11'],
          [{ expression: 'self', context: 'watch' }, 'main'],
          [{ expression: 'defined?(local_value)', context: 'repl' }, 'nil'],
          [{ expression: 'local_value + 1', frameId: frame }, '6'],
          [{ expression: 'local_value + 2', frameId: frame, context: 'variables' }, '7'],
          [{ expression: 'local_value', frameId: frame, context: 'hover' }, '5'],
        ].each do |arguments, expected|
          response = send_dap_request 'evaluate', **arguments
          assert_equal true, response.fetch(:success), arguments.inspect
          assert_equal expected, response.fetch(:body).fetch(:result)
        end

        response = send_custom_dap_request 'evaluate', expression: '1 + 2', frameId: 2**31 - 1
        assert_equal false, response.fetch(:success)
        assert_match(/frame/i, response.fetch(:message))
        req_terminate_debuggee
      end
    end
  end

  class EvaluateThreadTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| th0 = Thread.new{sleep}
      2| m = Mutex.new; q = Queue.new
      3| th1 = Thread.new do
      4|   m.lock; q << true
      5|   sleep 1
      6|   m.unlock
      7| end
      8| q.pop # wait for locking
      9| p :ok
    RUBY

    def test_eval_with_threads
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 9
        req_continue
        assert_repl_result({value: 'false', type: 'FalseClass'}, 'm.lock.nil?', frame_idx: 0)
        req_terminate_debuggee
      end
    end
  end
end
