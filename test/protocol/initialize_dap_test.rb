# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPInitializeTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| puts :ready
    RUBY

    def attach_to_dap_server
      if @try_uri
        super(initialize_arguments: {pathFormat: 'uri'}, initialize_only: true)
      else
        super
      end
    end

    def test_initialize_rejects_uri_paths_and_allows_reconnect
      @try_uri = true
      run_protocol_scenario PROGRAM, cdp: false do
        response = find_crt_dap_response
        assert_equal 'initialize', response.fetch(:command)
        assert_equal false, response.fetch(:success)
        assert_match(/pathFormat.*uri/, response.fetch(:message))
        assert_not_nil @reader_thread.join(TIMEOUT_SEC), 'rejected connection remained open'
        assert_empty @queue
        @sock.close

        @try_uri = false
        attach_to_dap_server
        stop = find_response :event, 'stopped', 'V<D'
        assert_equal 'pause', stop.dig(:body, :reason)
        req_terminate_debuggee
      end
    end
  end
end
