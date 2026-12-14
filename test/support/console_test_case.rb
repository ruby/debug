require_relative "test_case"

module DEBUGGER__
  class ConsoleTestCase < TestCase
    nr = ENV['RUBY_DEBUG_TEST_NO_REMOTE']
    NO_REMOTE = nr == 'true' || nr == '1'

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
      Timeout.timeout(60) do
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
                mark test_info, 'prompt'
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
          raise TimeoutRetry if test_info.first_run
          assert_block(create_message("TIMEOUT ERROR (#{TIMEOUT_SEC} sec, #{first_output_message test_info})", test_info)) { false }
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
      mark test_info, timed_out ? 'timeout' : 'ended'
      TIMELINES << [name, test_info.mode, test_info.timeline] if TIMELINES
      report_timeout test_info if timed_out
      pp backlog: test_info.backlog if verbose
    end

    def mark test_info, label
      test_info.timeline << [Process.clock_gettime(Process::CLOCK_MONOTONIC) - test_info.started_at, label]
    end

    def timeline_message test_info
      test_info.timeline.map{|sec, label| "  %5.1f sec: %s\n" % [sec, label]}.join
    end

    # A retried timeout leaves no failure, so it is reported here.
    def report_timeout test_info
      STDERR.print "TIMEOUT#{' (will retry)' if test_info.first_run}: #{name} on #{test_info.mode} mode\n#{timeline_message test_info}"
    end

    class TimeoutRetry < StandardError; end

    # RUBY_DEBUG_TEST_TIMING=1 prints how the time of each step is distributed over the whole run.
    TIMELINES = ENV['RUBY_DEBUG_TEST_TIMING'] ? [] : nil

    def self.timing_summary
      percentiles = lambda do |values|
        sorted = values.sort
        [50, 90, 99, 99.9, 100].map{|pct| "p#{pct}=%.2f" % sorted[[(sorted.size * pct / 100.0).ceil - 1, 0].max]}.join(' ')
      end
      longest_step = lambda do |timeline|
        ([[0.0, 'start']] + timeline).each_cons(2).map{|(from, from_label), (to, to_label)| [to - from, "#{from_label} -> #{to_label}"]}.max
      end

      out = +"=== timing of #{TIMELINES.size} debugger runs (sec) ===\n"
      first = TIMELINES.filter_map{|_, _, timeline| timeline.find{|_, label| label == 'first output'}&.first}
      out << "spawn to first output: #{percentiles.(first)}\n" unless first.empty?
      out << "longest step of a run: #{percentiles.(TIMELINES.map{|_, _, timeline| longest_step.(timeline)[0]})}\n"
      out << "whole run:             #{percentiles.(TIMELINES.map{|_, _, timeline| timeline.last[0]})}\n"
      out << "runs with the longest steps:\n"
      TIMELINES.max_by(8){|_, _, timeline| longest_step.(timeline)[0]}.each do |name, mode, timeline|
        sec, step = longest_step.(timeline)
        out << "  %.2f sec (#{step}) in #{name} on #{mode} mode\n" % sec
        out << timeline.map{|at, label| "      %5.2f sec: %s\n" % [at, label]}.join if sec > 2
      end
      STDERR.print out
    end

    Test::Unit.at_exit{ timing_summary unless TIMELINES.empty? } if TIMELINES

    # On macOS a pty sometimes loses the debugger's output, which leaves the debugger and the test waiting for each other.
    def retry_on_timeout
      first_run = true
      begin
        yield first_run
      rescue TimeoutRetry
        first_run = false
        retry
      end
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
      @test_infos.map{|info| "#{info.mode} mode#{' (retry)' unless info.first_run}:\n#{timeline_message info}"}.join
    end

    def new_test_info mode, prompt_pattern, first_run
      info = TestInfo.new(dup_scenario, mode, prompt_pattern)
      info.first_run = first_run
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
      retry_on_timeout do |first_run|
        test_info = new_test_info('LOCAL', /\(rdbg\)/, first_run)
        cmd = "#{RDBG_EXECUTABLE} #{temp_file_path}"
        run_test_scenario cmd, test_info, verbose: verbose
      end
    end

    private def debug_code_on_unix_domain_socket
      retry_on_timeout do |first_run|
        test_info = new_test_info('UNIX Domain Socket', /\(rdbg:remote\)/, first_run)
        test_info.remote_info = setup_unix_domain_socket_remote_debuggee
        mark test_info, 'debuggee ready'
        cmd = "#{RDBG_EXECUTABLE} -A #{test_info.remote_info.sock_path}"
        run_test_scenario cmd, test_info
      end
    end

    private def debug_code_on_tcpip
      retry_on_timeout do |first_run|
        test_info = new_test_info('TCP/IP', /\(rdbg:remote\)/, first_run)
        test_info.remote_info = setup_tcpip_remote_debuggee
        mark test_info, 'debuggee ready'
        cmd = "#{RDBG_EXECUTABLE} -A #{test_info.remote_info.port}"
        run_test_scenario cmd, test_info
      end
    end

    def run_ruby program, options: nil, &test_steps
      prepare_test_environment(program, test_steps) do
        retry_on_timeout do |first_run|
          test_info = new_test_info('LOCAL', /\(rdbg\)/, first_run)
          cmd = "#{RUBY} #{options} -- #{temp_file_path}"
          run_test_scenario cmd, test_info
        end
      end
    end

    def run_rdbg program, options: nil, rubyopt: nil, &test_steps
      prepare_test_environment(program, test_steps) do
        ENV["RUBYOPT"] += " #{rubyopt}" if rubyopt
        retry_on_timeout do |first_run|
          test_info = new_test_info('LOCAL', /\(rdbg\)/, first_run)
          cmd = "#{RDBG_EXECUTABLE} #{options} -- #{temp_file_path}"
          run_test_scenario cmd, test_info
        end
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
