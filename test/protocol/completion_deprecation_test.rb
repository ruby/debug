# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class CompletionDeprecationTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| a = 1
      2| a.itself
    RUBY

    def test_completions_do_not_warn_about_input_completor
      previous = ENV['RUBYOPT']
      # deprecate_constant is silent unless verbose warnings are on
      ENV['RUBYOPT'] = [previous, '-w'].compact.join(' ')
      run_protocol_scenario PROGRAM, cdp: false do
        find_response :event, 'stopped', 'V<D'
        frames = send_dap_request 'stackTrace', threadId: 1, startFrame: 0, levels: 20
        frame_id = frames.dig(:body, :stackFrames, 0, :id)
        res = send_custom_dap_request 'completions', frameId: frame_id, text: 'Ar', column: 2, line: 1
        labels = res.dig(:body, :targets).map {|target| target[:label] }
        assert_include labels, 'Array'
        assert_not_match(/InputCompletor/, @remote_info.debuggee_backlog.join)
        req_terminate_debuggee
      end
    ensure
      ENV['RUBYOPT'] = previous
    end
  end
end
