# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPCompletionsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| dap_first = 1
      2| dap_last = 2
      3| receiver = 'example'
      4| empty_hash = {}
      5| __LINE__
    RUBY

    def test_completion_lines_and_empty_input
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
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
        req_add_breakpoint 5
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
      @dap_client_id = 'completion-test'
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        [
          ['dap', 4, 1, 'dap_first', 1, 3, 'dap_first'],
          ['empty_h', 8, 1, 'empty_hash', 1, 7, 'empty_hash'],
          ['dap + 1', 4, 1, 'dap_first', 1, 3, 'dap_first + 1'],
          ['receiver.up', 12, 1, 'receiver.upcase', 10, 2, 'receiver.upcase'],
          ["dap_l\ndap", 4, 2, 'dap_first', 7, 3, "dap_l\ndap_first"],
          ['"😀"; dap', 10, 1, 'dap_first', 7, 3, '"😀"; dap_first'],
        ].each do |text, column, line, label, start, length, expected|
          target = completion_targets(frame, text: text, column: column, line: line).find { |item| item[:label] == label }
          assert_not_nil target, text
          assert_false target.key?(:detail) if label == 'receiver.upcase'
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

    def test_vscode_completion_replaces_the_entire_typed_prefix
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        target = completion_targets(frame, text: 'empty_h', column: 8).find { |item| item[:label] == 'empty_hash' }
        assert_not_nil target
        assert_equal [0, 7, 'empty_hash'], target.values_at(:start, :length, :text)

        targets = completion_targets(frame, text: 'dap', column: 4)
        %w[dap_first dap_last].each do |label|
          target = targets.find { |item| item[:label] == label }
          assert_not_nil target, label
          assert_equal [0, 3, label], target.values_at(:start, :length, :text)
        end

        req_terminate_debuggee
      end
    end

    def test_completion_without_frame_uses_global_scope
      program = <<~RUBY
        1| DAPCompletionGlobal = 42
        2| def work
        3|   dap_local_only = 1
        4|   puts dap_local_only
        5| end
        6| work
      RUBY

      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 4
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        prefix = 'DAPCompletionGlob'
        global = completion_labels(nil, text: prefix, column: prefix.length + 1)
        assert_includes global, 'DAPCompletionGlobal'

        prefix = 'dap_local_'
        assert_includes completion_labels(frame, text: prefix, column: prefix.length + 1), 'dap_local_only'
        assert_empty completion_labels(nil, text: prefix, column: prefix.length + 1)

        req_terminate_debuggee
      end
    end

    def test_completions_do_not_warn_about_deprecated_input_completor
      program = <<~RUBY
        1| dap_first = 1
        2| dap_first.to_s
      RUBY

      previous_rubyopt = ENV['RUBYOPT']
      ENV['RUBYOPT'] = [previous_rubyopt, '-w'].compact.join(' ')
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 2
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        assert_includes completion_labels(frame, text: 'dap_f', column: 6), 'dap_first'
        assert_not_match(/InputCompletor/, @remote_info.debuggee_backlog.join)

        req_terminate_debuggee
      end
    ensure
      ENV['RUBYOPT'] = previous_rubyopt
    end

    def test_completion_with_types
      program = <<~RUBY
        1| list = [1, 2]
        2| __LINE__
      RUBY

      typed = nil
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 2
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame = stack.dig(:body, :stackFrames, 0, :id)
        # The debuggee's completor, as the completion request would load it.
        expression = %q{require File.join(File.dirname($LOADED_FEATURES.grep(%r{/debug/session\.rb\z}).first), 'ruby_completion'); DEBUGGER__::RubyCompletion.completor.inspect}
        completor = send_dap_request 'evaluate', frameId: frame, expression: expression, context: 'repl'
        if (typed = completor.dig(:body, :result) == '":type"')
          target = completion_targets(frame, text: 'list.first.ti', column: 14).find { |t| t[:label] == 'list.first.times' }
          assert_equal 'times', target&.fetch(:text)
          assert_includes completion_labels(frame, text: "y = list\ny.first.ti", column: 11, line: 2), 'y.first.times'
        end

        req_terminate_debuggee
      end
      omit 'repl_type_completor does not load in the debuggee' unless typed
    end

    # A pause stops the thread in a signal handler, where the completor and RBS signatures cannot be required.
    def test_completion_at_a_pause
      program = <<~RUBY
        1| pause_list = [1, 2]
        2| puts 'paused loop'
        3| loop { sleep 0.01 }
      RUBY

      run_protocol_scenario program, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('paused loop') }
        end
        send_dap_request 'pause', threadId: 1
        stopped = find_response :event, 'stopped', 'V<D'
        stack = send_dap_request 'stackTrace', threadId: stopped.dig(:body, :threadId)
        frame = stack.dig(:body, :stackFrames).find { |f| f[:name] == '<main>' }&.fetch(:id)

        assert_includes completion_labels(frame, text: 'pause_l', column: 8), 'pause_list'
        completor = send_dap_request 'evaluate', frameId: frame, expression: 'DEBUGGER__::RubyCompletion.completor.inspect', context: 'repl'
        # With repl_type_completor, the first completion also loads the RBS signatures.
        if completor.dig(:body, :result) == '":type"'
          assert_includes completion_labels(frame, text: 'pause_list.first.ti', column: 20), 'pause_list.first.times'
        end

        req_terminate_debuggee
      end
    end

    # At a pause the TracePoints run in the stopped thread: a NameError the completor raises and rescues
    # must not stop at the exception breakpoint.
    def test_completion_at_a_pause_does_not_stop_at_breakpoints
      program = <<~RUBY
        1| pause_obj = 'x'
        2| puts 'paused loop'
        3| loop { sleep 0.01 }
      RUBY

      run_protocol_scenario program, cdp: false do
        send_dap_request 'setExceptionBreakpoints', filters: ['any']
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('paused loop') }
        end
        send_dap_request 'pause', threadId: 1
        stopped = find_response :event, 'stopped', 'V<D'
        stack = send_dap_request 'stackTrace', threadId: stopped.dig(:body, :threadId)
        frame = stack.dig(:body, :stackFrames).find { |f| f[:name] == '<main>' }&.fetch(:id)

        assert_equal [], completion_labels(frame, text: 'NoSuchConstant.fo', column: 18)
        assert_includes completion_labels(frame, text: 'pause_obj.up', column: 13), 'pause_obj.upcase'
        assert_includes completion_labels(frame, text: 'pause_o', column: 8), 'pause_obj'
        reasons = @backlog.grep(/\AV<D .*"event":"stopped"/).map { |line| line[/"reason":"([^"]*)"/, 1] }
        assert_equal ['pause', 'pause'], reasons, 'the stop at the attach and the pause only'

        req_terminate_debuggee
      end
    end

    # The stopped thread is autoloading AutoFoo: another thread that reads AutoFoo waits for it.
    def test_completion_of_a_constant_the_stopped_thread_autoloads
      Dir.mktmpdir do |dir|
        auto_foo = File.join(dir, 'auto_foo.rb')
        File.write(auto_foo, "class AutoFoo\n  def self.hello_world; end\n  debugger\nend\n")
        program = <<~RUBY
          1| autoload :AutoFoo, #{auto_foo.dump}
          2| AutoFoo.hello_world
        RUBY

        run_protocol_scenario program, cdp: false do
          send_dap_request 'continue', threadId: 1
          stopped = find_response :event, 'stopped', 'V<D'
          stack = send_dap_request 'stackTrace', threadId: stopped.dig(:body, :threadId)
          frame = stack.dig(:body, :stackFrames, 0, :id)

          assert_includes completion_labels(frame, text: 'AutoFoo.hel', column: 12), 'AutoFoo.hello_world'

          req_terminate_debuggee
        end
      end
    end

    def attach_to_dap_server
      super(initialize_arguments: @dap_client_id ? {clientID: @dap_client_id} : {})
    end

    private

    def completion_labels(frame, **arguments)
      completion_targets(frame, **arguments).map { |target| target.fetch(:label) }
    end

    def completion_targets(frame, **arguments)
      arguments[:frameId] = frame unless frame.nil?
      response = send_dap_request 'completions', **arguments
      assert_equal true, response.fetch(:success)
      response.fetch(:body).fetch(:targets)
    end
  end
end
