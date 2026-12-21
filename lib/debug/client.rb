# frozen_string_literal: true

require 'socket'
require 'io/console/size'
require 'io/wait'

require_relative 'config'
require_relative 'version'
require_relative 'console'

# $VERBOSE = true

module DEBUGGER__
  class CommandLineOptionError < Exception; end

  class Client
    class << self
      def util name
        case name
        when 'gen-sockpath'
          puts DEBUGGER__.create_unix_domain_socket_name
        when 'gen-portpath'
          port_path = File.join(DEBUGGER__.unix_domain_socket_dir, 'tcp_port')
          File.unlink port_path if File.exist?(port_path)
          puts port_path
        when 'list-socks'
          cleanup_unix_domain_sockets
          puts list_connections
        when 'list-socks-verbose'
          cleanup_unix_domain_sockets
          puts list_connections verbose: true
        when 'setup-autoload'
          setup_autoload
        else
          abort "Unknown utility: #{name}"
        end
      end

      def working_shell_type
        shell = `ps -p #{Process.ppid} -o 'args='`
        case shell
        when /bash/
          :bash
        when /fish/
          :fish
        when /csh/
          :csh
        when /zsh/
          :zsh
        when /dash/
          :dash
        else
          :unknown
        end
      end

      def setup_autoload
        prelude_path = File.join(__dir__, 'prelude.rb')

        case shell = working_shell_type
        when :bash, :zsh
          puts <<~EOS
          # add the following lines in your ~/.#{shell}_profile

          if test -s #{prelude_path} ; then
            export RUBYOPT='-r #{prelude_path}'
          fi

          # Add `Kernel#bb` method which is alias of `Kernel#debugger`
          # export RUBY_DEBUG_BB=1
          EOS

        when :fish
          puts <<~EOS
          # add the following lines in your ~/.config/fish/config.fish
          set -x RUBYOPT "-r #{__dir__}/prelude" $RUBYOPT
          EOS

        else
          puts "# Sorry that your shell is not supported yet.",
               "# Please use the content in #{prelude_path} as a reference and modify your login script accordingly."
        end
      end

      def cleanup_unix_domain_sockets
        Dir.glob(DEBUGGER__.create_unix_domain_socket_name_prefix + '*') do |file|
          if File.socket?(file) && (/-(\d+)-\d+$/ =~ file || /-(\d+)$/ =~ file)
            begin
              Process.kill(0, $1.to_i)
            rescue Errno::EPERM
            rescue Errno::ESRCH
              File.unlink(file)
            end
          end
        end
      end

      def list_connections verbose: false
        socks = Dir.glob(DEBUGGER__.create_unix_domain_socket_name_prefix + '*').find_all do |path|
          File.socket?(path)
        end

        if verbose
          socks = socks.map{|sock_path|
            Socket.unix(sock_path){|sock|
              sock.puts "info cookie: #{CONFIG[:cookie] || '-'}"
              pid = sock.gets.chomp
              _dbg = sock.gets.chomp
              _unm = sock.gets.chomp
              [sock_path, pid]
            }
          }
        end

        socks
      end
    end

    def initialize argv
      @multi_process = false
      @pid = nil
      @console = Console.new
      @console.ruby_completer = -> preposing, target { complete_ruby preposing, target }
      # Lines read while waiting for a completion, for #connect.
      @pending_lines = []
      @completion_id = 0

      case argv.size
      when 0
        connect_unix
      when 1
        if /\A\d+\z/ =~ (arg = argv.shift.strip)
          # The debuggee's host, 127.0.0.1 by default: a nil host tries ::1 first, where the same port can be another's.
          connect_tcp CONFIG[:host], arg.to_i
        else
          connect_unix arg
        end
      when 2
        connect_tcp argv[0], argv[1]
      else
        raise CommandLineOptionError
      end

      @width = IO.console_size[1]
      @width = 80 if @width == 0

      send "version: #{VERSION} " +
           "width: #{@width} " +
           "cookie: #{CONFIG[:cookie] || '-'} " +
           "nonstop: #{CONFIG[:nonstop] ? 'true' : 'false'}"
    end

    def deactivate
      @console.deactivate if @console
    end

    def readline local_variables
      if @multi_process
        @console.readline "(rdbg:remote\##{@pid}) ", local_variables: local_variables
      else
        @console.readline "(rdbg:remote) ", local_variables: local_variables
      end
    end

    # The console protocol's lines are UTF-8; on this side, the client's own encoding, if it can read the protocol's words.
    LOCAL_ENCODING = (e = Encoding.default_external).ascii_compatible? && ![Encoding::US_ASCII, Encoding::BINARY].include?(e) ? e : Encoding::UTF_8

    def self.to_wire str
      case str.encoding
      when Encoding::UTF_8 then str.scrub
      # In the C locale the input and the environment are US-ASCII: pass their bytes on, as before.
      when Encoding::US_ASCII, Encoding::BINARY then str.b
      else str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    end

    def self.from_wire line
      line = line.force_encoding(Encoding::UTF_8).scrub
      LOCAL_ENCODING == Encoding::UTF_8 ? line : line.encode(LOCAL_ENCODING, invalid: :replace, undef: :replace)
    end

    # In the C locale a typed line is US-ASCII holding the bytes above 0x7F, which strip refuses.
    def self.typed_command line
      line = line.b if line && !line.valid_encoding?
      (line || 'quit').strip
    end

    # A command message is one line: escape newlines, and backslashes to undo it.
    def self.encode_command str
      str.gsub(/[\\\n]/){|c| c == "\n" ? '\n' : '\\\\' }
    end

    def connect_unix name = nil
      if name
        if File.exist? name
          @s = Socket.unix(name)
        else
          @s = Socket.unix(File.join(DEBUGGER__.unix_domain_socket_dir, name))
        end
      else
        Client.cleanup_unix_domain_sockets
        files = Client.list_connections

        case files.size
        when 0
          $stderr.puts "No debug session is available."
          exit
        when 1
          @s = Socket.unix(files.first)
        else
          files = Client.list_connections verbose: true
          $stderr.puts "Please select a debug session:"
          files.each{|(f, desc)|
            $stderr.puts "  #{File.basename(f)} (#{desc})"
          }
          exit
        end
      end
    end

    def connect_tcp host, port
      @s = Socket.tcp(host, port)
    end

    def self.decode_word str
      str.gsub(/\\(.)/){ {'n' => "\n", 's' => ' '}[$1] || $1 }
    end

    # Seconds; a later answer is dropped. The first completion loads RBS signatures, about half a second.
    COMPLETION_TIMEOUT = 10

    # Asks the debuggee for the candidates to complete a Ruby expression with.
    def complete_ruby preposing, target
      return [] unless @pid
      id = (@completion_id += 1)
      send "complete #{@pid} #{id} #{target.size} #{Client.encode_command(preposing + target)}"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + COMPLETION_TIMEOUT

      while (rest = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0 && @s.wait_readable(rest)
        break unless line = receive
        case line.chomp
        when /\Acompletion \d+ #{id}(?: (.*))?\z/
          return ($1 || '').split(' ').map{|w| Client.decode_word(w)}
        when /\Acompletion /
          # The answer to an earlier request, which was given up.
        else
          @pending_lines << line
        end
      end
      []
    end

    def send msg
      log_message :send, msg
      @s.puts Client.to_wire(msg)
    end

    private def receive
      line = @s.gets&.then{|l| Client.from_wire(l)}
      log_message :recv, line if line
      line
    end

    # The messages to and from the debuggee, to debug the protocol: RUBY_DEBUG_LOG_LEVEL=DEBUG.
    private def log_message kind, msg
      $stderr.puts "DEBUGGER (DEBUG): #{kind}: #{msg.inspect}" if CONFIG[:log_level] == :DEBUG
    end

    def connect
      pre_commands = (CONFIG[:commands] || '').split(';;')

      trap(:SIGINT){
        send "pause"
      }

      begin
        trap(:SIGWINCH){
          @width = IO.console_size[1]
        }
      rescue ArgumentError
        @width = 80
      end

      while line = (@pending_lines.shift || receive)
        case line

        when /^out (.*)/
          puts "#{$1}"

        when /^input (\d+)(?: (.*))?/
          pid = $1
          local_variables = ($2 || '').split(' ').map(&:to_sym)
          @multi_process = true if @pid && @pid != pid
          @pid = pid
          prev_trap = trap(:SIGINT, 'DEFAULT')

          begin
            if pre_commands.empty?
              line = readline local_variables
            else
              line = pre_commands.shift
              puts "(rdbg:remote:command) #{line}"
            end
          rescue Interrupt
            retry
          ensure
            trap(:SIGINT, prev_trap)
          end

          line = Client.typed_command(line)
          send "command #{pid} #{@width} #{Client.encode_command(line)}"

        when /^ask (\d+) (.*)/
          pid = $1
          print $2
          send "answer #{pid} #{$stdin.gets || ''}"

        when /^completion /
          # The answer to a request that was given up.

        when /^quit/
          raise 'quit'

        else
          puts "(unknown) #{line.inspect}"
        end
      end
    rescue => e
      STDERR.puts "disconnected (#{e})"
      exit
    ensure
      deactivate
    end
  end
end

if __FILE__ == $0
  DEBUGGER__::Client.new(argv).connect
end
