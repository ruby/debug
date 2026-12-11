# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class UnsupportedDAPRequestTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| value = 1
      2| value += 1
      3| __LINE__
    RUBY

    def test_unknown_request_leaves_session_usable
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_continue

        command = 'unknownDebugRequest'
        response = send_custom_dap_request command
        assert_equal command, response.fetch(:command)
        assert_equal false, response.fetch(:success)
        assert_match(/unsupported/i, response.fetch(:message))

        stack = send_dap_request 'stackTrace', threadId: 1
        assert_equal 2, stack.dig(:body, :stackFrames, 0, :line)
        req_add_breakpoint 3
        req_continue
        assert_line_num 3
        req_terminate_debuggee
      end
    end
  end
end
