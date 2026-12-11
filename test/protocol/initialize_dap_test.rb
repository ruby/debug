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
        super(initialize_arguments: @initialize_arguments || {})
      end
    end

    def test_initialize_without_variable_type_support
      @initialize_arguments = {supportsVariableType: false, supportsVariablePaging: false}
      run_protocol_scenario PROGRAM, cdp: false do
        initialize_response = find_response :command, 'initialize', 'V<D'
        assert_not_include initialize_response.fetch(:body), :supportsFunctionBreakpoints
        assert_equal true, initialize_response.dig(:body, :supportsDelayedStackTraceLoading)
        find_response :event, 'stopped', 'V<D'
        evaluation = send_dap_request 'evaluate', expression: '[42]'
        assert_equal true, evaluation[:success]
        assert_not_include evaluation.fetch(:body), :type

        reference = evaluation.dig(:body, :variablesReference)
        variables = send_dap_request 'variables', variablesReference: reference
        children = variables.dig(:body, :variables)
        assert_includes children.map { |child| child[:name] }, '0'
        assert_includes children.map { |child| child[:name] }, '#class'
        children.each { |child| assert_not_include child, :type }
        req_terminate_debuggee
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
