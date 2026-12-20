# frozen_string_literal: true

require 'json'
require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPLogpointTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| def work(i)
       2|   i
       3| end
       4|
       5| 4.times { |i| work(i) }
       6| work(10)
       7| a = 1
    RUBY

    def test_logpoint_logs_without_stopping
      run_protocol_scenario PROGRAM, cdp: false do
        log, _stop = set_line_breakpoints({line: 2, logMessage: 'i={i} sq={i * i}'}, {line: 7})
        assert_equal true, log.fetch(:verified), log.inspect

        req_continue
        assert_line_num 7

        outputs = logpoint_outputs
        assert_equal ['i=0 sq=0', 'i=1 sq=1', 'i=2 sq=4', 'i=3 sq=9', 'i=10 sq=100'], outputs.map { |o| o[:output].chomp }
        outputs.each do |o|
          assert_equal File.realpath(temp_file_path), File.realpath(o.dig(:source, :path))
          assert_equal 2, o[:line]
        end

        req_terminate_debuggee
      end
    end

    # A method breakpoint can log only from the debug console.
    def test_method_breakpoint_log_from_the_debug_console
      run_protocol_scenario PROGRAM, cdp: false do
        send_dap_request 'evaluate', expression: ',break Object#work log: work({i})', context: 'repl'
        set_line_breakpoints({line: 7})

        req_continue
        assert_line_num 7

        outputs = logpoint_outputs
        assert_equal %w[work(0) work(1) work(2) work(3) work(10)], outputs.map { |o| o[:output].chomp }
        outputs.each do |o|
          assert_equal File.realpath(temp_file_path), File.realpath(o.dig(:source, :path))
          assert_equal 1, o[:line]
        end

        req_terminate_debuggee
      end
    end

    def test_logpoint_with_conditions_braces_and_errors
      run_protocol_scenario PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, condition: 'i.odd?', hitCondition: '2', logMessage: '{[i].map { |x| x * 10 }} {no_such_name} {'}, {line: 7})

        req_continue
        assert_line_num 7

        outputs = logpoint_outputs.map { |o| o[:output].chomp }
        assert_equal 1, outputs.size, outputs.inspect
        assert_match(/\A\[30\] #<NameError: .*no_such_name.*> \{\z/, outputs.first)

        req_terminate_debuggee
      end
    end

    def test_logpoint_with_values_in_incompatible_encodings
      run_protocol_scenario PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, logMessage: 'a{"é"}b{[200].pack("C")}c', condition: 'i == 0'}, {line: 7})

        req_continue
        assert_line_num 7
        assert_equal ["aéb\u{FFFD}c"], logpoint_outputs.map { |o| o[:output].chomp }

        req_terminate_debuggee
      end
    end

    # The program can end before the session thread runs to send them.
    def test_logs_are_sent_when_the_program_ends
      run_protocol_scenario PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, logMessage: 'i={i}'})

        send_dap_request 'continue', threadId: 1
        find_response :event, 'terminated', 'V<D'
        assert_equal %w[i=0 i=1 i=2 i=3 i=10], logpoint_outputs.map { |o| o[:output].chomp }
      end
    end

    def test_next_does_not_stop_at_a_logpoint
      run_protocol_scenario PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, logMessage: 'i={i}'}, {line: 6})

        req_continue
        assert_line_num 6
        assert_equal %w[i=0 i=1 i=2 i=3], logpoint_outputs.map { |o| o[:output].chomp }

        req_next
        assert_line_num 7
        assert_equal %w[i=10], logpoint_outputs.map { |o| o[:output].chomp }

        req_terminate_debuggee
      end
    end

    def test_empty_log_message_stops
      run_protocol_scenario PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, logMessage: ''})

        req_continue
        assert_line_num 2

        req_terminate_debuggee
      end
    end

    TRAP_PROGRAM = <<~RUBY
       1| trap(:USR1) {
       2|   got = :usr1
       3| }
       4| Process.kill(:USR1, Process.pid)
       5| sleep 0.5
       6| a = 1
    RUBY

    # A signal handler cannot take the lock that sending a message takes: nothing is logged.
    def test_logpoint_in_a_signal_handler_is_skipped
      omit 'no SIGUSR1' unless Signal.list.key?('USR1')

      run_protocol_scenario TRAP_PROGRAM, cdp: false do
        set_line_breakpoints({line: 2, logMessage: 'in handler: {got.inspect}'}, {line: 6})

        req_continue
        assert_line_num 6
        assert_equal [], logpoint_outputs

        req_terminate_debuggee
      end
    end

    def test_logpoint_in_a_file_loaded_later
      with_extra_tempfile do |extra|
        program = <<~RUBY
           1| require_relative #{extra.path.dump}
           2| 3.times { |i| Lib.work(i) }
           3| a = 1
        RUBY
        run_protocol_scenario program, cdp: false do
          send_dap_request 'setBreakpoints', source: {path: extra.path}, breakpoints: [{line: 3, logMessage: 'n={n}'}]
          set_line_breakpoints({line: 3})

          req_continue
          assert_line_num 3
          assert_equal %w[n=0 n=1 n=2], logpoint_outputs.map { |o| o[:output].chomp }

          req_terminate_debuggee
        end
      end
    end

    def extra_file
      <<~RUBY
        module Lib
          def self.work(n)
            n + 1
          end
        end
      RUBY
    end

    def test_capability_is_advertised
      run_protocol_scenario PROGRAM, cdp: false do
        response = find_response :command, 'initialize', 'V<D'
        assert_equal true, response.dig(:body, :supportsLogPoints)
        req_terminate_debuggee
      end
    end

    BUSY_PROGRAM = <<~RUBY
       1| i = 0
       2| while i < 300_000
       3|   i += 1
       4| end
       5| sleep 10
    RUBY

    # The thread that logs sends at each pass; the requests get answered in between.
    def test_requests_are_answered_while_a_logpoint_logs_in_a_busy_loop
      run_protocol_scenario BUSY_PROGRAM, cdp: false do
        set_line_breakpoints({line: 3, logMessage: 'i={i}'})

        send_dap_request 'continue', threadId: 1
        send_dap_request 'pause', threadId: 1
        stopped = find_response :event, 'stopped', 'V<D'
        stack = send_dap_request 'stackTrace', threadId: stopped.dig(:body, :threadId)
        frame = stack.dig(:body, :stackFrames, 0, :id)
        # Answered when the loop ended, the pause would stop in the sleep.
        evaluated = send_dap_request 'evaluate', frameId: frame, expression: 'i < 300_000', context: 'repl'
        assert_equal 'true', evaluated.dig(:body, :result)

        set_line_breakpoints
        req_terminate_debuggee
      end
    end

    private

    def set_line_breakpoints(*breakpoints)
      response = send_dap_request 'setBreakpoints', source: {path: temp_file_path}, breakpoints: breakpoints
      response.dig(:body, :breakpoints)
    end

    # The output events with a source received since the last call.
    def logpoint_outputs
      @logpoint_backlog_index ||= 0
      lines = @backlog[@logpoint_backlog_index..]
      @logpoint_backlog_index = @backlog.size
      lines.filter_map { |line|
        next unless line.start_with?('V<D ')
        msg = JSON.parse(line.delete_prefix('V<D '), symbolize_names: true)
        msg[:body] if msg[:type] == 'event' && msg[:event] == 'output' && msg.dig(:body, :source)
      }
    end
  end
end
