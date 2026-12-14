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
end
