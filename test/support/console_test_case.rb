require_relative "test_case"

module DEBUGGER__
  class ConsoleTestCase < TestCase
    nr = ENV['RUBY_DEBUG_TEST_NO_REMOTE']
    # ruby/ruby's CI runs the local console only: a remote mode's socket can fail there for reasons of its own.
    NO_REMOTE = nr == 'true' || nr == '1' || ENV['GITHUB_REPOSITORY'] == 'ruby/ruby'

    if !NO_REMOTE
      warn "Tests on local and remote. You can disable remote tests with RUBY_DEBUG_TEST_NO_REMOTE=1."
    end

    # CIs usually doesn't allow overriding the HOME path
    # we also don't need to worry about adding or being affected by ~/.rdbgrc on CI
    # so we can just use the original home page there
    USE_TMP_HOME =
      !ENV["CI"] ||
      begin
        pwd = Dir.pwd
        ruby = ENV['RUBY'] || RbConfig.ruby
        home_cannot_change = false
        PTY.spawn({ "HOME" => pwd }, ruby, '-e', 'puts ENV["HOME"]; sleep 0.1') do |r,|
          home_cannot_change = r.gets.chomp != pwd
        end
        !home_cannot_change
      end

    class << self
      attr_reader :pty_home_dir

      def startup
        @pty_home_dir =
          if USE_TMP_HOME
            Dir.mktmpdir
          else
            Dir.home
          end
      end

      def shutdown
        if USE_TMP_HOME
          FileUtils.remove_entry @pty_home_dir
        end
      end
    end

    def pty_home_dir
      self.class.pty_home_dir
    end

    def create_message fail_msg, test_info
      debugger_msg = <<~DEBUGGER_MSG.chomp
        --------------------
        | Debugger Session |
        --------------------

        > #{test_info.backlog.join('> ')}
      DEBUGGER_MSG

      debuggee_msg =
        if test_info.mode != 'LOCAL'
          <<~DEBUGGEE_MSG.chomp
            --------------------
            | Debuggee Session |
            --------------------

            > #{test_info.remote_info.debuggee_backlog.join('> ')}
          DEBUGGEE_MSG
        end

      failure_msg = <<~FAILURE_MSG.chomp
        -------------------
        | Failure Message |
        -------------------

        #{fail_msg} on #{test_info.mode} mode
      FAILURE_MSG

      <<~MSG.chomp

        #{debugger_msg}

        #{debuggee_msg}

        #{failure_msg}
      MSG
    end

    def debug_code(program, remote: true, verbose: false, &test_steps)
      Timeout.timeout(TIMEOUT_SEC * 6) do
        prepare_test_environment(program, test_steps) do
          if remote && !NO_REMOTE && MULTITHREADED_TEST
            begin
              th = [
                (new_thread { debug_code_on_local } unless remote == :remote_only),
                new_thread { debug_code_on_unix_domain_socket },
                new_thread { debug_code_on_tcpip },
              ].compact

              th.each do |t|
                if fail_msg = t.join.value
                  # Only the first failure is reported, so show whether the other modes were stuck too.
                  fail_msg += "\n\n#{mode_progress}"
                  th.each{|t| t.raise Test::Unit::AssertionFailedError}
                  flunk fail_msg
                end
              end
            rescue Exception => e
              th.each(&:kill)
              flunk "#{e.class.name}: #{e.message}"
            ensure
              th.each {|t| t.join}
            end
          elsif remote && !NO_REMOTE
            debug_code_on_local verbose: verbose unless remote == :remote_only
            debug_code_on_unix_domain_socket
            debug_code_on_tcpip
          else
            debug_code_on_local verbose: verbose unless remote == :remote_only
          end
        end
      end
    end

    def run_test_scenario cmd, test_info, verbose: false
      timed_out = false
      PTY.spawn({ "HOME" => pty_home_dir }, cmd) do |read, write, pid|
        test_info.backlog = []
        test_info.last_backlog = []
        mark test_info, 'debugger spawned'
        begin
          Timeout.timeout(TIMEOUT_SEC) do
            while (line = read.gets)
              mark test_info, 'first output' unless first_output_sec(test_info)
              debug_print line
              test_info.backlog.push(line)
              test_info.last_backlog.push(line)

              case line.chomp
              when /INTERNAL_INFO:\s(.*)/
                # INTERNAL_INFO shouldn't be pushed into backlog and last_backlog
                test_info.backlog.pop
                test_info.last_backlog.pop

                test_info.internal_info = JSON.parse(Regexp.last_match(1))
                assertion = []
                is_ask_cmd = false

                loop do
                  assert_block(FailureMessage.new { create_message "Expected the REPL prompt to finish", test_info }) { !test_info.queue.empty? }
                  cmd = test_info.queue.pop

                  case cmd.to_s
                  when /Proc/
                    if is_ask_cmd
                      assertion.push cmd
                    else
                      cmd.call test_info
                    end
                  when /flunk_finish/
                    cmd.call test_info
                  when *ASK_CMD
                    mark test_info, "sent #{cmd}"
                    write.puts cmd
                    is_ask_cmd = true
                  else
                    break
                  end
                end

                mark test_info, "sent #{cmd}"
                write.puts(cmd)
                test_info.last_backlog.clear
              when %r{\[y/n\]}i
                assertion.each do |a|
                  a.call test_info
                end
              when test_info.prompt_pattern
                # check if the previous command breaks the debugger before continuing
                check_error(/REPL ERROR/, test_info)
              end
            end

            check_error(/DEBUGGEE Exception/, test_info)
            assert_empty_queue test_info
          end

          if r = test_info.remote_info
            assert_program_finish test_info, r.pid, :debuggee
          end

          assert_program_finish test_info, pid, :debugger
        # result of `gets` return this exception in some platform
        # https://github.com/ruby/ruby/blob/master/ext/pty/pty.c#L729-L736
        rescue Errno::EIO => e
          check_error(/DEBUGGEE Exception/, test_info)
          assert_empty_queue test_info, exception: e
          if r = test_info.remote_info
            assert_program_finish test_info, r.pid, :debuggee
          end

          assert_program_finish test_info, pid, :debugger
        # result of `gets` return this exception in some platform
        rescue Timeout::Error
          timed_out = true
          probe_debugger read, write, test_info
          mark test_info, 'timeout'
          assert_block(create_message("TIMEOUT ERROR (#{TIMEOUT_SEC} sec, #{first_output_message test_info})\n#{timeline_message test_info}", test_info)) { false }
        rescue Test::Unit::AssertionFailedError
          is_assertion_failure = true
          raise
        ensure
          kill_remote_debuggee test_info, force: is_assertion_failure
          # kill debug console process
          read.close
          write.close
          kill_safely pid, force: is_assertion_failure
        end
      end
    ensure
      unless timed_out
        mark test_info, 'ended'
        report_slow_run test_info
      end
      pp backlog: test_info.backlog if verbose
    end

    def mark test_info, label
      test_info.timeline << [Process.clock_gettime(Process::CLOCK_MONOTONIC) - test_info.started_at, label]
    end

    def timeline_message test_info
      test_info.timeline.map{|sec, label| "  %5.1f sec: %s\n" % [sec, label]}.join
    end

    # A run that passes only because of a scaled timeout leaves no failure, so it is reported here.
    def report_slow_run test_info
      sec = test_info.timeline.last.first
      return if sec <= TEST_STANDARD_TIMEOUT_SEC
      STDERR.print "SLOW (%.1f sec, limit %d sec): %s on %s mode\n%s" % [sec, TIMEOUT_SEC, name, test_info.mode, timeline_message(test_info)]
    end

    # An answer to an empty line means the debugger was waiting for a command, so the output it had sent was lost.
    def probe_debugger read, write, test_info
      write.puts
      answer = +''
      answer << read.read_nonblock(4096) while answer.size < 4096 && IO.select([read], nil, nil, 1)
      test_info.backlog.push "(the test sent an empty line after the timeout)\n", *answer.lines
      # the terminal echoes the empty line itself
      mark test_info, "probe: #{answer.lines.count{|line| !line.strip.empty?}} lines for an empty line"
    rescue SystemCallError, IOError => e
      mark test_info, "probe: #{e.class}"
    end

    def first_output_sec test_info
      test_info.timeline.find{|_, label| label == 'first output'}&.first
    end

    # Tells a slow start from a debugger that stopped answering.
    def first_output_message test_info
      if sec = first_output_sec(test_info)
        "first output after %.1f sec" % sec
      else
        "no output"
      end
    end

    def mode_progress
      @test_infos.map{|info| "#{info.mode} mode:\n#{timeline_message info}"}.join
    end

    def new_test_info mode, prompt_pattern
      info = TestInfo.new(dup_scenario, mode, prompt_pattern)
      info.started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      info.timeline = []
      (@test_infos ||= []) << info
      info
    end

    def assert_program_finish test_info, pid, name
      assert_block(create_message("Expected the #{name} program to finish", test_info)) { wait_pid pid, TIMEOUT_SEC }
    end

    def prepare_test_environment(program, test_steps, &block)
      ENV['RUBY_DEBUG_NO_COLOR'] = 'true'
      ENV['RUBY_DEBUG_TEST_UI'] = 'terminal'
      ENV['RUBY_DEBUG_NO_RELINE'] = 'true'
      ENV['RUBY_DEBUG_HISTORY_FILE'] = ''
      ENV['TERM'] = 'dumb'

      write_temp_file(strip_line_num(program))
      @scenario = []
      @test_infos = []
      test_steps.call
      @scenario.freeze

      ENV['RUBYOPT'] = "-I #{__dir__}/../../lib"

      if ENV.key?('BUNDLE_GEMFILE')
        ENV["RUBYOPT"] += " -rbundler/setup"
      end

      block.call

      check_line_num!(program)

      assert true
    end

    # use this to start a debug session with the test program
    def manual_debug_code(program)
      print("[Starting a Debug Session with @#{caller.first}]\n")
      write_temp_file(strip_line_num(program))
      remote_info = setup_unix_domain_socket_remote_debuggee

      Timeout.timeout(TIMEOUT_SEC) do
        while !File.exist?(remote_info.sock_path)
          sleep 0.1
        end
      end

      DEBUGGER__::Client.new([socket_path]).connect
    ensure
      kill_remote_debuggee remote_info
    end

    private def debug_code_on_local verbose: false
      test_info = new_test_info('LOCAL', /\(rdbg\)/)
      cmd = "#{RDBG_EXECUTABLE} #{temp_file_path}"
      run_test_scenario cmd, test_info, verbose: verbose
    end

    private def debug_code_on_unix_domain_socket
      test_info = new_test_info('UNIX Domain Socket', /\(rdbg:remote\)/)
      test_info.remote_info = setup_unix_domain_socket_remote_debuggee
      mark test_info, 'debuggee ready'
      cmd = "#{RDBG_EXECUTABLE} -A #{test_info.remote_info.sock_path}"
      run_test_scenario cmd, test_info
    end

    private def debug_code_on_tcpip
      test_info = new_test_info('TCP/IP', /\(rdbg:remote\)/)
      test_info.remote_info = setup_tcpip_remote_debuggee
      mark test_info, 'debuggee ready'
      cmd = "#{RDBG_EXECUTABLE} -A #{test_info.remote_info.port}"
      run_test_scenario cmd, test_info
    end

    def run_ruby program, options: nil, &test_steps
      prepare_test_environment(program, test_steps) do
        test_info = new_test_info('LOCAL', /\(rdbg\)/)
        cmd = "#{RUBY} #{options} -- #{temp_file_path}"
        run_test_scenario cmd, test_info
      end
    end

    def run_rdbg program, options: nil, rubyopt: nil, &test_steps
      prepare_test_environment(program, test_steps) do
        test_info = new_test_info('LOCAL', /\(rdbg\)/)
        cmd = "#{RDBG_EXECUTABLE} #{options} -- #{temp_file_path}"
        ENV["RUBYOPT"] += " #{rubyopt}" if rubyopt
        run_test_scenario cmd, test_info
      end
    end

    def dup_scenario
      @scenario.each_with_object(Queue.new){ |e, q| q << e }
    end

    def new_thread &block
      Thread.new do
        Thread.current[:is_subthread] = true
        catch(:fail) do
          block.call
        end
      end
    end

    def assert_empty_queue test_info, exception: nil
      message = "Expected all commands/assertions to be executed. Still have #{test_info.queue.length} left."
      if exception
        message += "\nAssociated exception: #{exception.class} - #{exception.message}" +
                   exception.backtrace.map{|l| "  #{l}\n"}.join
      end
      assert_block(FailureMessage.new { create_message message, test_info }) { test_info.queue.empty? }
    end
  end
end
