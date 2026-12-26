# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  # Requests that race with the stops they are for: each must get one response, for the stop it was sent at.
  module DAPRequestRaceHelper
    private

    # Sends a request without waiting for its response; returns its seq.
    def send_only command, **arguments
      send_request command, **arguments
      @seq
    end

    # The next message that matches, keeping the others for later calls.
    def await_message timeout = ProtocolTestCase::TIMEOUT_SEC
      @kept ||= []
      if (i = @kept.index { |m| yield m })
        return @kept.delete_at(i)
      end
      Timeout.timeout(timeout) do
        loop do
          m = @queue.pop
          @backlog << "V<D #{JSON.dump(m)}"
          return m if yield m
          @kept << m
        end
      end
    rescue Timeout::Error
      nil
    end

    def await_response seq, timeout = ProtocolTestCase::TIMEOUT_SEC
      await_message(timeout) { |m| m[:type] == 'response' && m[:request_seq] == seq }
    end

    def await_stopped timeout = ProtocolTestCase::TIMEOUT_SEC
      await_message(timeout) { |m| m[:type] == 'event' && m[:event] == 'stopped' }
    end

    def top_frame thread_id
      res = await_response(send_only('stackTrace', threadId: thread_id))
      res.dig(:body, :stackFrames, 0)
    end

    # The first stop (the pause at attach) comes after the responses that the reader thread gives itself, such as
    # setBreakpoints: wait for it before them, so that a later wait for a stop does not take it.
    def await_first_stop
      assert_not_nil await_stopped, 'no stop at attach'
    end

    def thread_ids
      await_response(send_only('threads')).dig(:body, :threads).map { |t| t[:id] }
    end
  end

  class DAPReferenceAtNestedStopTest < ProtocolTestCase
    include DAPRequestRaceHelper

    PROGRAM = <<~RUBY
       1| def m(x)
       2|   y = x * 2
       3|   y
       4| end
       5| outer = 10
       6| outer
    RUBY

    # A scopes request sent with an evaluation, as for a watch and the variables view, reaches the session at the
    # nested stop the evaluation hits.  Its frame there is m's frame, not the one the client got at line 6.
    def test_a_frame_of_the_enclosing_stop_is_not_answered_at_a_nested_stop
      omit 'a breakpoint does not stop in an evaluation without TracePoint.allow_reentry' unless TracePoint.respond_to?(:allow_reentry)
      run_protocol_scenario PROGRAM, cdp: false do
        await_first_stop
        req_add_breakpoint 2
        req_add_breakpoint 6
        stopped = req_continue
        thread = stopped.dig(:body, :threadId)
        frame = top_frame(thread)
        assert_equal 6, frame[:line]

        evaluation = send_only('evaluate', expression: 'm(5)', frameId: frame[:id], context: 'watch')
        scopes = send_only('scopes', frameId: frame[:id])
        assert_not_nil await_stopped
        res = await_response(scopes)
        assert_equal false, res[:success], "scopes of line 6 answered at the stop in m: #{res.inspect}"

        assert_equal true, await_response(send_only('continue', threadId: thread))[:success]
        assert_equal true, await_response(evaluation)[:success]
        assert_not_nil await_stopped # the stop at line 6 again
        req_terminate_debuggee
      end
    end
  end

  class DAPRequestAfterContinueTest < ProtocolTestCase
    include DAPRequestRaceHelper

    # Runs until the test creates the file.
    PROGRAM = <<~RUBY
       1| done = "\#{__FILE__}.done"
       2| p done
       3| sleep 0.01 until File.exist?(done)
    RUBY

    # A watch evaluation sent right after continue, before its response, is answered: the stop ends either before
    # the reader takes it or after, but not before the session reads it.
    def test_a_request_for_a_stop_that_ended_is_answered_at_once
      run_protocol_scenario PROGRAM, cdp: false do
        await_first_stop
        req_add_breakpoint 2
        stopped = req_continue
        thread = stopped.dig(:body, :threadId)
        frame = top_frame(thread)
        assert_equal 2, frame[:line]

        continued = send_only('continue', threadId: thread)
        evaluation = send_only('evaluate', expression: '1 + 1', frameId: frame[:id], context: 'watch')
        assert_equal true, await_response(continued)[:success]
        res = await_response(evaluation)
        assert_not_nil res, 'no response while the program runs'
        assert_equal false, res[:success]

        # A request that needs a stop, sent while the program runs.
        res = await_response(send_only('stackTrace', threadId: thread))
        assert_not_nil res, 'no response while the program runs'
        assert_equal false, res[:success]
        File.write("#{temp_file_path}.done", '')
      end
    ensure
      File.delete("#{temp_file_path}.done") if File.exist?("#{temp_file_path}.done")
    end
  end

  class DAPRequestRightAfterStoppedTest < ProtocolTestCase
    include DAPRequestRaceHelper

    # The debugger goes on late after it wrote a stopped event, as on a busy machine.
    PROGRAM = <<~RUBY
       1| ui = DEBUGGER__::SESSION.instance_variable_get(:@ui)
       2| def ui.send_event(name, **)
       3|   super
       4|   sleep 0.2 if name == 'stopped'
       5| end
       6| a = 1
       7| b = 2
       8| c = 3
    RUBY

    def test_a_step_and_a_continue_sent_right_after_the_stopped_event_are_taken
      run_protocol_scenario PROGRAM, cdp: false do
        await_first_stop
        req_add_breakpoint 6
        thread = req_continue.dig(:body, :threadId)
        res = await_response(send_only('next', threadId: thread))
        assert_equal true, res[:success], res.inspect

        assert_not_nil await_stopped
        res = await_response(send_only('continue', threadId: thread))
        assert_equal true, res[:success], res.inspect
      end
    end
  end

  class DAPRequestAtThreadEndTest < ProtocolTestCase
    include DAPRequestRaceHelper

    PROGRAM = <<~RUBY
       1| worker = Thread.new do
       2|   a = 1
       3| end
       4| worker.join
       5| b = 2
       6| b
    RUBY

    # The selected thread ends while the prompt waits: the stop ends, and the request read then still gets a response.
    def test_a_request_read_when_its_thread_ended_is_answered
      run_protocol_scenario PROGRAM, cdp: false do
        await_first_stop
        req_add_breakpoint 2
        req_add_breakpoint 6
        stopped = req_continue
        worker = stopped.dig(:body, :threadId)
        frame = top_frame(worker)
        assert_equal 2, frame[:line]

        # The killer sleeps before the evaluation ends; its line has no line event after the sleep, which the
        # thread stopper would pause (as in ThreadEndAtItsStopTest).
        killer = '(Thread.new(Thread.current) { |w| sleep 0.5; w.kill }; sleep 0.1; :killer)'
        res = await_response(send_only('evaluate', expression: killer, frameId: frame[:id], context: 'repl'))
        assert_equal true, res[:success]
        # The worker tells the session of its end before it leaves Thread.list, which the threads request reads.
        sleep 0.01 while thread_ids.include?(worker)
        res = await_response(send_only('evaluate', expression: ':not_run', frameId: frame[:id], context: 'repl'))
        assert_not_nil res, 'no response to the request read when the thread ended'
        assert_equal false, res[:success]

        assert_not_nil await_stopped
        req_terminate_debuggee
      end
    end
  end
end
