# frozen_string_literal: true

require_relative '../support/protocol_test_case'

module DEBUGGER__
  class DAPLoadedSourcesTest < ProtocolTestCase
    def program(path)
      <<~RUBY
        1| require_relative #{path.dump}
        2| a = 1
      RUBY
    end

    def extra_file
      <<~RUBY
        module Lib
        end
      RUBY
    end

    def test_loaded_sources
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          req_add_breakpoint 2
          req_continue
          assert_line_num 2

          sources = send_dap_request('loadedSources').dig(:body, :sources)
          paths = sources.map { |source| File.realpath(source.fetch(:path)) }
          assert_include paths, File.realpath(temp_file_path)
          assert_include paths, File.realpath(extra.path)
          assert_equal paths.uniq, paths

          debugger_lib = File.realpath(File.expand_path('../../lib/debug', __dir__))
          assert_empty paths.grep(/\A#{Regexp.escape(debugger_lib)}\//)

          source = sources.find { |s| File.realpath(s.fetch(:path)) == File.realpath(extra.path) }
          assert_equal File.basename(extra.path), source.fetch(:name)

          req_terminate_debuggee
        end
      end
    end

    def test_capability_is_advertised
      with_extra_tempfile do |extra|
        run_protocol_scenario program(extra.path), cdp: false do
          response = find_response :command, 'initialize', 'V<D'
          assert_equal true, response.dig(:body, :supportsLoadedSourcesRequest)
          req_terminate_debuggee
        end
      end
    end
  end
end
