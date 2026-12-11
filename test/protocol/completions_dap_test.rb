# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPCompletionsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| dap_first = 1
      2| dap_last = 2
      3| receiver = 'example'
      4| __LINE__
    RUBY

    def test_completion_lines_and_empty_input
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        assert_includes completion_labels(frame, text: "dap_f\ndap_l", column: 6), 'dap_first'
        assert_includes completion_labels(frame, text: "dap_f\ndap_l", column: 6, line: 2), 'dap_last'
        assert_empty completion_labels(frame, text: '', column: 1)
        assert_empty completion_labels(frame, text: "dap_f\n", column: 1, line: 2)

        req_terminate_debuggee
      end
    end

    def test_invalid_completion_input_leaves_session_usable
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)

        response = send_custom_dap_request 'completions', frameId: 2**31 - 1, text: 'dap_f', column: 6
        assert_equal false, response.fetch(:success)
        assert_match(/frameId/, response.fetch(:message))
        response = send_custom_dap_request 'completions', frameId: frame, text: "dap_f\n", column: 1, line: 3
        assert_equal false, response.fetch(:success)
        assert_match(/line/, response.fetch(:message))
        response = send_custom_dap_request 'completions', frameId: frame, text: 'dap_f', column: '6'
        assert_equal false, response.fetch(:success)
        assert_match(/column/, response.fetch(:message))
        assert_includes completion_labels(frame, text: 'dap_f', column: 6), 'dap_first'

        req_terminate_debuggee
      end
    end

    def test_completion_replaces_the_typed_prefix
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        [
          ['dap', 4, 1, 'dap_first', 1, 3, 'dap_first'],
          ['dap + 1', 4, 1, 'dap_first', 1, 3, 'dap_first + 1'],
          ['receiver.up', 12, 1, 'receiver.upcase', 10, 2, 'receiver.upcase'],
          ["dap_l\ndap", 4, 2, 'dap_first', 7, 3, "dap_l\ndap_first"],
          ['"😀"; dap', 10, 1, 'dap_first', 7, 3, '"😀"; dap_first'],
        ].each do |text, column, line, label, start, length, expected|
          target = completion_targets(frame, text: text, column: column, line: line).find { |item| item[:label] == label }
          assert_not_nil target, text
          assert_equal [start, length], target.values_at(:start, :length), text

          input = text.encode(Encoding::UTF_16LE)
          offset = (target.fetch(:start) - 1) * 2
          suffix = offset + target.fetch(:length) * 2
          result = input.byteslice(0, offset) + target.fetch(:text).encode(input.encoding) + input.byteslice(suffix..)
          assert_equal expected, result.encode(Encoding::UTF_8), text
        end

        req_terminate_debuggee
      end
    end

    private

    def completion_labels(frame, **arguments)
      completion_targets(frame, **arguments).map { |target| target.fetch(:label) }
    end

    def completion_targets(frame, **arguments)
      response = send_dap_request 'completions', frameId: frame, **arguments
      assert_equal true, response.fetch(:success)
      response.fetch(:body).fetch(:targets)
    end
  end
end
