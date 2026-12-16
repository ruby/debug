# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class ThreadsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| def foo
       2|   Thread.new { sleep 30 }
       3| end
       4|
       5| foo
       6| sleep 0.1 # make sure the thread stops
       7| binding.b
    RUBY

    def test_reponse_returns_correct_threads_info
      run_protocol_scenario PROGRAM, cdp: false do
        req_continue

        assert_threads_result(
          [
            /\.rb:\d:in [`']<main>'/,
            /\.rb:\d:in [`']block in (Object#)?foo'/
          ]
        )

        req_terminate_debuggee
      end
    end
  end

  class DAPThreadRoutingTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| def dap_worker(ready)
       2|   worker_value = ['worker']
       3|   ready << true
       4|   while worker_value
       5|     worker_value.length
       6|     Thread.pass
       7|   end
       8| end
       9| main_value = ['main']
      10| ready = Queue.new
      11| worker = Thread.new do
      12|   Thread.current.name = 'dap-worker'
      13|   dap_worker(ready)
      14| end
      15| ready.pop
      16| main_value.length
      17| puts 'dap worker running'
      18| worker.join
    RUBY

    def test_stack_and_variables_use_the_requested_thread
      run_protocol_scenario PROGRAM, cdp: false do
        main, worker = stop_with_two_threads

        worker_frames = stack_frames(worker)
        worker_frame = worker_frames.find { |frame| frame[:name].match?(/dap_worker/) }
        assert_not_nil worker_frame, worker_frames.inspect
        main_frames = stack_frames(main)
        assert_equal 16, main_frames.first.fetch(:line)
        assert_not_equal main_frames.first.fetch(:id), worker_frame.fetch(:id)

        [[main, main_frames], [worker, worker_frames]].each do |thread, frames|
          first_page = send_dap_request 'stackTrace', threadId: thread, startFrame: 0, levels: 1
          next_page = send_dap_request 'stackTrace', threadId: thread, startFrame: 1, levels: 0
          assert_equal frames.size, first_page.dig(:body, :totalFrames)
          assert_equal frames.size, next_page.dig(:body, :totalFrames)
          assert_equal frames, first_page.dig(:body, :stackFrames) + next_page.dig(:body, :stackFrames)
        end

        scopes = send_dap_request 'scopes', frameId: worker_frame.fetch(:id)
        locals = send_dap_request 'variables', variablesReference: scopes.dig(:body, :scopes, 0, :variablesReference)
        variable = locals.dig(:body, :variables).find { |entry| entry[:name] == 'worker_value' }
        assert_not_nil variable
        children = send_dap_request 'variables', variablesReference: variable.fetch(:variablesReference), filter: 'indexed'
        assert_equal ['"worker"'], children.dig(:body, :variables).map { |entry| entry.fetch(:value) }

        completions = send_dap_request 'completions', frameId: worker_frame.fetch(:id), text: 'worker_v', column: 9
        assert_includes completions.dig(:body, :targets).map { |target| target.fetch(:label) }, 'worker_value'

        evaluated = send_dap_request 'evaluate', frameId: worker_frame.fetch(:id), expression: 'worker_value.first'
        assert_equal true, evaluated.fetch(:success)
        assert_equal '"worker"', evaluated.dig(:body, :result)

        req_terminate_debuggee
      end
    end

    def test_next_steps_the_requested_worker_thread
      run_protocol_scenario PROGRAM, cdp: false do
        main, worker = stop_with_two_threads
        stack_frames(worker)
        assert_equal 16, stack_frames(main).first.fetch(:line)

        response = send_dap_request 'next', threadId: worker
        assert_equal true, response.fetch(:success)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal 'step', stopped.dig(:body, :reason)
        assert_equal worker, stopped.dig(:body, :threadId)
        assert_equal true, stopped.dig(:body, :allThreadsStopped)

        req_terminate_debuggee
      end
    end

    def test_continue_after_evaluating_in_the_worker_resumes_the_stopped_thread
      run_protocol_scenario PROGRAM, cdp: false do
        _main, worker = stop_with_two_threads
        worker_frame = stack_frames(worker).find { |frame| frame[:name].match?(/dap_worker/) }

        evaluated = send_dap_request 'evaluate', frameId: worker_frame.fetch(:id), expression: 'worker_value.first'
        assert_equal '"worker"', evaluated.dig(:body, :result)

        assert_equal true, send_dap_request('continue', threadId: worker).fetch(:success)
        wait_for_main_to_run

        req_terminate_debuggee
      end
    end

    # The evaluation compiles code, which the worker reports from within its stop.
    def test_continue_after_evaluating_in_the_worker_and_in_main_resumes_the_worker
      run_protocol_scenario PROGRAM, cdp: false do
        main, worker = stop_with_two_threads
        worker_frame = stack_frames(worker).find { |frame| frame[:name].match?(/dap_worker/) }
        main_frame = stack_frames(main).first

        evaluated = send_dap_request 'evaluate', frameId: worker_frame.fetch(:id), expression: 'worker_value.first'
        assert_equal '"worker"', evaluated.dig(:body, :result)
        evaluated = send_dap_request 'evaluate', frameId: main_frame.fetch(:id), expression: 'main_value.first'
        assert_equal '"main"', evaluated.dig(:body, :result)
        req_add_breakpoint 5

        assert_equal true, send_dap_request('continue', threadId: main).fetch(:success)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal worker, stopped.dig(:body, :threadId)

        req_terminate_debuggee
      end
    end

    def test_continue_after_stepping_the_worker_resumes_the_stopped_thread
      run_protocol_scenario PROGRAM, cdp: false do
        _main, worker = stop_with_two_threads
        stack_frames(worker)

        assert_equal true, send_dap_request('next', threadId: worker).fetch(:success)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal worker, stopped.dig(:body, :threadId)

        assert_equal true, send_dap_request('continue', threadId: worker).fetch(:success)
        wait_for_main_to_run

        req_terminate_debuggee
      end
    end

    def test_step_with_an_unavailable_thread_steps_the_stopped_thread
      run_protocol_scenario PROGRAM, cdp: false do
        main, = stop_with_two_threads

        response = send_custom_dap_request 'next', threadId: 2**31 - 1
        assert_equal true, response.fetch(:success)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal 'step', stopped.dig(:body, :reason)
        assert_equal main, stopped.dig(:body, :threadId)
        assert_equal 17, stack_frames(main).first.fetch(:line)

        req_terminate_debuggee
      end
    end

    def test_continue_resumes_all_threads
      run_protocol_scenario PROGRAM, cdp: false do
        main, worker = stop_with_two_threads
        req_add_breakpoint 17

        response = send_dap_request 'continue', threadId: worker
        assert_equal true, response.fetch(:success)
        assert_equal true, response.dig(:body, :allThreadsContinued)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal main, stopped.dig(:body, :threadId)
        assert_equal 17, stack_frames(main).first.fetch(:line)

        req_terminate_debuggee
      end
    end

    # Pause is process-wide; with no thread events, a client may send the ID of a thread that has ended.
    def test_pause_stops_the_process_with_any_thread_id
      run_protocol_scenario PROGRAM, cdp: false do
        main, _worker = stop_with_two_threads

        assert_equal true, send_dap_request('continue', threadId: main).fetch(:success)
        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('dap worker running') }
        end
        response = send_custom_dap_request 'continue', threadId: main
        assert_equal false, response.fetch(:success)
        assert_equal 'notStopped', response.fetch(:message)

        response = send_dap_request 'pause', threadId: 2**31 - 1
        assert_equal true, response.fetch(:success)
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal 'pause', stopped.dig(:body, :reason)
        assert_equal true, stopped.dig(:body, :allThreadsStopped)

        req_terminate_debuggee
      end
    end

    private

    def stop_with_two_threads
      req_add_breakpoint 16
      stop = req_continue
      main = stop.dig(:body, :threadId)
      threads = send_dap_request('threads').dig(:body, :threads)
      worker = threads.find { |thread| thread.fetch(:name).end_with?(' dap-worker') }
      assert_not_nil worker, threads.inspect
      [main, worker.fetch(:id)]
    end

    def wait_for_main_to_run
      Timeout.timeout(TIMEOUT_SEC) do
        Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('dap worker running') }
      end
    end

    def stack_frames(thread)
      loop do
        response = send_dap_request 'stackTrace', threadId: thread
        return response.fetch(:body).fetch(:stackFrames) if response.fetch(:success)

        Thread.pass
      end
    end
  end

  # Continue resumes every thread, so the ID of a thread that has ended still resumes (as in v1.11.2).
  class DAPContinueWithEndedThreadTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| q = Queue.new
       2| ready = Queue.new
       3| worker = Thread.new { ready << true; q.pop }
       4| ready.pop
       5| a = 1
       6| q << 1
       7| worker.join
       8| b = 2
       9| c = 3
    RUBY

    def test_continue_with_the_id_of_an_ended_thread_resumes
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        main = req_continue.dig(:body, :threadId)
        threads = send_dap_request('threads').dig(:body, :threads)
        worker = threads.map { |thread| thread.fetch(:id) }.find { |id| id != main }
        assert_not_nil worker, threads.inspect

        req_add_breakpoint 8
        req_add_breakpoint 9
        assert_equal main, req_continue.dig(:body, :threadId)
        threads = send_dap_request('threads').dig(:body, :threads)
        assert_equal [main], threads.map { |thread| thread.fetch(:id) }

        response = send_custom_dap_request 'continue', threadId: worker
        assert_equal true, response.fetch(:success), response.inspect
        assert_equal main, find_response(:event, 'stopped', 'V<D').dig(:body, :threadId)

        req_terminate_debuggee
      end
    end
  end

  class DAPThreadsStopAtSameBreakpointTest < ProtocolTestCase
    PROGRAM = <<~PROGRAM
       1| def work(i)
       2|   i
       3| end
       4|
       5| workers = 2.times.map do |i|
       6|   Thread.new { 3.times { work(i) } }
       7| end
       8| workers.each(&:join)
    PROGRAM

    def test_each_stop_is_served_one_at_a_time
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        stopped = req_continue
        # One request per stop: validating a response against the schema is slow on a busy machine.
        6.times do |n|
          frames = send_dap_request 'stackTrace', threadId: stopped.dig(:body, :threadId), levels: 1
          assert_equal 2, frames.dig(:body, :stackFrames, 0, :line)
          stopped = req_continue if n < 5
        end

        req_terminate_debuggee
      end
    end
  end

  class DAPStopInEvaluationTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| def work
       2|   :worked
       3| end
       4| a = 4
       5| puts 'main ran'
    RUBY

    # The evaluation waits for the worker, so the worker's stop cannot wait until the evaluation ends.
    def test_a_stop_during_an_evaluation_is_served_in_it
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        main = req_continue.dig(:body, :threadId)
        req_add_breakpoint 2

        send_request 'evaluate', expression: 'Thread.new { work }.value', context: 'repl'
        evaluate_seq = @seq
        stopped = find_response :event, 'stopped', 'V<D'
        worker = stopped.dig(:body, :threadId)
        assert_not_equal main, worker
        frames = send_dap_request 'stackTrace', threadId: worker, levels: 1
        assert_equal 2, frames.dig(:body, :stackFrames, 0, :line)
        # The main thread runs the evaluation and cannot answer until it returns.
        assert_equal false, send_custom_dap_request('stackTrace', threadId: main, levels: 1).fetch(:success)

        assert_equal true, send_dap_request('continue', threadId: worker).fetch(:success)
        evaluated = find_response :request_seq, evaluate_seq, 'V<D'
        assert_dap_response :EvaluateResponse, evaluated
        assert_equal ':worked', evaluated.dig(:body, :result)
        # The client took the continue for all threads; the main thread's stop goes on.
        stopped = find_response :event, 'stopped', 'V<D'
        assert_equal main, stopped.dig(:body, :threadId)
        frames = send_dap_request 'stackTrace', threadId: main, levels: 1
        assert_equal 4, frames.dig(:body, :stackFrames, 0, :line)

        send_dap_request 'continue', threadId: main
        find_response :event, 'terminated', 'V<D'
        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('main ran') }
        end
      end
    end

    STEP_PROGRAM = <<~RUBY
       1| def work
       2|   a = 2
       3|   :worked
       4| end
       5| a = 5
       6| puts 'main ran'
    RUBY

    # A step in a nested stop stops again in it; only leaving the nested stop resumes the enclosing one.
    def test_a_step_in_a_nested_stop_sends_no_extra_stopped_event
      run_protocol_scenario STEP_PROGRAM, cdp: false do
        req_add_breakpoint 5
        main = req_continue.dig(:body, :threadId)
        req_add_breakpoint 2

        send_request 'evaluate', expression: 'Thread.new { work }.value', context: 'repl'
        evaluate_seq = @seq
        worker = find_response(:event, 'stopped', 'V<D').dig(:body, :threadId)

        send_request 'next', threadId: worker
        messages = receive_until :event, 'stopped'
        assert_equal 'step', messages.last.dig(:body, :reason)
        send_request 'stackTrace', threadId: worker, levels: 1
        stack_seq = @seq
        messages = receive_until :request_seq, stack_seq
        assert_equal 3, messages.last.dig(:body, :stackFrames, 0, :line)

        send_request 'continue', threadId: worker
        messages += receive_until :request_seq, evaluate_seq
        assert_equal ':worked', messages.last.dig(:body, :result)
        stopped = messages.select { |m| m[:event] == 'stopped' }
        assert_equal [], stopped, 'no stopped event before the evaluation returns'
        assert_equal main, find_response(:event, 'stopped', 'V<D').dig(:body, :threadId)

        send_dap_request 'continue', threadId: main
        find_response :event, 'terminated', 'V<D'
      end
    end

    # As a watch expression does at each stop; continuing must run the stopped threads again.
    def test_continue_after_an_evaluation_in_a_nested_stop
      run_protocol_scenario STEP_PROGRAM, cdp: false do
        req_add_breakpoint 5
        main = req_continue.dig(:body, :threadId)
        req_add_breakpoint 2

        send_request 'evaluate', expression: 'Thread.new { work }.value', context: 'repl'
        evaluate_seq = @seq
        worker = find_response(:event, 'stopped', 'V<D').dig(:body, :threadId)
        frame = send_dap_request('stackTrace', threadId: worker, levels: 1).dig(:body, :stackFrames, 0)
        watched = send_dap_request 'evaluate', expression: 'a.inspect', frameId: frame.fetch(:id), context: 'watch'
        assert_equal '"nil"', watched.dig(:body, :result)

        assert_equal true, send_dap_request('continue', threadId: worker).fetch(:success)
        evaluated = find_response :request_seq, evaluate_seq, 'V<D'
        assert_equal ':worked', evaluated.dig(:body, :result)
        assert_equal main, find_response(:event, 'stopped', 'V<D').dig(:body, :threadId)

        send_dap_request 'continue', threadId: main
        find_response :event, 'terminated', 'V<D'
      end
    end

    private

    def receive_until key, target
      messages = []
      Timeout.timeout(TIMEOUT_SEC) do
        loop do
          res = @queue.pop
          @backlog << "V<D #{JSON.dump(res)}"
          messages << res
          return messages if res[key] == target
        end
      end
    rescue Timeout::Error
      flunk create_protocol_message "TIMEOUT ERROR (#{TIMEOUT_SEC} sec) while waiting: #{key} #{target}"
    end
  end

  class DAPEvaluateAtPauseTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| x = 42
       2| puts 'paused loop'
       3| loop { sleep 0.01 }
    RUBY

    # A pause stops the thread in a signal handler, where an evaluation must not take a lock.
    def test_evaluate_at_a_pause
      run_protocol_scenario PROGRAM, cdp: false do
        send_dap_request 'continue', threadId: 1
        Timeout.timeout(TIMEOUT_SEC) do
          Thread.pass until @remote_info.debuggee_backlog.any? { |line| line.include?('paused loop') }
        end
        send_dap_request 'pause', threadId: 1
        stopped = find_response :event, 'stopped', 'V<D'
        main = stopped.dig(:body, :threadId)

        evaluated = send_dap_request 'evaluate', expression: 'x + 1', context: 'repl'
        assert_equal '43', evaluated.dig(:body, :result)
        assert_equal true, send_dap_request('stackTrace', threadId: main, levels: 1).fetch(:success)

        req_terminate_debuggee
      end
    end
  end

  class DAPAttachToStoppedWorkerTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| worker = Thread.new do
       2|   Thread.current.name = 'dap-worker'
       3|   binding.b
       4|   :done
       5| end
       6| worker.join
    RUBY

    def test_initial_stop_reports_the_stopped_thread
      run_protocol_scenario PROGRAM, cdp: false do
        stopped = find_response :event, 'stopped', 'V<D'
        threads = send_dap_request('threads').dig(:body, :threads)
        worker = threads.find { |thread| thread.fetch(:name).end_with?(' dap-worker') }
        assert_not_nil worker, threads.inspect
        assert_equal worker.fetch(:id), stopped.dig(:body, :threadId)

        req_terminate_debuggee
      end
    end

    private

    # Run without the initial stop on the main thread, so the worker is stopped when the client attaches.
    def setup_unix_domain_socket_remote_debuggee
      sock_path = DEBUGGER__.create_unix_domain_socket_name + "-#{$ruby_debug_test_num += 1}"
      remote_info = setup_remote_debuggee("#{RDBG_EXECUTABLE} -O --nonstop --sock-path=#{sock_path} #{temp_file_path}")
      remote_info.sock_path = sock_path
      remote_info
    end
  end
end

