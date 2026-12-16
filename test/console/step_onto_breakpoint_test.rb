# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  #
  # A step (next, step, finish) is given up when it reaches a line breakpoint,
  # because the breakpoint is expected to stop there instead. It must not be
  # given up for a breakpoint that does not stop on that event.
  #
  class StepOntoBreakpointTest < ConsoleTestCase
    def program
      <<~RUBY
         1| def calc(x)
         2|   a = x + 1
         3|   b = a + 1
         4|   c = b + 1
         5|   c
         6| end
         7|
         8| def run
         9|   calc(1)
        10|   calc(2)
        11| end
        12|
        13| run
      RUBY
    end

    def test_next_onto_a_breakpoint_whose_condition_is_false
      debug_code program do
        type 'b 4 if: false'
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 'n'
        assert_line_num 4
        type 'n'
        assert_line_num 5
        type 'kill!'
      end
    end

    def test_step_onto_a_breakpoint_whose_condition_is_false
      debug_code program do
        type 'b 4 if: false'
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 's'
        assert_line_num 4
        type 'kill!'
      end
    end

    def test_next_over_a_call_with_a_breakpoint_whose_condition_is_false
      debug_code program do
        type 'b 3 if: false'
        type 'b 9'
        type 'c'
        assert_line_num 9
        type 'n'
        assert_line_num 10
        type 'kill!'
      end
    end

    def test_finish_past_a_breakpoint_whose_condition_is_false
      debug_code program do
        type 'b 4 if: false'
        type 'b 2'
        type 'c'
        assert_line_num 2
        type 'fin'
        assert_line_num 6
        type 'kill!'
      end
    end

    def test_next_onto_a_breakpoint_whose_condition_is_true_stops_once
      debug_code program do
        type 'b 4 if: x == 1'
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 'n'
        assert_line_text(/Stop by #0  BP - Line  .*:4 \(line\) if: x == 1/)
        assert_line_num 4
        type 'n'
        assert_line_num 5
        type 'kill!'
      end
    end

    def test_condition_is_evaluated_once_when_a_step_reaches_the_breakpoint
      debug_code program do
        type 'b 4 if: ($hits = ($hits || 0) + 1) == 1'
        type 'b 3'
        type 'c'
        assert_line_num 3
        type 'n'
        assert_line_text(/Stop by #0  BP - Line/)
        assert_line_num 4
        type 'p $hits'
        assert_line_text(/=> 1/)
        type 'kill!'
      end
    end
  end

  class StepOntoBreakpointInAnotherISeqTest < ConsoleTestCase
    def program
      <<~RUBY
         1| def yield_it
         2|   yield
         3| end
         4|
         5| yield_it { :in_block }
         6| :done
      RUBY
    end

    # The breakpoint on line 5 is hooked on the ISeq of the script, and the
    # hook also fires in the block on that line. A step into the block stops
    # there by the breakpoint, evaluating the condition once.
    def test_step_into_a_block_on_a_line_whose_breakpoint_is_outside_it
      debug_code program do
        type 'b 5 if: ($hits = ($hits || 0) + 1) > 1'
        type 'b 2'
        type 'c'
        assert_line_num 2
        type 's'
        assert_line_num 5
        assert_line_text(/Stop by #0  BP - Line/)
        type 'p $hits'
        assert_line_text(/=> 2/)
        type 'kill!'
      end
    end

    def test_step_into_a_block_on_a_line_with_a_breakpoint_stops_once
      debug_code program do
        type 'b 5'
        type 'b 2'
        type 'c'
        assert_line_num 5
        type 'c'
        assert_line_num 2
        type 's'
        assert_line_num 5
        assert_line_text(/Stop by #0  BP - Line/)
        type 'c'
      end
    end
  end

  class StepOntoBreakpointForAnotherEventTest < ConsoleTestCase
    def program
      <<~RUBY
         1| a = 1
         2| def foo
         3|   :foo
         4| end
         5| foo
      RUBY
    end

    # The breakpoint on a "def" line stops at the call of the method, not at
    # the line event that defines it.
    def test_next_onto_a_def_line_with_a_breakpoint
      debug_code program do
        type 'b 2'
        type 'n'
        assert_line_num 2
        type 'n'
        assert_line_num 5
        type 'kill!'
      end
    end
  end
end
