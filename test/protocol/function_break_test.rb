# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  module DAPPendingFunctionBreakpointHelper
    private

    # Continues, and checks the breakpoint event sent when the method gets defined. Returns the stop.
    def continue_after_enabled(bp, line:)
      send_request 'continue', threadId: 1
      event = find_response :event, 'breakpoint', 'V<D'
      assert_equal 'changed', event.dig(:body, :reason)
      enabled = event.dig(:body, :breakpoint)
      assert_equal bp.fetch(:id), enabled.fetch(:id)
      assert_equal true, enabled.fetch(:verified)
      assert_equal line, enabled.fetch(:line)
      find_response :event, 'stopped', 'V<D'
    end
  end

  class DAPFunctionBreakpointTest < ProtocolTestCase
    include DAPPendingFunctionBreakpointHelper
    PROGRAM = <<~RUBY
       1| class Foo
       2|   def bar(n)
       3|     n * 2
       4|   end
       5|
       6|   def self.baz
       7|     :baz
       8|   end
       9| end
      10| x = 0
      11| 3.times { |i| Foo.new.bar(i) }
      12| Foo.baz
      13| a = 1
    RUBY

    def test_pending_function_breakpoint_stops_once_the_method_is_defined
      run_protocol_scenario PROGRAM, cdp: false do
        bp, = set_function_breakpoints({name: 'Foo#bar'})
        assert_equal false, bp.fetch(:verified)
        assert_match(/Foo#bar is not defined yet/, bp.fetch(:message))

        assert_stop continue_after_enabled(bp, line: 2), line: 3, ids: [bp.fetch(:id)]
        assert_eval_result 'watch', 'n', {type: 'Integer', value: '0'}, 0

        req_terminate_debuggee
      end
    end

    def test_function_breakpoints_on_defined_methods
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 10
        req_continue
        assert_line_num 10

        bar, baz = set_function_breakpoints({name: 'Foo#bar', condition: 'n == 2'}, {name: '::Foo::baz'})
        [[bar, 2], [baz, 6]].each do |bp, line|
          assert_equal true, bp.fetch(:verified), bp.inspect
          assert_equal line, bp.fetch(:line)
          assert_equal File.realpath(temp_file_path), File.realpath(bp.dig(:source, :path))
        end
        assert_not_equal bar.fetch(:id), baz.fetch(:id)

        assert_stop req_continue, line: 3, ids: [bar.fetch(:id)]
        assert_eval_result 'watch', 'n', {type: 'Integer', value: '2'}, 0
        assert_stop req_continue, line: 7, ids: [baz.fetch(:id)]

        req_terminate_debuggee
      end
    end

    def test_function_breakpoints_are_replaced
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 10
        req_continue

        set_function_breakpoints({name: 'Foo#bar'})
        set_function_breakpoints
        req_add_breakpoint 13
        req_continue
        assert_line_num 13

        req_terminate_debuggee
      end
    end

    def test_names_that_are_not_methods_are_rejected
      run_protocol_scenario PROGRAM, cdp: false do
        results = set_function_breakpoints({name: 'bar'}, {name: 'foo#bar'}, {name: 'Foo#'}, {name: 'Foo#bar; exit'}, {name: 'Foo::Bar'})
        assert_equal 5, results.size
        results.each do |bp|
          assert_equal false, bp.fetch(:verified)
          assert_match(/is not a method name/, bp.fetch(:message))
        end

        req_add_breakpoint 13
        req_continue
        assert_line_num 13

        req_terminate_debuggee
      end
    end

    # The reader thread must not call methods the program can override.
    def test_function_breakpoints_in_modules_overriding_constant_lookup
      program = <<~RUBY
         1| module A
         2|   class In; def m; :a; end; end
         3|   def self.const_defined?(*); raise 'user const_defined?'; end
         4| end
         5| module B
         6|   class In; def m; :b; end; end
         7|   def self.autoload?(*); raise 'user autoload?'; end
         8| end
         9| module C
        10|   class In; def m; :c; end; end
        11|   def self.const_get(*); raise 'user const_get'; end
        12| end
        13| x = 0
        14| [A, B, C].each { |mod| mod::In.new.m }
      RUBY
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 13
        req_continue

        bps = set_function_breakpoints({name: 'A::In#m'}, {name: 'B::In#m'}, {name: 'C::In#m'})
        [2, 6, 10].zip(bps).each do |line, bp|
          assert_equal [true, line], [bp.fetch(:verified), bp[:line]], bp.inspect
          assert_stop req_continue, line: line, ids: [bp.fetch(:id)]
        end

        req_terminate_debuggee
      end
    end

    def test_function_breakpoints_on_classes_overriding_method_lookup
      program = <<~RUBY
         1| class E
         2|   def self.method(*); raise 'user method'; end
         3|   def self.instance_method(*); raise 'user instance_method'; end
         4|   def self.s; :es; end
         5|   def m; :em; end
         6| end
         7| class F
         8|   def self.singleton_class; raise 'user singleton_class'; end
         9|   def self.s; :fs; end
        10| end
        11| x = 0
        12| [E.s, E.new.m, F.s]
      RUBY
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 11
        req_continue

        bps = set_function_breakpoints({name: 'E.s'}, {name: 'E#m'}, {name: 'F.s'})
        [4, 5, 9].zip(bps).each do |line, bp|
          assert_equal [true, line], [bp.fetch(:verified), bp[:line]], bp.inspect
          assert_stop req_continue, line: line, ids: [bp.fetch(:id)]
        end

        req_terminate_debuggee
      end
    end

    def test_console_and_dap_breakpoints_on_one_method_stop_once
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 10
        req_continue
        send_dap_request 'evaluate', expression: ',break Foo#bar', context: 'repl'
        assert_line_num 10
        bp, = set_function_breakpoints({name: 'Foo#bar'})

        3.times do |i|
          assert_stop req_continue, line: 3, ids: [bp.fetch(:id)]
          assert_eval_result 'watch', 'n', {type: 'Integer', value: i.to_s}, 0
        end

        req_terminate_debuggee
      end
    end

    # The debugger wraps such a method; the wrapper's place is not the method's.
    def test_function_breakpoints_on_a_c_method_and_an_attr_reader
      program = <<~RUBY
         1| class Foo
         2|   attr_reader :v
         3| end
         4| x = 0
         5| 'a'.upcase
         6| Foo.new.v
      RUBY
      run_protocol_scenario program, cdp: false do
        req_add_breakpoint 4
        req_continue

        up, v = set_function_breakpoints({name: 'String#upcase'}, {name: 'Foo#v'})
        assert_equal [true, nil, nil], [up.fetch(:verified), up[:source], up[:line]], up.inspect
        assert_equal [true, 2], [v.fetch(:verified), v[:line]], v.inspect
        assert_equal File.realpath(temp_file_path), File.realpath(v.dig(:source, :path))

        req_terminate_debuggee
      end
    end

    private

    def set_function_breakpoints(*breakpoints)
      response = send_dap_request 'setFunctionBreakpoints', breakpoints: breakpoints
      results = response.dig(:body, :breakpoints)
      assert_equal breakpoints.size, results.size
      results
    end

    def assert_stop(stop, line:, ids:)
      assert_dap_response :StoppedEvent, stop
      assert_equal 'breakpoint', stop.dig(:body, :reason)
      assert_equal ids, stop.dig(:body, :hitBreakpointIds)
      assert_line_num line
    end
  end

  class DAPFunctionBreakpointBeforeLoadTest < ProtocolTestCase
    include DAPPendingFunctionBreakpointHelper
    def program(path)
      <<~RUBY
        1| require_relative #{path.dump}
        2| Lib::Worker.new.run(3)
        3| a = 1
      RUBY
    end

    def extra_file
      <<~RUBY
        module Lib
          class Base
            def run(n)
              n + 1
            end
          end

          class Worker < Base
          end
        end
      RUBY
    end

    def test_breakpoint_set_before_its_file_is_loaded_takes_effect
      check_before_load 'Lib::Base#run'
    end

    # Lib::Worker is defined after Lib::Base#run, and defines no method itself.
    def test_breakpoint_on_an_inherited_method_set_before_its_file_is_loaded_takes_effect
      check_before_load 'Lib::Worker#run'
    end

    private

    def check_before_load(name)
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          response = send_dap_request 'setFunctionBreakpoints', breakpoints: [{name: name}]
          bp, = response.dig(:body, :breakpoints)
          assert_equal false, bp.fetch(:verified)

          stop = continue_after_enabled(bp, line: 3)
          assert_equal 'breakpoint', stop.dig(:body, :reason)
          assert_equal [bp.fetch(:id)], stop.dig(:body, :hitBreakpointIds)
          frames = send_dap_request('stackTrace', threadId: stop.dig(:body, :threadId)).dig(:body, :stackFrames)
          assert_equal File.realpath(extra.path), File.realpath(frames.first.dig(:source, :path))
          assert_equal 4, frames.first.fetch(:line)
          assert_eval_result 'watch', 'n', {type: 'Integer', value: '3'}, 0

          req_terminate_debuggee
        end
      end
    end
  end

  class DAPFunctionBreakpointAutoloadTest < ProtocolTestCase
    include DAPPendingFunctionBreakpointHelper
    def program(path)
      <<~RUBY
        1| autoload :LazyTarget, #{path.dump}
        2| LazyTarget.new.call
        3| a = 1
      RUBY
    end

    def extra_file
      <<~RUBY
        binding.break
        class LazyTarget
          def call
            :called
          end
        end
      RUBY
    end

    # Resolving LazyTarget would wait for the stopped thread that is autoloading it.
    def test_breakpoint_on_a_class_being_autoloaded_stays_pending
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          req_continue
          response = send_dap_request 'setFunctionBreakpoints', breakpoints: [{name: 'LazyTarget#call'}]
          bp, = response.dig(:body, :breakpoints)
          assert_equal false, bp.fetch(:verified)
          assert_match(/LazyTarget#call is not defined yet/, bp.fetch(:message))

          stop = continue_after_enabled(bp, line: 3)
          assert_equal [bp.fetch(:id)], stop.dig(:body, :hitBreakpointIds)
          req_terminate_debuggee
        end
      end
    end
  end
end
