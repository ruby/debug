# frozen_string_literal: true
module DEBUGGER__
  class Console
    begin
      raise LoadError if CONFIG[:no_reline]
      require 'reline'

      require_relative 'color'

      include Color

      def parse_input buff, commands
        c, rest = get_command buff
        case
        when commands.keys.include?(c)
          :command
        when !rest && /\A\s*[a-z]*\z/ =~ c
          nil
        else
          :ruby
        end
      end

      def readline_setup prompt, local_variables = []
        load_history_if_not_loaded
        commands = DEBUGGER__.commands

        prev_completion_proc = Reline.completion_proc
        prev_output_modifier_proc = Reline.output_modifier_proc
        prev_prompt_proc = Reline.prompt_proc
        prev_auto_indent_proc = Reline.auto_indent_proc

        # prompt state
        state = nil # :command, :ruby, nil (unknown)

        Reline.prompt_proc = -> args, *kw do
          case state = parse_input(args.first, commands)
          when nil, :command
            [prompt]
          when :ruby
            [prompt.sub('rdbg'){colorize('ruby', [:RED])}]
          end * args.size
        end

        Reline.completion_proc = -> given, preposing = nil, _postposing = nil do
          candidates, Reline.completion_append_character = completion_candidates(given, preposing.to_s, commands)
          candidates
        end

        Reline.output_modifier_proc = -> buff, **kw do
          c, rest = get_command buff

          case state
          when :command
            cmd = colorize(c, [:CYAN, :UNDERLINE])

            if commands[c] == c
              rprompt = colorize("    # command", [:DIM])
            else
              rprompt = colorize("    # #{commands[c]} command", [:DIM])
            end

            rest = rest ? colorize_code(rest) : ''
            # The hint goes on the command's line, not after the last line.
            first, nl, others = (cmd + rest).partition("\n")
            first + rprompt + nl + others
          when nil
            buff
          when :ruby
            colorize_code(buff)
          end
        end unless CONFIG[:no_hint]

        Reline.auto_indent_proc = -> lines, line_index, byte_pointer, is_newline do
          auto_indent lines, line_index, byte_pointer, is_newline, local_variables
        end

        yield

      ensure
        Reline.completion_proc = prev_completion_proc
        Reline.output_modifier_proc = prev_output_modifier_proc
        Reline.prompt_proc = prev_prompt_proc
        Reline.auto_indent_proc = prev_auto_indent_proc
      end

      private def get_command line
        case line.chomp
        when /\A(\s*[a-z]+)(\s.*)?\z/m
          return $1.strip, $2
        else
          line.strip
        end
      end

      def readline prompt, local_variables: []
        readline_setup prompt, local_variables do
          Reline.readmultiline(prompt, true){|buff| input_complete?(buff, local_variables) }
        end
      end

      def history
        Reline::HISTORY
      end

    rescue LoadError
      begin
        require 'readline.so'

        def readline_setup
          load_history_if_not_loaded
          commands = DEBUGGER__.commands

          Readline.completion_proc = proc{|given|
            preposing = Readline.line_buffer.byteslice(0, Readline.point).delete_suffix(given)
            candidates, Readline.completion_append_character = completion_candidates(given, preposing, commands)
            candidates
          }
        end

        def readline prompt, local_variables: []
          readline_setup
          read_lines(local_variables){ Readline.readline(prompt, true) }
        end

        def history
          Readline::HISTORY
        end

      rescue LoadError
        def readline prompt, local_variables: []
          read_lines(local_variables){ print prompt; $stdin.gets }
        end

        def history
          nil
        end
      end
    end

    # Whether the input is complete, or Ruby code in it needs more lines, as irb decides.
    def input_complete? buff, local_variables
      return true unless (code = ruby_code(buff)) && (lex = ruby_lex)
      code += "\n" unless code.end_with?("\n")
      lex.check_code_state(code, local_variables: local_variables)[2]
    rescue StandardError
      true
    end

    # The Ruby code in the input: all of it, or what follows a command taking a Ruby expression.
    private def ruby_code buff
      return unless /\A\s*(\S+)(?:\s+(.*))?\z/m =~ buff
      name, rest = $1, $2
      if DEBUGGER__.commands.key?(name)
        rest if DEBUGGER__.ruby_arg_commands.include?(name)
      else
        buff
      end
    end

    # The indent of a line of a Ruby input, as irb computes it (Reline's auto_indent_proc).
    # Reline needs an Integer for the line a newline ends: keep its indent when there is none to give.
    private def auto_indent lines, line_index, byte_pointer, is_newline, local_variables
      line = lines[line_index].to_s
      return if !is_newline && line.byteslice(0, byte_pointer)&.match?(/\A\s*\z/)
      keep = line[/\A */].size
      return keep if line_index == 0 || !(lex = ruby_lex) || !ruby_code(lines.join("\n"))
      # A command's Ruby code is indented from where it starts: blank the command out.
      if (m = /\A\s*(\S+)\s+/.match(lines[0])) && DEBUGGER__.commands.key?(m[1])
        lines = [' ' * m[0].size + m.post_match, *lines.drop(1)]
      end
      source = lines[0..line_index].map{|l| "#{l}\n"}.join
      lex.process_indent_level(Prism.parse_lex(source, scopes: [local_variables]), lines, line_index, is_newline) || keep
    rescue StandardError
      keep || 0
    end

    # irb's lexer; an older irb than the gemspec wants can be loaded without rubygems.
    # The candidates for the word given, and the character to put after the one taken.
    private def completion_candidates given, preposing, commands
      if /\A\s*\z/ =~ preposing # the first word: a command or Ruby
        rubies = ruby_candidates('', given)
        [commands.keys.grep(/\A#{Regexp.escape(given)}/) | rubies, rubies.empty? ? ' ' : nil]
      elsif (code = ruby_code(preposing + given))
        [ruby_candidates(code.delete_suffix(given), given), nil]
      else # the parameters of a command
        given = File.expand_path(given + 'a').sub(/a\z/, '')
        files = Dir.glob(given + '*')
        [files, files.size == 1 && File.directory?(files.first) ? '/' : ' ']
      end
    end

    # Where the remote client asks the debuggee for Ruby candidates: called with preposing and target.
    attr_writer :ruby_completer

    private def ruby_candidates preposing, target
      if @ruby_completer
        @ruby_completer.call(preposing, target)
      elsif defined?(SESSION) && SESSION.respond_to?(:ruby_completion_candidates)
        SESSION.ruby_completion_candidates(preposing, target)
      else
        []
      end
    end

    private def ruby_lex
      return @ruby_lex if defined?(@ruby_lex)
      @ruby_lex = begin
        require 'irb/ruby-lex'
        IRB::RubyLex.new if defined?(IRB::RubyLex) && IRB::RubyLex.method_defined?(:check_code_state)
      rescue LoadError, StandardError
        nil
      end
    end

    private def read_lines local_variables
      return unless (input = yield)
      input = input.chomp
      until input_complete?(input, local_variables)
        break unless (line = yield)
        input = "#{input}\n#{line.chomp}"
      end
      input
    end

    def history_file
      case
      when (path = CONFIG[:history_file]) && !path.empty?
        path = File.expand_path(path)
      when (path = File.expand_path("~/.rdbg_history")) && File.exist?(path) # for compatibility
        # path
      else
        state_dir = ENV['XDG_STATE_HOME'] || File.join(Dir.home, '.local', 'state')
        path = File.join(File.expand_path(state_dir), 'rdbg', 'history')
      end

      require 'fileutils'
      FileUtils.mkdir_p(File.dirname(path)) unless File.exist?(path)
      path
    end

    FH = "# Today's OMIKUJI: "

    def read_history_file
      if history && File.exist?(path = history_file())
        f = (['', 'DAI-', 'CHU-', 'SHO-'].map{|e| e+'KICHI'}+['KYO']).sample
        # Read history file and scrub invalid characters to prevent encoding errors
        lines = File.readlines(path).map(&:scrub)
        ["#{FH}#{f}".dup] + lines
      else
        []
      end
    end

    def initialize
      @init_history_lines = nil
    end

    def load_history_if_not_loaded
      return if @init_history_lines

      @init_history_lines = load_history
    end

    def deactivate
      if history && @init_history_lines
        added_records = history.to_a[@init_history_lines .. -1]
        path = history_file()
        max = CONFIG[:save_history]

        if !added_records.empty? && !path.empty?
          orig_records = read_history_file
          open(history_file(), 'w'){|f|
            (history_entries(orig_records) + added_records).last(max).each{|record|
              # Use scrub to handle encoding issues gracefully
              scrubbed = record.scrub.strip
              if !record.start_with?(FH) && !scrubbed.empty?
                f.puts Console.history_lines(scrubbed)
              end
            }
          }
        end
      end
    end

    def load_history
      if history.empty?
        history_entries(read_history_file).each{|record|
          history << record unless record.empty?
        }
      end
      history.count
    end

    private def history_entries lines
      Console.history_entries(lines)
    end

    # The backslashes a line of an entry ends with are written twice, and one more says that the
    # entry goes on: an input ending with a backslash (`p ?\\`) stays one entry.
    def self.history_lines record
      record.split("\n").map{|line| line.sub(/\\+\z/){|bs| bs * 2}}.join("\\\n")
    end

    def self.history_entries lines
      entries = []
      entry = []
      lines.each{|line|
        line = line.scrub.rstrip
        n = line[/\\*\z/].size
        entry << line[0, line.size - n] + "\\" * (n / 2)
        next if n.odd?
        entries << entry.join("\n").strip
        entry = []
      }
      entries << entry.join("\n").strip unless entry.empty?
      entries
    end
  end # class Console
end
