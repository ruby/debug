# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPExceptionInfoTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| module App
       2|   class Error < StandardError; end
       3| end
       4| def inner
       5|   raise ArgumentError, "bad arg"
       6| end
       7| begin
       8|   begin
       9|     inner
      10|   rescue
      11|     raise App::Error, "wrapped"
      12|   end
      13| rescue App::Error
      14| end
      15| a = 1
    RUBY

    def test_exception_info_at_an_exception_stop
      run_protocol_scenario PROGRAM, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: ['any']

        stop = req_continue
        assert_equal 'exception', stop.dig(:body, :reason)
        assert_line_num 5
        info = exception_info(stop)
        assert_equal 'ArgumentError', info[:exceptionId]
        assert_equal 'bad arg', info[:description]
        assert_equal 'always', info[:breakMode]
        details = info[:details]
        assert_equal 'ArgumentError', details[:typeName]
        assert_equal 'ArgumentError', details[:fullTypeName]
        assert_match(/:5:in /, details[:stackTrace].lines.first)
        assert_nil details[:innerException]

        stop = req_continue
        assert_line_num 11
        info = exception_info(stop)
        assert_equal 'App::Error', info[:exceptionId]
        assert_equal 'wrapped', info[:description]
        details = info[:details]
        assert_equal 'Error', details[:typeName]
        assert_equal 'App::Error', details[:fullTypeName]
        cause, = details[:innerException]
        assert_equal 'ArgumentError', cause[:typeName]
        assert_equal 'bad arg', cause[:message]

        req_terminate_debuggee
      end
    end

    def test_exception_info_at_another_stop_fails
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 15
        stop = req_continue
        assert_line_num 15

        # An error response, which the ExceptionInfoResponse schema does not describe.
        res = send_custom_dap_request 'exceptionInfo', threadId: stop.dig(:body, :threadId)
        assert_equal false, res[:success]
        assert_match(/did not stop at an exception/, res[:message])

        req_terminate_debuggee
      end
    end

    def test_capability_is_advertised
      run_protocol_scenario PROGRAM, cdp: false do
        response = find_response :command, 'initialize', 'V<D'
        assert_equal true, response.dig(:body, :supportsExceptionInfoRequest)
        req_terminate_debuggee
      end
    end

    private

    def exception_info(stop)
      res = send_dap_request 'exceptionInfo', threadId: stop.dig(:body, :threadId)
      assert_equal true, res[:success], res.inspect
      res[:body]
    end
  end
end
