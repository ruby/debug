# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPBreakpointLocationsTest < ProtocolTestCase
    def program(path)
      <<~RUBY
        1| a = 1
        2| ($extra_iseq = RubyVM::InstructionSequence.compile_file(#{path.dump})).eval
        3| Lib::Foo.new.bar(1)
        4| b = 2
      RUBY
    end

    def extra_file
      @extra_source || <<~RUBY
        module Lib
          class Foo
            def bar(x)
              y = x + 1

              # a comment
              y
            end
          end

          [1].each do |i|
            i
          end
        end
      RUBY
    end

    EXTRA_LINES = 14
    # A required file's top-level iseqs are garbage once it has run, and a GC drops them with
    # their lines' stops; the program keeps the top iseq, which keeps the whole tree alive.
    # Blank and comment lines have no event; line 1 is `module Lib` and line 11 a block's `do`.
    EXTRA_STOP_LINES = [1, 2, 3, 4, 7, 8, 9, 11, 12, 13, 14].freeze

    def test_locations_before_and_after_the_file_is_loaded
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          assert_equal EXTRA_STOP_LINES, locations(extra.path, 1, EXTRA_LINES)

          req_add_breakpoint 4
          req_continue
          assert_line_num 4

          gc_on_debuggee
          assert_equal EXTRA_STOP_LINES, locations(extra.path, 1, EXTRA_LINES)

          # A breakpoint set on one of the lines stops there; one set on another line moves.
          (1..EXTRA_LINES).each do |line|
            bp = send_dap_request('setBreakpoints', source: {path: extra.path}, breakpoints: [{line: line}]).dig(:body, :breakpoints, 0)
            assert_equal EXTRA_STOP_LINES.include?(line), bp[:verified] && bp[:line] == line, "line #{line}: #{bp.inspect}"
          end

          req_terminate_debuggee
        end
      end
    end

    # The query compiles the file; a breakpoint set afterwards must wait for the real load,
    # not take the compiled iseqs, which never run. GC is off to keep them alive.
    def test_a_breakpoint_set_after_the_query_stops_when_the_file_is_loaded
      @extra_source = "x = 1\ny = x\n"
      with_extra_tempfile do |extra|
        program = <<~RUBY
          1| a = 1
          2| load #{extra.path.dump}
          3| z = 3
        RUBY
        run_protocol_scenario program, cdp: false do
          evaluate_on_debuggee 'GC.disable'
          assert_equal [1, 2], locations(extra.path, 1, 2)

          bp = send_dap_request('setBreakpoints', source: {path: extra.path}, breakpoints: [{line: 2}]).dig(:body, :breakpoints, 0)
          assert_equal false, bp[:verified], bp.inspect

          req_continue
          frame = send_dap_request('stackTrace', threadId: 1, startFrame: 0, levels: 1).dig(:body, :stackFrames, 0)
          assert_equal [File.realpath(extra.path), 2], [frame.dig(:source, :path), frame[:line]]

          req_terminate_debuggee
        end
      end
    end

    def gc_on_debuggee
      evaluate_on_debuggee 'GC.start; nil'
    end

    def evaluate_on_debuggee expression
      frame = send_dap_request('stackTrace', threadId: 1, startFrame: 0, levels: 1).dig(:body, :stackFrames, 0, :id)
      send_dap_request 'evaluate', expression: expression, frameId: frame, context: 'repl'
    end

    def test_a_single_line_and_a_range
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          assert_equal [4], locations(extra.path, 4)
          assert_equal [], locations(extra.path, 5)
          assert_equal [4, 7], locations(extra.path, 4, 7)
          req_terminate_debuggee
        end
      end
    end

    def test_a_file_that_cannot_be_compiled_has_no_locations
      @extra_source = "def foo(\n"
      with_extra_tempfile do |broken|
        run_protocol_scenario program(broken.path).sub(/^2\|.*$/, '2| nil'), cdp: false do
          assert_equal [], locations(broken.path, 1)
          assert_equal [], locations(broken.path + '.missing', 1)
          req_terminate_debuggee
        end
      end

      @extra_source = "# coding: bogus-enc\nx = 1\n"
      with_extra_tempfile do |broken|
        run_protocol_scenario program(broken.path).sub(/^2\|.*$/, '2| nil'), cdp: false do
          assert_equal [], locations(broken.path, 1, 2)
          req_terminate_debuggee
        end
      end
    end

    # Compiled from a string, the file must still be read as ruby reads it: UTF-8 unless a magic comment says otherwise.
    def test_a_file_with_non_ascii_source_not_loaded_yet
      @extra_source = "def あいさつ(名前)\n  名前 =~ /\\p{Hiragana}/\nend\n"
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path).sub(/^2\|.*$/, '2| nil'), cdp: false do
          assert_equal [1, 2, 3], locations(extra.path, 1, 3)
          req_terminate_debuggee
        end
      end

      @extra_source = "# coding: euc-jp\ns = \"\xC6\xFC\xCB\xDC\"\nt = 1\n".b
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path).sub(/^2\|.*$/, '2| nil'), cdp: false do
          assert_equal [2, 3], locations(extra.path, 1, 3)
          req_terminate_debuggee
        end
      end
    end

    def test_invalid_arguments_are_rejected
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          res = send_custom_dap_request 'breakpointLocations', source: {path: extra.path}, line: 5, endLine: 4
          assert_equal false, res[:success]
          res = send_custom_dap_request 'breakpointLocations', source: {path: extra.path}
          assert_equal false, res[:success]
          req_terminate_debuggee
        end
      end
    end

    def test_capability_is_advertised
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          response = find_response :command, 'initialize', 'V<D'
          assert_equal true, response.dig(:body, :supportsBreakpointLocationsRequest)
          req_terminate_debuggee
        end
      end
    end

    private def locations(path, line, end_line = nil)
      args = {source: {path: path}, line: line}
      args[:endLine] = end_line if end_line
      send_dap_request('breakpointLocations', **args).dig(:body, :breakpoints).map { |bp| bp.fetch(:line) }
    end
  end
end
