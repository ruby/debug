# frozen_string_literal: true

require_relative '../support/test_case'
require 'socket'

# The debuggee's candidates come from repl_type_completor or irb's completor, which the gems of
# ruby/ruby may change: do not let them fail ruby/ruby's CI.
return if ENV['GITHUB_REPOSITORY'] == 'ruby/ruby'

module DEBUGGER__
  # The completion messages of the console protocol, as `rdbg -A` sends them, on a debuggee's socket.
  class RemoteCompletionTest < TestCase
    def connect program, nonstop: false
      write_temp_file(program)
      @remote_info = setup_unix_domain_socket_remote_debuggee
      @sock = Socket.unix(@remote_info.sock_path)
      @sock.puts "version: #{VERSION} width: 80 cookie: - nonstop: #{nonstop}"
      @debuggee_pid = read_until(/\Aout DEBUGGER \(client\): Connected\. PID:(\d+)/)[1]
    end

    def read_until pattern
      seen = []
      Timeout.timeout(TEST_TIMEOUT_SEC) do
        while (line = @sock.gets)
          seen << line.chomp
          m = pattern.match(line.chomp) and return m
        end
      end
      flunk "the connection ended before #{pattern.inspect}: #{seen.inspect}"
    rescue Timeout::Error
      flunk "no #{pattern.inspect} in #{TEST_TIMEOUT_SEC} seconds: #{seen.inspect}"
    end

    def teardown
      @sock&.close
      if r = @remote_info
        kill_safely r.pid, force: true
        r.reader_thread.kill
        r.r.close
        r.w.close
      end
      super
    end

    def test_candidates_at_a_stop
      connect "foo_total = 6\nfoo_total += 1\n"
      pid = read_until(/\Ainput (\d+)/)[1]

      @sock.puts "command #{pid} 80 n" # foo_total is 6 at line 2
      pid = read_until(/\Ainput (\d+)/)[1]

      @sock.puts "complete #{pid} 7 4 x = [1,\\nfoo_"
      words = read_until(/\Acompletion #{pid} 7(?: (.*))?\z/)[1].to_s.split(' ')
      assert_include words, 'foo_total'

      # The prompt still waits for its command.
      @sock.puts "command #{pid} 80 p foo_total"
      read_until(/\Aout => .*6/)
    end

    # The lines are UTF-8: a candidate, the word to complete and an evaluated string.
    def test_non_ascii_candidates_and_strings
      connect "foo_変数 = 6\nfoo_long = 7\nfoo_long += 1\n"
      pid = read_until(/\Ainput (\d+)/)[1]
      @sock.puts "command #{pid} 80 n"
      pid = read_until(/\Ainput (\d+)/)[1]
      @sock.puts "command #{pid} 80 n"
      pid = read_until(/\Ainput (\d+)/)[1]

      @sock.puts "complete #{pid} 7 4 foo_"
      words = read_until(/\Acompletion #{pid} 7(?: (.*))?\z/)[1].to_s.b.force_encoding(Encoding::UTF_8).split(' ')
      assert_include words, 'foo_変数'
      @sock.puts "complete #{pid} 8 5 foo_変"
      words = read_until(/\Acompletion #{pid} 8(?: (.*))?\z/)[1].to_s.b.force_encoding(Encoding::UTF_8).split(' ')
      assert_equal ['foo_変数'], words

      @sock.puts "command #{pid} 80 p \"変\".encoding"
      read_until(/\Aout => .*#<Encoding:UTF-8>/)
    end

    # The stopped thread is autoloading AutoFoo: another thread that reads AutoFoo waits for it.
    def test_candidates_of_a_constant_the_stopped_thread_autoloads
      Dir.mktmpdir do |dir|
        auto_foo = File.join(dir, 'auto_foo.rb')
        File.write(auto_foo, "class AutoFoo\n  def self.hello_world; end\n  debugger\nend\n")
        connect "autoload :AutoFoo, #{auto_foo.dump}\nAutoFoo.hello_world\n"
        pid = read_until(/\Ainput (\d+)/)[1]
        @sock.puts "command #{pid} 80 c"
        pid = read_until(/\Ainput (\d+)/)[1]

        @sock.puts "complete #{pid} 7 11 AutoFoo.hel"
        words = read_until(/\Acompletion #{pid} 7(?: (.*))?\z/)[1].to_s.split(' ')
        assert_include words, 'AutoFoo.hello_world'
      end
    end

    def test_an_empty_answer_while_the_program_runs
      connect "loop{ sleep 0.1 }\n", nonstop: true
      @sock.puts "complete #{@debuggee_pid} 7 3 foo"
      assert_equal "completion #{@debuggee_pid} 7", read_until(/\Acompletion\b.*/)[0]
    end
  end

  # The client side, on a socket pair with this test as the debuggee.
  class ClientCompletionTest < Test::Unit::TestCase
    def setup
      @client_sock, @server_sock = UNIXSocket.pair
      @client = Client.allocate
      @client.instance_variable_set(:@s, @client_sock)
      @client.instance_variable_set(:@pid, '123')
      @client.instance_variable_set(:@pending_lines, [])
      @client.instance_variable_set(:@completion_id, 0)
    end

    def teardown
      @client_sock.close
      @server_sock.close
    end

    def test_the_request_and_the_lines_read_meanwhile
      server = Thread.new do
        request = @server_sock.gets
        @server_sock.puts 'out from the debuggee'
        @server_sock.puts 'completion 123 1 foo_total foo\\sbar'
        request
      end
      assert_equal ['foo_total', 'foo bar'], @client.complete_ruby("x = [1,\n", 'foo')
      assert_equal "complete 123 1 3 x = [1,\\nfoo\n", server.value
      assert_equal ["out from the debuggee\n"], @client.instance_variable_get(:@pending_lines)
    end

    def test_an_answer_to_an_earlier_request_is_dropped
      @client.instance_variable_set(:@completion_id, 4)
      server = Thread.new do
        @server_sock.gets
        @server_sock.puts 'completion 123 4 old'
        @server_sock.puts 'completion 123 5 new'
      end
      assert_equal ['new'], @client.complete_ruby('', 'x')
      server.join
      assert_equal [], @client.instance_variable_get(:@pending_lines)
    end

    def test_the_messages_are_logged_at_the_debug_level
      level = CONFIG[:log_level]
      CONFIG[:log_level] = :DEBUG
      assert_output(nil, "DEBUGGER (DEBUG): send: \"pause\"\n") { @client.send 'pause' }
      @server_sock.puts 'completion 123 1 foo_list'
      assert_output(nil, "DEBUGGER (DEBUG): send: \"complete 123 1 4 foo_\"\nDEBUGGER (DEBUG): recv: \"completion 123 1 foo_list\\n\"\n") {
        assert_equal ['foo_list'], @client.complete_ruby('', 'foo_')
      }
      CONFIG[:log_level] = :WARN
      assert_output(nil, '') { @client.send 'pause' }
    ensure
      CONFIG[:log_level] = level
    end

    def test_candidates_are_read_as_utf8
      @server_sock.puts 'completion 123 1 foo_変数'
      words = @client.complete_ruby('', 'foo_')
      assert_equal 1, words.size
      assert_equal 'foo_変数', words.first.encode(Encoding::UTF_8)
    end

    # In the C locale the input and the environment are US-ASCII strings with the bytes as typed.
    def test_us_ascii_and_binary_lines_keep_their_bytes
      line = "command 123 80 p \"あ\""
      assert_equal line.b, Client.to_wire(line.b.force_encoding(Encoding::US_ASCII)).b
      assert_equal line.b, Client.to_wire(line.b).b
    end

    def test_a_typed_line_keeps_its_bytes
      typed = " p \"あ\"\n".b.force_encoding(Encoding::US_ASCII)
      assert_equal 'p "あ"'.b, Client.typed_command(typed).b
      assert_equal 'quit', Client.typed_command(nil)
    end

    def test_no_answer
      verbose, $VERBOSE = $VERBOSE, nil
      Client.const_set(:COMPLETION_TIMEOUT, 0.2)
      assert_equal [], @client.complete_ruby('', 'foo')
    ensure
      Client.const_set(:COMPLETION_TIMEOUT, 10)
      $VERBOSE = verbose
    end
  end
end
