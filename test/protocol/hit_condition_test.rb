# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPHitConditionTest < ProtocolTestCase
    PROGRAM = <<~RUBY
       1| def work(i)
       2|   i
       3| end
       4|
       5| 6.times { |i| work(i) }
       6| a = 1
    RUBY

    def test_nth_hit
      check_line_breakpoint({hitCondition: '3'}, stops: [2])
    end

    def test_every_nth_hit
      check_line_breakpoint({hitCondition: '% 2'}, stops: [1, 3, 5])
    end

    def test_hits_after_n
      check_line_breakpoint({hitCondition: '>4'}, stops: [4, 5])
    end

    def test_hits_counted_when_the_condition_holds
      check_line_breakpoint({condition: 'i.odd?', hitCondition: '== 2'}, stops: [3])
    end

    def test_function_breakpoint_with_hit_condition
      run_protocol_scenario PROGRAM, cdp: false do
        bp, = send_dap_request('setFunctionBreakpoints', breakpoints: [{name: 'Object#work', hitCondition: '>= 5'}]).dig(:body, :breakpoints)
        assert_match(/not defined yet/, bp.fetch(:message)) # `def work` has not run at line 1
        set_line_breakpoints({line: 6})

        [4, 5].each do |i|
          assert_stop req_continue, line: 2, ids: [bp.fetch(:id)], i: i
        end
        req_continue
        assert_line_num 6

        req_terminate_debuggee
      end
    end

    def test_invalid_hit_conditions_are_rejected
      run_protocol_scenario PROGRAM, cdp: false do
        results = set_line_breakpoints({line: 2, hitCondition: '>= x'}, {line: 2, hitCondition: '% 0'}, {line: 6, hitCondition: ' '})
        invalid1, invalid2, blank = results
        [invalid1, invalid2].each do |bp|
          assert_equal false, bp.fetch(:verified)
          assert_match(/is not a hit condition/, bp.fetch(:message))
        end
        assert_equal true, blank.fetch(:verified)

        functions = send_dap_request('setFunctionBreakpoints', breakpoints: [{name: 'Object#work', hitCondition: 'twice'}]).dig(:body, :breakpoints)
        assert_match(/is not a hit condition/, functions.first.fetch(:message))

        req_continue
        assert_line_num 6

        req_terminate_debuggee
      end
    end

    def test_capability_is_advertised
      run_protocol_scenario PROGRAM, cdp: false do
        response = find_response :command, 'initialize', 'V<D'
        assert_equal true, response.dig(:body, :supportsHitConditionalBreakpoints)
        req_terminate_debuggee
      end
    end

    private

    def check_line_breakpoint(spec, stops:)
      run_protocol_scenario PROGRAM, cdp: false do
        bp, = set_line_breakpoints({line: 2, **spec}, {line: 6})
        assert_equal true, bp.fetch(:verified), bp.inspect

        stops.each do |i|
          assert_stop req_continue, line: 2, ids: [bp.fetch(:id)], i: i
        end
        req_continue
        assert_line_num 6

        req_terminate_debuggee
      end
    end

    def set_line_breakpoints(*breakpoints)
      response = send_dap_request 'setBreakpoints', source: {path: temp_file_path}, breakpoints: breakpoints
      response.dig(:body, :breakpoints)
    end

    def assert_stop(stop, line:, ids:, i:)
      assert_equal 'breakpoint', stop.dig(:body, :reason)
      assert_equal ids, stop.dig(:body, :hitBreakpointIds)
      assert_line_num line
      assert_eval_result 'watch', 'i', {type: 'Integer', value: i.to_s}, 0
    end
  end
end
