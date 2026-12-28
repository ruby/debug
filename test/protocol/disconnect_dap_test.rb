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

    def test_restart_disconnect_keeps_an_attached_debuggee_alive
      program = <<~RUBY
        1| STDIN.gets
        2| puts 'dap restart resumed'
      RUBY
      run_protocol_scenario program, cdp: false do
        disconnect_and_close restart: true, terminateDebuggee: true
        attach_to_dap_server
        assert_reattached

        @remote_info.w.puts 'resume'
        assert_equal 'dap restart resumed', debuggee_output('dap restart resumed')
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
          [{ suspendDebuggee: 'true' }, /suspendDebuggee/],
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
        req_continue # line 1: its do: commands continue
        find_response :event, 'continued', 'V<D'
        find_response :event, 'stopped', 'V<D'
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

    # The program ends unless it stays stopped, and then nothing can attach.
    def test_disconnect_with_suspendDebuggee_keeps_a_stopped_debuggee_stopped
      run_protocol_scenario "1| a = 1\n2| puts 'dap disconnect resumed'\n", cdp: false do
        send_dap_request 'disconnect', terminateDebuggee: false, suspendDebuggee: true
        close_reader

        attach_to_dap_server
        assert_reattached
        stop = find_response :event, 'stopped', 'V<D'
        assert_equal 'pause', stop.dig(:body, :reason)
        assert_line_num 1
        assert_not_include @remote_info.debuggee_backlog.map(&:chomp), 'dap disconnect resumed'

        req_terminate_debuggee
      end
    end

    # Evaluation results are kept across stops, but not for the next client.
    def test_the_next_client_does_not_get_the_evaluations_of_the_one_before
      run_protocol_scenario "1| a = 1\n2| puts 'dap disconnect resumed'\n", cdp: false do
        evaluation = send_dap_request 'evaluate', expression: '[:old_client_object]', context: 'repl'
        reference = evaluation.dig(:body, :variablesReference)
        assert_operator reference, :>, 0
        send_dap_request 'disconnect', terminateDebuggee: false, suspendDebuggee: true
        close_reader

        attach_to_dap_server
        assert_reattached
        find_response :event, 'stopped', 'V<D'
        variables = send_custom_dap_request 'variables', variablesReference: reference
        values = (variables.dig(:body, :variables) || []).map { |v| v[:value] }
        assert_not_include values, ':old_client_object'
        assert_equal false, variables[:success]

        req_terminate_debuggee
      end
    end

    # A new connection pauses a running debuggee anyway; this one stops before that.
    def test_disconnect_with_suspendDebuggee_stops_a_running_debuggee
      program = <<~RUBY
        1| loop do
        2|   puts 'tick'
        3|   sleep 0.05
        4| end
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) { sleep 0.01 until ticks > 0 }
        disconnect_and_close terminateDebuggee: false, suspendDebuggee: true

        sleep 0.3 # for the pause to take effect
        stopped_at = ticks
        sleep 0.5
        assert_equal stopped_at, ticks

        attach_to_dap_server
        assert_reattached
        find_response :event, 'stopped', 'V<D'

        # The session must have survived the closed socket to resume the program.
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) { sleep 0.01 until ticks > stopped_at }
        suspend_debugee
        req_terminate_debuggee
      end
    end

    def test_disconnect_with_terminateDebuggee_kills_a_running_debuggee
      program = <<~RUBY
        1| loop do
        2|   puts 'tick'
        3|   sleep 0.05
        4| end
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) { sleep 0.01 until ticks > 0 }
        disconnect_and_close terminateDebuggee: true
      end
    end

    # As a client's restart does, connect again before the stop the disconnect causes reads its command.
    def test_disconnect_with_terminateDebuggee_kills_a_running_debuggee_on_a_quick_reconnect
      program = <<~RUBY
         1| DEBUGGER__::UI_ServerBase.prepend(Module.new { def readline(prompt); sleep 1.0; super; end })
         2| loop do
         3|   puts 'tick'
         4|   sleep 0.05
         5| end
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) { sleep 0.01 until ticks > 0 }
        disconnect_and_close terminateDebuggee: true

        attach_to_dap_server
        assert_reattached
      end
    end

    # An explicit suspend wins over skip_bp. The delay lets the socket close before the stop reads a command.
    def test_disconnect_with_suspendDebuggee_stops_a_running_debuggee_with_skip_bp
      program = <<~RUBY
         1| DEBUGGER__::CONFIG[:skip_bp] = true
         2| DEBUGGER__::UI_ServerBase.prepend(Module.new { def readline(prompt); sleep 0.5; super; end })
         3| loop do
         4|   puts 'tick'
         5|   sleep 0.05
         6| end
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) { sleep 0.01 until ticks > 0 }
        disconnect_and_close terminateDebuggee: false, suspendDebuggee: true

        sleep 1.0 # for the pause and the delayed stop to take effect
        stopped_at = ticks
        sleep 0.5
        assert_equal stopped_at, ticks

        attach_to_dap_server
        assert_reattached
        find_response :event, 'stopped', 'V<D'
        req_terminate_debuggee
      end
    end

    def test_skip_bp_skips_a_breakpoint_after_a_plain_disconnect
      program = <<~RUBY
         1| DEBUGGER__::CONFIG[:skip_bp] = true
         2| STDIN.gets
         3| binding.break
         4| puts 'passed the breakpoint'
      RUBY
      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        disconnect_and_close terminateDebuggee: false
        @remote_info.w.puts 'go'
        assert_equal 'passed the breakpoint', debuggee_output('passed the breakpoint')
      end
    end

    # A trap handler defers the debugger's pause signal; past the 3 seconds the debugger waits
    # for it, the disconnect is given up and must not act on the next client's stop.
    BUSY_IN_TRAP_PROGRAM = <<~RUBY
      1| trap(:USR2) { puts 'busy'; sleep 4; puts 'busy done' }
      2| Process.kill(:USR2, $$)
      3| loop do
      4|   sleep 0.05
      5| end
    RUBY

    def test_a_disconnect_given_up_does_not_terminate_at_the_next_clients_stop
      assert_disconnect_given_up terminateDebuggee: true
    end

    def test_a_disconnect_given_up_does_not_suspend_at_the_next_clients_stop
      assert_disconnect_given_up terminateDebuggee: false, suspendDebuggee: true
    end

    def assert_disconnect_given_up(**args)
      omit 'no SIGUSR2' unless Signal.list['USR2']
      run_protocol_scenario BUSY_IN_TRAP_PROGRAM, cdp: false do
        send_dap_request 'continue', threadId: 1
        debuggee_output('busy')
        disconnect_and_close(**args)
        debuggee_output('busy done')

        attach_to_dap_server
        assert_reattached
        suspend_debugee
        assert_equal 'pause', find_response(:event, 'stopped', 'V<D').dig(:body, :reason)
        assert_line_num 4

        req_terminate_debuggee
      end
    end

    def test_terminateDebuggee_wins_over_suspendDebuggee
      run_protocol_scenario PROGRAM, cdp: false do
        send_dap_request 'disconnect', terminateDebuggee: true, suspendDebuggee: true
        close_reader
      end
    end

    def test_suspend_capability_is_advertised
      run_protocol_scenario "1| a = 1\n", cdp: false do
        response = find_response :command, 'initialize', 'V<D'
        assert_equal true, response.dig(:body, :supportSuspendDebuggee)
        req_terminate_debuggee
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

    # Like VS Code, close as soon as the request is out; the response still arrives.
    def disconnect_and_close(**args)
      send_request 'disconnect', **args
      @sock.close_write
      assert_equal true, find_crt_dap_response.fetch(:success)
      close_reader
    end

    def ticks
      @remote_info.debuggee_backlog.count { |line| line.chomp == 'tick' }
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
