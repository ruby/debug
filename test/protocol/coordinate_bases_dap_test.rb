# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPCoordinateBasesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| dap_first = 1
      2| dap_last = 2
      3| puts :done
    RUBY

    def attach_to_dap_server
      super(initialize_arguments: {clientID: 'coordinate-test', linesStartAt1: false, columnsStartAt1: false})
    end

    def test_zero_based_breakpoint_and_stack_coordinates
      run_protocol_scenario PROGRAM, cdp: false do
        response = send_dap_request 'setBreakpoints', source: {path: temp_file_path}, breakpoints: [{line: 1}]
        assert_equal [true, 1], response.dig(:body, :breakpoints, 0).values_at(:verified, :line)
        invalid = send_custom_dap_request 'setBreakpoints', source: {path: temp_file_path}, breakpoints: [{line: -1}]
        assert_equal false, invalid.fetch(:success)
        req_continue

        frame = stack_frame
        assert_equal [1, 0], frame.values_at(:line, :column)
        result = send_dap_request 'evaluate', frameId: frame.fetch(:id), expression: 'dap_first'
        assert_equal '1', result.dig(:body, :result)

        req_terminate_debuggee
      end
    end

    def test_pending_breakpoint_keeps_its_id_when_resolved_and_reloaded
      Tempfile.create(%w[debug-load- .rb]) do |file|
        File.write(file.path, "# comment\nvalue = 1\n")
        program = <<~RUBY
          1| load #{file.path.dump}
          2| load #{file.path.dump}
          3| puts :done
        RUBY
        run_protocol_scenario program, cdp: false do
          missing = send_dap_request 'setBreakpoints',
                                    source: {path: "#{file.path}.missing"}, breakpoints: [{line: 0}]
          assert_equal false, missing.dig(:body, :breakpoints, 0, :verified)

          response = send_dap_request 'setBreakpoints', source: {path: file.path}, breakpoints: [{line: 0}, {line: 1}]
          pending, overlapping = response.dig(:body, :breakpoints)
          id = pending.fetch(:id)
          assert_kind_of Integer, id
          assert_equal false, pending.fetch(:verified)

          send_dap_request 'continue', threadId: 1
          assert_breakpoint_change(id: id, verified: true, line: 1)
          assert_breakpoint_change(id: overlapping.fetch(:id), verified: false)
          assert_breakpoint_stop
          assert_equal 1, stack_frame.fetch(:line)

          File.write(file.path, "# comment\n# another comment\nvalue = 2\n")
          send_dap_request 'continue', threadId: 1
          assert_breakpoint_change(id: id, verified: true, line: 2)
          assert_breakpoint_stop
          assert_equal 2, stack_frame.fetch(:line)

          req_terminate_debuggee
        end
      end
    end

    def test_zero_based_completion_coordinates
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_continue

        frame_id = stack_frame.fetch(:id)
        first = send_dap_request 'completions', frameId: frame_id, text: "dap_f\ndap_l", column: 5
        assert_includes first.dig(:body, :targets).map { |target| target[:label] }, 'dap_first'
        last = send_dap_request 'completions', frameId: frame_id, text: "dap_f\ndap_l", line: 1, column: 5
        item = last.dig(:body, :targets).find { |target| target[:label] == 'dap_last' }
        assert_not_nil item
        assert_equal [6, 5], item.values_at(:start, :length)
        empty = send_dap_request 'completions', frameId: frame_id, text: 'dap', line: 0, column: 0
        assert_equal [], empty.dig(:body, :targets)

        req_terminate_debuggee
      end
    end

    private

    def assert_breakpoint_change(**expected)
      event = find_response :event, 'breakpoint', 'V<D'
      assert_dap_response 'BreakpointEvent', event
      assert_equal 'changed', event.dig(:body, :reason)
      assert_equal expected, event.dig(:body, :breakpoint)
    end

    def assert_breakpoint_stop
      stop = find_response :event, 'stopped', 'V<D'
      assert_equal 'breakpoint', stop.dig(:body, :reason)
    end

    def stack_frame
      response = send_dap_request 'stackTrace', threadId: 1
      response.fetch(:body).fetch(:stackFrames).first
    end
  end
end
