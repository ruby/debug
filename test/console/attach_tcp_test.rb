# frozen_string_literal: true

require_relative '../support/console_test_case'
require 'socket'

# A remote debuggee: not on ruby/ruby's CI, as ConsoleTestCase::NO_REMOTE.
return if ENV['GITHUB_REPOSITORY'] == 'ruby/ruby'

module DEBUGGER__
  class AttachTCPTest < ConsoleTestCase
    def setup
      super
      write_temp_file "a = 1\nb = 2\n"
      @remote_info = setup_remote_debuggee("#{RDBG_EXECUTABLE} -O --port=0 -- #{temp_file_path}")
      @port = @remote_info.debuggee_backlog.join[/Debugger can attach via TCP\/IP \(127\.0\.0\.1:(\d+)\)/, 1]&.to_i
      raise "can not find TCP/IP port: #{@remote_info.debuggee_backlog.inspect}" unless @port
    end

    def teardown
      @decoy_thread&.kill&.join
      @decoy&.close
      if @remote_info
        # Not TestInfo.new(remote_info: ...): before Ruby 3.2 that sets the first member.
        info = TestInfo.new
        info.remote_info = @remote_info
        kill_remote_debuggee info, force: true
      end
      super
    end

    # Another program on the same port of ::1, which drops what connects to it.
    def open_decoy_on_ipv6_loopback
      @decoy = Socket.new(:INET6, :STREAM)
      @decoy.setsockopt(:IPV6, :V6ONLY, 1)
      @decoy.bind(Addrinfo.tcp('::1', @port))
      @decoy.listen(1)
      @decoy_thread = Thread.new{ loop{ @decoy.accept.first.close } }
    rescue SystemCallError => e
      omit "no IPv6 loopback: #{e.message}"
    end

    def test_attach_with_a_port_connects_to_the_debuggee_host
      open_decoy_on_ipv6_loopback
      env = {'RUBY_DEBUG_COMMANDS' => 'p :attached;; c', 'RUBY_DEBUG_TEST_UI' => nil, 'RUBY_DEBUG_HOST' => nil}
      out = Timeout.timeout(TIMEOUT_SEC) do
        IO.popen(env, "#{RDBG_EXECUTABLE} -A #{@port}", 'r+', err: [:child, :out]) do |io|
          io.close_write
          io.read
        end
      end
      # The debuggee colors the result.
      assert_match(/=> :attached/, out.gsub(/\e\[[\d;]*m/, ''))
    end
  end
end
