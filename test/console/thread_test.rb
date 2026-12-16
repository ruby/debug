require_relative '../support/console_test_case'

module DEBUGGER__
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
          type 'p [:i, i]'
          assert_line_text(/\[:i, [01]\]/)
          type 'c'
        end
      end
    end
  end

  class ThreadSwitchTest < ConsoleTestCase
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

  class ThreadSwitchNestedStopTest < ConsoleTestCase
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
      debug_code(program) do
        type 'c'
        assert_line_num 9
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
       7| sleep 0.1
       8| binding.b
       9| worker.join
      RUBY
    end

    def test_a_stop_not_served_yet_is_served_after_continue
      debug_code(program) do
        type 'b 4'
        type 'c'
        assert_line_num 8
        # The worker stops during the evaluation; its stop waits until this one ends.
        type 'p q << 1; sleep 0.5; :pushed'
        assert_line_text(/=> :pushed/)
        type 'thread 1'
        assert_line_text(/is not controllable yet/)
        type 'c'
        assert_line_num 4
        type 'p Thread.current == Thread.main'
        assert_line_text(/=> false/)
        type 'c'
      end
    end
  end
end
