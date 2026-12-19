require_relative '../support/console_test_case'

module DEBUGGER__
  module BusyWorkerHelper
    # At a stop, a busy thread comes under control at its next line event, once it gets the GVL.
    # The stop leaves the debuggee's other threads blocked, so the worker runs while the test waits.
    def wait_for_the_busy_worker
      @scenario.push(Proc.new { sleep 0.5 })
    end
  end

  class ThreadControlTest < ConsoleTestCase
    def program
      <<~RUBY
       1| def foo
       2|   Thread.new { sleep 5 }
       3| end
       4|
       5| 5.times do
       6|   foo
       7|   binding.b(do: "1 == 2") # eval Ruby code in debugger
       8| end
      RUBY
    end

    def test_debugger_isnt_hung_by_new_threads
      debug_code(program) do
        type "c"
      end
    end

    def test_thread_with_a_non_number_is_unknown
      debug_code(program) do
        type "th abc1"
        assert_line_text(/unknown thread command: abc1/)
        type "kill!"
      end
    end
  end

  class ThreadsStopAtSameBreakpointTest < ConsoleTestCase
    def program
      <<~PROGRAM
       1| def work(i)
       2|   i
       3| end
       4|
       5| workers = 2.times.map do |i|
       6|   Thread.new { 3.times { work(i) } }
       7| end
       8| workers.each(&:join)
      PROGRAM
    end

    def test_each_stop_is_served_one_at_a_time
      debug_code(program) do
        type 'b 2'
        type 'c'
        6.times do
          assert_line_num 2
          # A query, not an evaluation: a stop during an evaluation is served in it.
          type 'info'
          assert_line_text(/\bi = [01]\b/)
          type 'c'
        end
      end
    end
  end

  class ThreadSwitchTest < ConsoleTestCase
    include BusyWorkerHelper

    def program
      <<~RUBY
       1| worker = Thread.new do
       2|   n = 0
       3|   loop { n += 1 }
       4| end
       5| sleep 0.1
       6| binding.b
       7| binding.b
       8| worker.kill
      RUBY
    end

    def test_continue_after_switching_resumes_the_stopped_thread
      debug_code(program) do
        type 'c'
        assert_line_num 6
        wait_for_the_busy_worker
        type 'thread 1'
        assert_line_text(/--> #1 /)
        type 'thread'
        assert_line_text(/#0 .*:6:in/)
        assert_no_line_text(/not under control/)
        type 'c'
        assert_line_num 7
        type 'c'
      end
    end
  end

  class ThreadSwitchEvaluationTest < ConsoleTestCase
    include BusyWorkerHelper

    def program
      <<~RUBY
       1| $n = 0
       2| worker = Thread.new do
       3|   loop { $n += 1 }
       4| end
       5| sleep 0.1
       6| binding.b
       7| m = $n
       8| 500.times { break if $n > m; sleep 0.01 }
       9| binding.b
      10| worker.kill
      RUBY
    end

    # The evaluation compiles code, which the thread reports from within its stop.
    def test_continue_after_evaluating_on_another_thread_resumes_it
      debug_code(program) do
        type 'c'
        assert_line_num 6
        wait_for_the_busy_worker
        type 'thread 1'
        assert_line_text(/--> #1 /)
        type 'p $n.class'
        assert_line_text(/=> Integer/)
        type 'thread 0'
        type 'c'
        assert_line_num 9
        type 'p $n > m'
        assert_line_text(/=> true/)
        type 'c'
      end
    end
  end

  class ThreadSwitchNestedStopTest < ConsoleTestCase
    include BusyWorkerHelper

    def program
      <<~RUBY
       1| def ping
       2|   :pong
       3| end
       4| worker = Thread.new do
       5|   n = 0
       6|   loop { n += 1 }
       7| end
       8| sleep 0.1
       9| binding.b
      10| binding.b
      11| worker.kill
      RUBY
    end

    def test_a_stop_in_an_evaluation_on_the_selected_thread_is_served
      # The main thread stops at binding.b in a TracePoint event; its nested stop needs another one in it.
      omit 'needs TracePoint.allow_reentry' unless TracePoint.respond_to? :allow_reentry

      debug_code(program) do
        type 'c'
        assert_line_num 9
        wait_for_the_busy_worker
        type 'b 2'
        type 'thread 1'
        assert_line_text(/--> #1 /)
        type 'p ping'
        assert_line_num 2
        type 'c'
        assert_line_text(/=> :pong/)
        type 'c'
        assert_line_num 10
        type 'c'
      end
    end
  end

  class ThreadSwitchToDeferredStopTest < ConsoleTestCase
    def program
      <<~RUBY
       1| q = Queue.new
       2| worker = Thread.new do
       3|   q.pop
       4|   n = 4
       5|   n
       6| end
       7| waker = Object.new
       8| waker.define_singleton_method(:inspect) { q << 1; sleep 0.5; 'waker' }
       9| binding.b
      10| worker.join
      RUBY
    end

    def test_a_stop_not_served_yet_is_served_after_continue
      debug_code(program) do
        type 'b 4'
        type 'c'
        assert_line_num 9
        # The worker stops while `info` shows waker; `info` is no evaluation, so the stop waits until this one ends.
        type 'info'
        assert_line_text(/waker = waker/)
        type 'thread 1'
        assert_line_text(/is not controllable yet/)
        type 'c'
        assert_line_num 4
        type 'p Thread.current == Thread.main'
        assert_line_text(/=> false/)
        type 'c'
      end
    end

    # The worker ends before its deferred stop is served: no prompt is given for it.
    def test_a_deferred_stop_of_a_thread_that_ended_is_dropped
      debug_code(program) do
        type 'b 4'
        type 'c'
        assert_line_num 9
        type 'info'
        assert_line_text(/waker = waker/)
        type 'p worker.kill.class'
        assert_line_text(/=> Thread/)
        type 'c'
      end
    end
  end

  class InspectionWaitingForADeferredStopTest < ConsoleTestCase
    def program
      <<~RUBY
       1| Thread.new { loop { sleep 0.1 } }
       2| $m = Mutex.new
       3| q = Queue.new
       4| worker = Thread.new do
       5|   q.pop
       6|   $m.synchronize do
       7|     a = 1
       8|     a
       9|   end
      10| end
      11| waker = Object.new
      12| waker.define_singleton_method(:inspect) { q << 1; sleep 0.3; 'waker' }
      13| locky = Object.new
      14| locky.define_singleton_method(:inspect) { $m.synchronize { 'locky' } }
      15| binding.b
      16| worker.join
      RUBY
    end

    # The worker stops holding the lock that `info` waits for; its stop cannot wait until `info` ends.
    def test_the_stop_is_served_when_the_inspection_waits
      omit 'needs Queue#pop(timeout:)' unless Thread::Queue.instance_method(:pop).parameters.any?{|_, n| n == :timeout}

      debug_code(program) do
        type 'b 7'
        type 'c'
        assert_line_num 15
        type 'info'
        assert_line_text(/the stop of another thread is served now/)
        assert_line_num 7
        type 'c'
        assert_line_text(/locky = locky/)
        type 'c'
      end
    end
  end

  class ThreadEndWithAKeptReplyTest < ConsoleTestCase
    include BusyWorkerHelper

    def program
      <<~RUBY
       1| def work
       2|   a = 1
       3|   a
       4| end
       5| $worker = Thread.new { n = 0; loop { n += 1 } }
       6| sleep 0.1
       7| binding.b
       8| $worker.kill
      RUBY
    end

    # The worker's reply comes while a stop is nested above; the worker ends before that stop ends.
    def test_a_kept_reply_of_a_thread_that_ended
      debug_code(program) do
        type 'b 2'
        type 'c'
        assert_line_num 7
        wait_for_the_busy_worker
        type 'thread 1'
        assert_line_text(/--> #1/)
        type 'p (Thread.new { work }; sleep 0.5; :reply)'
        assert_line_num 2
        @scenario.push(Proc.new { sleep 1 })
        type 'p $worker.kill.class'
        assert_line_text(/=> Thread/)
        type 'c'
        assert_line_text(/=> :reply/)
        assert_line_text(/dead> ended\./)
        type 'p Thread.current == Thread.main'
        assert_line_text(/=> true/)
        type 'c'
      end
    end
  end

  class ThreadEndInCommandTest < ConsoleTestCase
    include BusyWorkerHelper
    def program
      <<~RUBY
       1| worker = Thread.new { n = 0; loop { n += 1 } }
       2| sleep 0.1
       3| binding.b
       4| worker.kill
      RUBY
    end

    # The session must not wait for a reply from a thread that ended.
    def test_a_thread_ending_in_an_evaluation
      debug_code(program) do
        type 'c'
        assert_line_num 3
        wait_for_the_busy_worker
        type 'thread 1'
        assert_line_text(/--> #1/)
        type 'p Thread.current.kill'
        assert_line_text(/ended before it replied/)
        type 'p 1+1'
        assert_line_text(/=> 2/)
        type 'c'
      end
    end
  end

  class ThreadEndAtItsStopTest < ConsoleTestCase
    def program
      <<~RUBY
       1| worker = Thread.new do
       2|   a = 1
       3| end
       4| worker.join
       5| b = 2
       6| b
      RUBY
    end

    # The stop of a thread that ended ends too: the threads run again.
    def test_a_thread_ending_at_its_stop
      debug_code(program) do
        type 'b 2'
        type 'b 6'
        type 'c'
        assert_line_num 2
        type 'p Thread.current.kill'
        assert_line_text(/ended before it replied/)
        assert_line_num 6
        type 'c'
      end
    end

    # The selected thread ends while the prompt waits: its stop ends, and the command typed is not run.
    def test_a_thread_ending_at_a_prompt
      debug_code(program) do
        type 'b 2'
        type 'b 6'
        type 'c'
        assert_line_num 2
        # The killer sleeps before the evaluation ends; its line has no line event after the sleep, which the stopper would pause.
        type 'p (Thread.new(Thread.current) { |w| sleep 0.5; w.kill }; sleep 0.1; :killer)'
        assert_line_text(/=> :killer/)
        @scenario.push(Proc.new { sleep 1 })
        type 'p :not_run'
        assert_line_text(/dead> ended\./)
        assert_line_text('The stop has ended: `p :not_run` is not run.')
        assert_line_num 6
        type 'c'
      end
    end
  end

  class StopInEvaluationTest < ConsoleTestCase
    def program
      <<~RUBY
       1| def work
       2|   :worked
       3| end
       4| binding.b(pre: 'p Thread.new { work }.value')
       5| :main
      RUBY
    end

    # The evaluation waits for the worker, so the worker's stop cannot wait until the evaluation ends.
    def test_a_stop_during_an_evaluation_is_served_in_it
      debug_code(program) do
        type 'b 2'
        type 'c'
        assert_line_num 2
        type 'p Thread.current == Thread.main'
        assert_line_text(/=> false/)
        type 'c'
        assert_line_text(/=> :worked/)
        type 'c'
      end
    end

    # An evaluation in the nested stop stops the other threads when it returns; continuing must run them again.
    def test_continue_after_an_evaluation_in_a_nested_stop
      debug_code(<<~RUBY) do
         1| def work
         2|   a = 2
         3|   a += 1
         4|   a
         5| end
         6| binding.b(pre: 'p Thread.new { work }.value')
         7| :main
      RUBY
        type 'b 2'
        type 'c'
        assert_line_num 2
        type 'p a'
        assert_line_text(/=> nil/)
        type 'c'
        assert_line_text(/=> 3/)
        assert_line_num 6
        type 'c'
      end
    end

    # A breakpoint without commands stops the worker; the rest of the enclosing stop's commands run after it.
    def test_the_enclosing_stops_commands_run_after_a_plain_nested_stop
      debug_code(<<~RUBY) do
         1| def work
         2|   marker = :worker
         3|   marker
         4| end
         5| main_marker = :main
         6| binding.b(pre: 'p Thread.new { work }.value ;; p defined?(main_marker)')
         7| :main
      RUBY
        type 'b 2'
        type 'c'
        assert_line_num 2
        type 'p Thread.current == Thread.main'
        assert_line_text(/=> false/)
        type 'c'
        assert_line_text(/=> :worker/)
        assert_line_text(/=> "local-variable"/)
        assert_line_num 6
        type 'c'
      end
    end

    # The evaluating thread compiles code (eval) while the worker's preset command runs in its nested stop.
    def test_a_load_by_the_evaluating_thread_does_not_take_the_nested_stop
      debug_code(<<~RUBY) do
         1| $go = Queue.new
         2| def slow
         3|   $go << 1
         4|   sleep 0.3
         5|   eval("1")
         6|   :slow
         7| end
         8| def bfoo
         9|   x = 1
        10|   x + 1
        11| end
        12| t = Thread.new { Thread.current.name = "B"; $go.pop; bfoo }
        13| a = 1
        14| a = 2
        15| p t.value
      RUBY
        type 'b 14'
        type 'b 9 pre: p sleep(0.6)'
        type 'c'
        assert_line_num 14
        type 'p slow'
        assert_line_num 9
        type 'p [:where, Thread.current.name, __method__]'
        assert_line_text(/\[:where, "B", :bfoo\]/)
        type 'c'
        assert_line_text(/=> :slow/)
        type 'p [:where2, Thread.current.name]'
        assert_line_text(/\[:where2, nil\]/)
        type 'c'
      end
    end
  end

  class ThreadSwitchToEnclosingStopTest < ConsoleTestCase
    def program
      <<~RUBY
       1| def work
       2|   Thread.new do
       3|     a = 1
       4|     a
       5|   end
       6|   sleep 0.3
       7|   :work_done
       8| end
       9| x = 1
      10| x
      RUBY
    end

    # The evaluation of main's stop ends while the worker's stop nested in it is served.
    def stop_in_the_evaluation_and_switch_to_main
      type 'b 3'
      type 'b 9'
      type 'c'
      assert_line_num 9
      type 'p work'
      assert_line_num 3
      @scenario.push(Proc.new { sleep 1 })
      type 'thread 0'
      assert_line_text(/--> #0 /)
    end

    def test_continue_leaves_only_the_nested_stop
      debug_code(program) do
        stop_in_the_evaluation_and_switch_to_main
        type 'c'
        assert_line_text(/=> :work_done/)
        type 'info'
        assert_line_text(/x = nil/)
        type 'c'
      end
    end

    def test_a_step_is_not_taken_by_the_enclosing_stop
      debug_code(program) do
        stop_in_the_evaluation_and_switch_to_main
        type 'n'
        assert_line_text(/The selected thread stays at its enclosing stop; the step was not taken\./)
        assert_line_text(/=> :work_done/)
        type 'n'
        assert_line_num 10
        type 'c'
      end
    end
  end
end
