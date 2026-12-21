# frozen_string_literal: true

require_relative '../support/console_test_case'
require 'socket'

# A remote debuggee: not on ruby/ruby's CI, as ConsoleTestCase::NO_REMOTE.
return if ENV['GITHUB_REPOSITORY'] == 'ruby/ruby'

module DEBUGGER__
  class CookieTest < ConsoleTestCase
    COOKIE = 'secret'

    def setup
      super
      write_temp_file "a = 1\n"
      @remote_info = setup_remote_debuggee("#{RDBG_EXECUTABLE} -O --port=0 --cookie=#{COOKIE} -- #{temp_file_path}")
      @port = @remote_info.debuggee_backlog.join[/Debugger can attach via TCP\/IP \(.+:(\d+)\)/, 1]&.to_i
      raise "can not find TCP/IP port: #{@remote_info.debuggee_backlog.inspect}" unless @port
    end

    def teardown
      if @remote_info
        # Not TestInfo.new(remote_info: ...): before Ruby 3.2 that sets the first member.
        info = TestInfo.new
        info.remote_info = @remote_info
        kill_remote_debuggee info, force: true
      end
      super
    end

    # Returns everything the server sent until it closed the connection.
    def connect greeting
      Timeout.timeout(TIMEOUT_SEC) do
        Socket.tcp('127.0.0.1', @port) do |sock|
          sock.write greeting
          sock.read
        end
      end
    end

    def assert_rejected greeting, error
      received = connect greeting
      assert_not_match(/^input /, received)
      Timeout.timeout(TIMEOUT_SEC) do
        sleep 0.01 until @remote_info.debuggee_backlog.join.include?(error)
      end
    end

    def dap_message obj
      body = JSON.dump(obj)
      "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    end

    def test_wrong_cookie_is_rejected
      assert_rejected "version: #{VERSION} width: 80 cookie: wrong nonstop: false\n",
                      'GreetingError: Cookie mismatch ("wrong" was sent)'
    end

    def test_no_cookie_sentinel_is_rejected
      assert_rejected "version: #{VERSION} width: 80 cookie: - nonstop: false\n",
                      'GreetingError: Cookie mismatch ("-" was sent)'
    end

    def test_omitted_cookie_is_rejected
      assert_rejected "version: #{VERSION} width: 80 nonstop: false\n",
                      'GreetingError: Cookie mismatch (nil was sent)'
    end

    def test_dap_is_rejected
      assert_rejected dap_message(seq: 1, type: 'request', command: 'initialize', arguments: {}),
                      'GreetingError: DAP connection is not allowed because a cookie is configured'
    end

    def test_cdp_is_rejected
      assert_rejected "GET /json HTTP/1.1\r\n\r\n",
                      'GreetingError: CDP connection is not allowed because a cookie is configured'
    end

    def test_correct_cookie_is_accepted
      line = Timeout.timeout(TIMEOUT_SEC) do
        Socket.tcp('127.0.0.1', @port) do |sock|
          sock.puts "version: #{VERSION} width: 80 cookie: #{COOKIE} nonstop: false"
          while l = sock.gets
            break l if l.start_with?('input ')
          end
        end
      end
      assert_match(/^input \d+/, line)
    end
  end

  # The greeting carries the cookie as a word, compared byte for byte.
  class CookieValueTest < Test::Unit::TestCase
    def test_a_word_is_a_cookie
      ['Secret_123', '123e4567-e89b-12d3-a456-426614174000', 'YWJj+/8=', '!~'].each do |cookie|
        assert_equal cookie, Config.parse_config_value(:cookie, cookie)
        assert_equal cookie, Config.parse_argv(["--cookie=#{cookie}", 'a.rb'])[0][:cookie]
      end
    end

    def test_other_cookies_are_errors
      ['', 'a b', "a\tb", "a\nb", 'クッキー', "caf\xE9".b, '-'].each do |cookie|
        assert_raise_message(/Invalid cookie/, cookie.inspect) { Config.parse_config_value(:cookie, cookie) }
        assert_raise(OptionParser::InvalidArgument, cookie.inspect) { Config.parse_argv(["--cookie=#{cookie}", 'a.rb']) }
      end
    end
  end
end
