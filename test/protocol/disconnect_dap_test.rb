# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__

  class DisconnectDAPTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| module Foo
       2|   class Bar
       3|     def self.a
       4|       "hello"
       5|     end
       6|   end
       7|   loop do
       8|     b = 1
       9|   end
      10|   Bar.a
      11|   bar = Bar.new
      12| end
    RUBY

    def test_disconnect_without_terminateDebuggee_keeps_debuggee_alive
      run_protocol_scenario PROGRAM, cdp: false do
        req_dap_disconnect(terminate_debuggee: false)
        attach_to_dap_server
        assert_reattached
        # suspends the debuggee so it'll take the later requests (include terminate)
        suspend_debugee
        req_terminate_debuggee
      end
    end

    def test_disconnect_with_terminateDebuggee_kills_debuggee
      run_protocol_scenario PROGRAM, cdp: false do
        req_dap_disconnect(terminate_debuggee: true)
      end
    end

    def test_disconnect_without_arguments_resumes_an_attached_debuggee
      run_protocol_scenario "1| puts 'dap disconnect resumed'\n", cdp: false do
        send type: 'request', command: 'disconnect'
        response = find_crt_dap_response
        assert_dap_response :DisconnectResponse, response
        assert_equal true, response.fetch(:success)
        close_reader

        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.chomp == 'dap disconnect resumed' }
        end
      end
    end

    def test_invalid_disconnect_keeps_the_debuggee_and_breakpoints
      run_protocol_scenario "1| value = 1\n2| puts value\n", cdp: false do
        req_add_breakpoint 2

        [
          [{ terminateDebuggee: 'false' }, /terminateDebuggee/],
          [{ terminateDebuggee: nil }, /terminateDebuggee/],
          ['invalid argument object', /arguments/],
        ].each do |arguments, message|
          send type: 'request', command: 'disconnect', arguments: arguments
          response = find_crt_dap_response
          assert_equal false, response.fetch(:success)
          assert_match message, response.fetch(:message)
        end

        stop = req_continue
        assert_equal 'breakpoint', stop.dig(:body, :reason)
        assert_line_num 2
        req_terminate_debuggee
      end
    end

    def test_dap_replacement_and_disconnect_preserve_console_breakpoints
      program = <<~'RUBY'
        1| binding.b do: 'break 3 ;; break 6 if: ($console_line_hit = true) && false ;; catch RuntimeError if: ($console_catch_hit = true) && false'
        2| binding.b
        3| value = 1
        4| value += 1
        5| raise 'caught' rescue nil
        6| puts "breakpoint conditions: #{!!$console_line_hit} #{!!$console_catch_hit} #{!!$dap_hit}"
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: []
        req_continue
        assert_line_num 2

        response = send_dap_request 'setBreakpoints', source: {path: temp_file_path},
                                    breakpoints: [{line: 3}, {line: 4, condition: '($dap_hit = true) && false'}]
        assert_equal true, response.dig(:body, :breakpoints, 1, :verified)
        send_dap_request 'setExceptionBreakpoints', filters: ['RuntimeError']

        stop = req_continue
        assert_equal 'breakpoint', stop.dig(:body, :reason)
        assert_line_num 3

        req_dap_disconnect(terminate_debuggee: false)
        assert_equal 'breakpoint conditions: true true false', debuggee_output('breakpoint conditions:')
      end
    end

    def test_reconnect_after_socket_close_does_not_keep_dap_breakpoints
      program = <<~'RUBY'
        1| STDIN.gets
        2| puts "stale breakpoint: #{!!$stale_breakpoint}"
      RUBY
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 2, cond: '($stale_breakpoint = true) && false'
        assert_line_num 1
        close_reader
        attach_to_dap_server
        assert_reattached
        @remote_info.w.puts 'resume'
        assert_equal 'stale breakpoint: false', debuggee_output('stale breakpoint:')
      end
    end

    def test_reconnect_after_a_malformed_frame_does_not_keep_dap_breakpoints
      program = <<~'RUBY'
        1| STDIN.gets
        2| puts "stale breakpoint: #{!!$stale_breakpoint}"
      RUBY
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 2, cond: '($stale_breakpoint = true) && false'
        assert_line_num 1
        @sock.write "not a DAP header\r\n"
        close_reader
        attach_to_dap_server
        assert_reattached
        @remote_info.w.puts 'resume'
        assert_equal 'stale breakpoint: false', debuggee_output('stale breakpoint:')
      end
    end

    private

    def debuggee_output(prefix)
      Timeout.timeout(TIMEOUT_SEC) do
        until line = @remote_info.debuggee_backlog.find { |entry| entry.start_with?(prefix) }
          sleep 0.01
        end
        line.chomp
      end
    end

    def suspend_debugee
      send_dap_request "pause", threadId: 1
    end

    def assert_reattached
      res = find_crt_dap_response
      result_cmd = res.dig(:command)
      assert_equal 'configurationDone', result_cmd
    end
  end
end
