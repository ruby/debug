# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class BreakTest1 < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| module Foo
      2|   class Bar
      3|     def self.a
      4|       "hello"
      5|     end
      6|   end
      7|   Bar.a
      8|   bar = Bar.new
      9| end
    RUBY

    def test_break_stops_at_correct_place
      run_protocol_scenario PROGRAM do
        req_add_breakpoint 5
        req_continue
        assert_line_num 5

        assert_locals_result(
          [
            { name: "%self", value: "Foo::Bar", type: "Class" },
            { name: "_return", value: "hello", type: "String" }
          ]
        )

        req_add_breakpoint 9
        req_continue
        assert_line_num 9

        assert_locals_result(
          [
            { name: "%self", value: "Foo", type: "Module" },
            { name: "bar", value: /#<Foo::Bar/, type: "Foo::Bar" }
          ]
        )
        req_terminate_debuggee
      end
    end
  end

  class OverlappingDAPLineBreakpointsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| $console_hits = $dap_hits = 0
      2| (1..7).each do |i|
      3|   before_breakpoint = i
      4|   at_breakpoint = i
      5| end
    RUBY

    def test_console_breakpoint_can_be_registered_first
      check_overlapping_breakpoints(console_first: true)
    end

    def test_dap_breakpoint_can_be_registered_first
      check_overlapping_breakpoints(console_first: false)
    end

    private

    def check_overlapping_breakpoints(console_first:)
      run_protocol_scenario PROGRAM, cdp: false do
        add_console_breakpoint if console_first
        response = send_dap_request 'setBreakpoints', source: {path: temp_file_path},
                                    breakpoints: [
                                      {line: 4, condition: '($dap_hits += 1) && i >= 3'},
                                      {line: 3, condition: 'i == 4'},
                                    ]
        shared, before = response.dig(:body, :breakpoints)
        assert_equal true, shared.fetch(:verified)
        add_console_breakpoint unless console_first

        assert_stop req_continue, line: 4, iteration: 2
        assert_stop req_continue, line: 4, iteration: 3, ids: [shared.fetch(:id)]
        assert_stop req_continue, line: 3, iteration: 4, ids: [before.fetch(:id)]
        assert_stop req_step, line: 4, iteration: 4, ids: [shared.fetch(:id)]
        assert_eval_result 'watch', '[$console_hits, $dap_hits]', {type: 'Array', value: '[4, 4]'}, 0

        send_dap_request 'setBreakpoints', source: {path: temp_file_path}, breakpoints: []
        assert_stop req_continue, line: 4, iteration: 6
        assert_eval_result 'watch', '[$console_hits, $dap_hits]', {type: 'Array', value: '[6, 4]'}, 0
        req_terminate_debuggee
      end
    end

    def add_console_breakpoint
      send_dap_request 'evaluate', expression: ',break 4 if: ($console_hits += 1) && i.even?', context: 'repl'
      assert_line_num 1
    end

    def assert_stop(stop, line:, iteration:, ids: nil)
      assert_dap_response :StoppedEvent, stop
      assert_equal 'breakpoint', stop.dig(:body, :reason)
      assert_equal ids, stop.dig(:body, :hitBreakpointIds)
      assert_line_num line
      assert_eval_result 'watch', 'i', {type: 'Integer', value: iteration.to_s}, 0
    end
  end

  class BreakTest2 < ProtocolTestCase
    def program path
      <<~RUBY
        1| require_relative "#{path}"
        2| Foo.new.bar
      RUBY
    end

    def extra_file
      <<~RUBY
        class Foo
          def bar
            puts :hoge
            a = 1
            bar2
          end

          def bar2
            b = 1
          end
        end
      RUBY
    end

    def test_break_stops_at_the_extra_file
      with_extra_tempfile do |extra_file|
        run_protocol_scenario(program(extra_file.path), cdp: false) do
          req_next
          assert_line_num 2
          req_step
          assert_line_num 3
          req_add_breakpoint 8, path: extra_file.path
          req_continue
          assert_line_num 9
          req_terminate_debuggee
        end
      end
    end
  end

  class NestedBreakTest < ProtocolTestCase
    PROGRAM = <<~RUBY
     1| def foo(x)
     2|   x
     3| end
     4|
     5| foo("foo")
    RUBY

    def test_breakpoint_can_be_triggered_inside_suspenssion
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_continue
        assert_line_num 2

        assert_locals_result(
          [
            { name: "%self", value: "main", type: "Object" },
            { name: "x", value: "foo", type: "String" },
          ]
        )

        # Only if TracePoint.allow_reentry is available, we can trigger TracePoint events
        # inside another TracePoint event, which is essential for nested breakpoints.
        if TracePoint.respond_to? :allow_reentry
          evaluate("foo('bar')")

          assert_line_num 2
          assert_locals_result(
            [
              { name: "%self", value: "main", type: "Object" },
              { name: "x", value: "bar", type: "String" },
            ]
          )
        end

        req_terminate_debuggee
      end
    end

    private

    def evaluate(expression)
      res = send_dap_request 'stackTrace',
                    threadId: 1,
                    startFrame: 0,
                    levels: 20
      f_id = res.dig(:body, :stackFrames, 0, :id)
      send_request 'evaluate', expression: expression, frameId: f_id, context: "repl"
    end
  end
end
