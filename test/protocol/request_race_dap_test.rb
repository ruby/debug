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
        req_add_breakpoint 2
        req_add_breakpoint 6
        stopped = req_continue
        worker = stopped.dig(:body, :threadId)
        frame = top_frame(worker)
        assert_equal 2, frame[:line]

        killer = '(Thread.new(Thread.current) { |w| sleep 0.5; w.kill }; sleep 0.1; :killer)'
        res = await_response(send_only('evaluate', expression: killer, frameId: frame[:id], context: 'repl'))
        assert_equal true, res[:success]
        sleep 1
        res = await_response(send_only('evaluate', expression: ':not_run', frameId: frame[:id], context: 'repl'))
        assert_not_nil res, 'no response to the request read when the thread ended'
        assert_equal false, res[:success]

        assert_not_nil await_stopped
        req_terminate_debuggee
      end
    end
  end
end
