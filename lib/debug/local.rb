# frozen_string_literal: true

require 'io/console/size'
require_relative 'console'

module DEBUGGER__
  class UI_LocalConsole < UI_Base
    def initialize
      @console = Console.new
      # Escape codes are noise in a file or a pipe.
      # An adapter without tty? is no terminal either, and colorizing would call it.
      CONFIG.set_config(no_color: true) unless $stdout.respond_to?(:tty?) && $stdout.tty?
    end

    def remote?
      false
    end

    def activate_sigint
      prev_handler = trap(:SIGINT){
        if SESSION.active?
          ThreadClient.current.on_trap :SIGINT
        end
      }
      SESSION.intercept_trap_sigint_start prev_handler
    end

    def deactivate_sigint
      if SESSION.intercept_trap_sigint?
        prev = SESSION.intercept_trap_sigint_end
        trap(:SIGINT, prev)
      end
    end

    def activate session, on_fork: false
      activate_sigint unless CONFIG[:no_sigint_hook]
    end

    def deactivate
      deactivate_sigint
      @console.deactivate
    end

    def width
      if (w = IO.console_size[1]) == 0 # for tests PTY
        80
      else
        w
      end
    end

    def quit n
      yield
      exit n
    end

    def ask prompt
      # Nobody to answer in batch mode: take the default, and say so.
      if CONFIG[:batch]
        puts "#{prompt}(batch: default)"
        return ''
      end

      setup_interrupt do
        print prompt
        ($stdin.gets || '').strip
      rescue IOError
        # raising triggers infinite loop so answer unreadable $stdin like EOF
        ''
      end
    end

    def puts str = nil
      return if @output_closed

      # Debuggee threads also write here (logpoint and tracer output).
      ThreadClient.defer_trap do
        case str
        when Array
          str.each{|line|
            $stdout.puts line.chomp
          }
        when String
          str.each_line{|line|
            $stdout.puts line.chomp
          }
        when nil
          $stdout.puts
        end
        # Redirected to a file, logpoints must show while the program runs.
        $stdout.flush if $stdout.respond_to?(:flush)
      end
    rescue Errno::EPIPE
      # The reader is gone (`rdbg ... | head`): write no more and let the program run on, as v1.11.2 did.
      @output_closed = true
    end

    def readline prompt = '(rdbg)'
      # Batch mode reads no input: it takes the -e commands, then quits, as gdb --batch does.
      if CONFIG[:batch]
        @batch_commands ||= (CONFIG[:commands] || '').split(';;').flat_map(&:lines).map(&:strip).reject(&:empty?)
        cmd = @batch_commands.shift || 'quit'
        puts "(rdbg:batch) #{cmd}"
        return cmd
      end

      setup_interrupt do
        (@console.readline(prompt, local_variables: SESSION.input_local_variables) || 'quit').strip
      end
    end

    def setup_interrupt
      SESSION.intercept_trap_sigint false do
        current_thread = Thread.current # should be session_server thread

        prev_handler = trap(:INT){
          current_thread.raise Interrupt
        }

        yield
      ensure
        trap(:INT, prev_handler)
      end
    end

    def after_fork_parent
      parent_pid = Process.pid

      at_exit{
        SESSION.intercept_trap_sigint_end
        trap(:SIGINT, :IGNORE)

        if Process.pid == parent_pid
          # only check child process from its parent
          begin
            # wait for all child processes to keep terminal
            Process.waitpid
          rescue Errno::ESRCH, Errno::ECHILD
          end
        end
      }
    end
  end
end

