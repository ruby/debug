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

    def test_exception_info_survives_raising_backtrace_and_cause
      program = <<~RUBY
         1| class BrokenError < RuntimeError
         2|   def backtrace; raise 'backtrace exploded'; end
         3|   def cause; raise 'cause exploded'; end
         4| end
         5| begin
         6|   raise BrokenError, 'broken'
         7| rescue BrokenError
         8| end
         9| a = 1
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: ['any']

        stop = req_continue
        assert_line_num 6
        info = exception_info(stop)
        assert_equal 'BrokenError', info[:exceptionId]
        details = info[:details]
        assert_equal 'broken', details[:message]
        assert_match(/RuntimeError raised by #backtrace/, details[:stackTrace])
        assert_nil details[:innerException]

        req_terminate_debuggee
      end
    end

    def test_exception_info_survives_an_odd_class_name_and_endless_causes
      program = <<~RUBY
         1| class SymbolNameError < RuntimeError
         2|   def self.name; :sym; end
         3| end
         4| class FreshCauseError < RuntimeError
         5|   def cause; FreshCauseError.new('fresh'); end
         6| end
         7| [SymbolNameError, FreshCauseError].each do |klass|
         8|   begin
         9|     raise klass, 'odd'
        10|   rescue klass
        11|   end
        12| end
        13| a = 1
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: ['any']

        stop = req_continue
        assert_line_num 9
        info = exception_info(stop)
        assert_equal 'SymbolNameError', info[:exceptionId]
        assert_equal 'SymbolNameError', info.dig(:details, :typeName)

        stop = req_continue
        assert_line_num 9
        details = exception_info(stop)[:details]
        depth = 0
        depth += 1 while details = details[:innerException]&.first
        assert_operator depth, :<=, 10

        req_terminate_debuggee
      end
    end

    def test_exception_whose_message_is_not_utf8
      program = <<~'RUBY'
         1| begin
         2|   raise ArgumentError, "caf\xE9"
         3| rescue ArgumentError
         4| end
         5| a = 1
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: ['any']

        stop = req_continue
        assert_equal 'exception', stop.dig(:body, :reason)
        assert_line_num 2
        info = exception_info(stop)
        assert_equal "caf\u{FFFD}", info[:description]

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
