# frozen_string_literal: true

return if ENV['RUBY_DEBUG_ENABLE'] == '0'

# skip to load debugger for bundle exec

if $0.end_with?('bin/bundle') && ARGV.first == 'exec'
  trace_var(:$0) do |file|
    trace_var(:$0, nil)
    if /-r (#{Regexp.escape(__dir__)}\S+)/ =~ ENV['RUBYOPT']
      lib = $1
      $LOADED_FEATURES.delete_if{|path| path.start_with?(__dir__)}
      ENV['RUBY_DEBUG_INITIAL_SUSPEND_PATH'] = file
      require lib
      ENV['RUBY_DEBUG_INITIAL_SUSPEND_PATH'] = nil
    end
  end

  return
end

# restore RUBYOPT
if (added_opt = ENV['RUBY_DEBUG_ADDED_RUBYOPT']) &&
   (rubyopt = ENV['RUBYOPT']) &&
   rubyopt.end_with?(added_opt)

  ENV['RUBYOPT'] = rubyopt.delete_suffix(added_opt)
  ENV['RUBY_DEBUG_ADDED_RUBYOPT'] = nil
end

require_relative 'frame_info'
require_relative 'config'
require_relative 'thread_client'
require_relative 'source_repository'
require_relative 'breakpoint'
require_relative 'tracer'

# To prevent loading old lib/debug.rb in Ruby 2.6 to 3.0
$LOADED_FEATURES << 'debug.rb'
$LOADED_FEATURES << File.expand_path(File.join(__dir__, '..', 'debug.rb'))
require 'debug' # invalidate the $LOADED_FEATURE cache

require 'json' if ENV['RUBY_DEBUG_TEST_UI'] == 'terminal'
require 'monitor'
require 'pp'

class RubyVM::InstructionSequence
  def traceable_lines_norec lines
    code = self.to_a[13]
    line = 0
    code.each{|e|
      case e
      when Integer
        line = e
      when Symbol
        if /\ARUBY_EVENT_/ =~ e.to_s
          lines[line] = [e, *lines[line]]
        end
      end
    }
  end

  def traceable_lines_rec lines
    self.each_child{|ci| ci.traceable_lines_rec(lines)}
    traceable_lines_norec lines
  end

  def type
    self.to_a[9]
  end unless method_defined?(:type)

  def parameters_symbols
    ary = self.to_a
    argc = ary[4][:arg_size]
    locals = ary.to_a[10]
    locals[0...argc]
  end unless method_defined?(:parameters_symbols)

  def last_line
    self.to_a[4][:code_location][2]
  end unless method_defined?(:last_line)

  def first_line
    self.to_a[4][:code_location][0]
  end unless method_defined?(:first_line)

  def code_location
    self.to_a[4][:code_location]
  end unless method_defined?(:code_location)
end if defined?(RubyVM::InstructionSequence)

module DEBUGGER__
  PresetCommands = Struct.new(:commands, :source, :auto_continue)
  SessionCommand = Struct.new(:block, :repeat, :unsafe, :cancel_auto_continue, :postmortem, :ruby_arg)

  class PostmortemError < RuntimeError; end
  # a command that cannot be done as written; the message is shown as is
  class CommandError < RuntimeError; end

  class Session
    attr_reader :intercepted_sigint_cmd, :process_group, :subsession_id

    include Color

    def initialize
      @ui = nil
      @sr = SourceRepository.new
      @realpaths = {} # path => File.realpath(path), for #stop_stepping?
      @line_breakpoint_lock = Monitor.new
      @line_breakpoint_hooks = {} # [file, line] => [LineBreakpoint::Hook]
      @line_breakpoint_lines = {} # line => true, the lines of @line_breakpoint_hooks
      @deactivate_lock = Mutex.new
      @stop_lock = Mutex.new # the last stop's end against a request queued by another thread for it
      @deactivated = false
      @bps = {} # bp.key => bp
                #   [file, line] => LineBreakpoint
                #   "Error" => CatchBreakpoint
                #   "Foo#bar" => MethodBreakpoint
                #   [:watch, ivar] => WatchIVarBreakpoint
                #   [:check, expr] => CheckBreakpoint
      #
      @tracers = {}
      @th_clients = {} # {Thread => ThreadClient}
      @q_evt = Queue.new
      @displays = []
      @tc = nil
      @tc_id = 0
      @preset_command = nil
      @command_failed = false
      @postmortem_hook = nil
      @postmortem = false
      @intercept_trap_sigint = false
      @intercepted_sigint_cmd = 'DEFAULT'
      @process_group = ProcessGroup.new
      # The control state is the session thread's alone: a thread tells it of each wait by an event,
      # and only a command from it ends one.
      @subsession_stack = [] # Stop served, innermost last
      @waits = Hash.new{|h, tc| h[tc] = []} # {ThreadClient => [:stop or :pause]} the waits not ended yet, innermost last
      @sent = Hash.new{|h, tc| h[tc] = []}  # {ThreadClient => [SentCommand]} the commands not served yet, last sent last
      @postponed = [] # the stop events and the replied SentCommands that wait to be served, in order
      @peeked_event = nil # taken at a prompt, not received yet
      @nested_stop_left = false
      @subsession_id = 0

      @frame_map = {} # for CDP: {id => frame_depth}
      @src_map   = {} # {id => src}

      @scr_id_map = {} # for CDP
      @obj_map = {} # { object_id => ... } for CDP

      @tp_thread_begin = nil
      @tp_thread_end = nil

      @commands = {}
      @unsafe_context = false

      @has_keep_script_lines = defined?(RubyVM.keep_script_lines)

      @tp_load_script = TracePoint.new(:script_compiled){|tp|
        eval_script = tp.eval_script unless @has_keep_script_lines
        ThreadClient.current.on_load tp.instruction_sequence, eval_script
      }
      @tp_load_script.enable

      @thread_stopper = thread_stopper
      self.postmortem = CONFIG[:postmortem]

      register_default_command
    end

    def active?
      !@q_evt.closed?
    end

    def remote?
      @ui.remote?
    end

    def session_thread?
      Thread.current.equal?(@session_server)
    end

    def stop_stepping? file, line, subsession_id = nil, tp = nil
      if tp
        # Called on every line of a step; most have no hook, which the line number alone tells.
        if @line_breakpoint_lines.include?(line) &&
           (hooks = @line_breakpoint_hooks[[file, line]] || @line_breakpoint_hooks[[realpath(file), line]])
          event = tp.event
          iseq = DEBUGGER__.capture_frames(__dir__).first&.iseq
          hook = iseq && (hooks.find { |candidate| candidate.event == event && iseq.same_iseq?(candidate.iseq) } ||
                          hooks.find { |candidate| candidate.event == event && candidate.fires_in?(iseq) })
          return true if hook&.suspend_on?(tp)
        end
      else
        location = [file, line]
        return true if @bps[location] || @line_breakpoint_hooks[location]
      end

      subsession_id ? @subsession_id != subsession_id : false
    end

    # A line breakpoint is registered under the path of its ISeq, which is the
    # real path of the file, but a trace point reports the path the file was
    # loaded by. These differ when that path goes through a symlink, such as
    # /var, which is /private/var on macOS.
    private def realpath path
      return path unless String === path && File.absolute_path?(path) # not "(eval at ...)"

      @realpaths.fetch(path) do
        @realpaths[path] = File.realpath(path) rescue path
      end
    end

    def activate ui = nil, on_fork: false
      @ui = ui if ui
      @deactivated = false

      @tp_thread_begin&.disable
      @tp_thread_end&.disable
      @tp_thread_begin = nil
      @tp_thread_end = nil
      @ui.activate self, on_fork: on_fork

      q = Queue.new
      first_q = Queue.new
      @session_server = Thread.new do
        # make sure `@session_server` is assigned
        first_q.pop; first_q = nil

        Thread.current.name = 'DEBUGGER__::SESSION@server'
        Thread.current.abort_on_exception = true

        # Thread management
        setup_threads
        thc = get_thread_client Thread.current
        thc.mark_as_management

        if @ui.respond_to?(:reader_thread) && thc = get_thread_client(@ui.reader_thread)
          thc.mark_as_management
        end

        @tp_thread_begin = TracePoint.new(:thread_begin) do |tp|
          get_thread_client
        end
        @tp_thread_begin.enable

        @tp_thread_end = TracePoint.new(:thread_end) do |tp|
          @th_clients[Thread.current]&.on_thread_end
        end
        @tp_thread_end.enable

        # session start
        q << true
        session_server_main
      end
      first_q << :ok

      q.pop

      # For activating irb:rdbg with startup config like `RUBY_DEBUG_IRB_CONSOLE=1`
      # Because in that case the `Config#if_updated` callback would not be triggered
      if CONFIG[:irb_console] && !CONFIG[:open]
        activate_irb_integration
      end
    end

    def deactivate
      # Closing @q_evt ends the session thread, which deactivates too: a second
      # run would raise Terminate into the reader thread while it handles the first.
      return if @deactivate_lock.synchronize { @deactivated.tap { @deactivated = true } }

      get_thread_client.deactivate
      @thread_stopper.disable
      @tp_load_script.disable
      @tp_thread_begin.disable
      @tp_thread_end.disable
      @bps.each_value{|bp| bp.disable}
      # A pending method breakpoint tracks the methods defined later; it would enable itself.
      Session.deactivate_method_added_trackers
      @th_clients.each_value{|thc| thc.close}
      @tracers.values.each{|t| t.disable}
      @q_evt.close
      @ui&.deactivate
      @ui = nil
    end

    def reset_ui ui
      @ui.deactivate
      @ui = ui

      # activate new ui
      @tp_thread_begin.disable
      @tp_thread_end.disable
      @ui.activate self
      if @ui.respond_to?(:reader_thread) && thc = get_thread_client(@ui.reader_thread)
        thc.mark_as_management
      end
      @tp_thread_begin.enable
      @tp_thread_end.enable
    end

    # A stop served; level is the number of the thread's waits, its own last.  outer_preset: [the preset
    # commands of the enclosing stop], which go on after this one.  id: its subsession id.
    Stop = Struct.new(:tc, :level, :outer_preset, :id)

    # A command sent to a thread at a wait: depth is the number of stops served then, level the wait it went to.
    # An :eval or an :inspect runs with the other threads restarted; a stop in an :eval is served in it.
    # :waited is an :eval or an :inspect that ran on while a stop was deferred (see #pop_event).
    # A reply that came while a stop nested above is kept in it until it is served: the thread waits for
    # that, not as a pause.
    SentCommand = Struct.new(:kind, :depth, :level, :reply) do
      def replied?
        !reply.nil?
      end
    end

    def session_server_main
      while evt = next_event
        process_event evt
      end
    ensure
      deactivate
    end

    # The next event to serve: a reply whose stop is on top again, a deferred stop once no stop is served,
    # then the next event that needs serving.
    private def next_event
      while true
        evt = take_postponed and return evt
        if evt = @peeked_event
          @peeked_event = nil
        else
          return nil unless evt = pop_event
        end
        next if evt == :inspection_waits
        return evt if receive_event(evt)
      end
    end

    # A reply kept for the stop it was sent at, once that stop is on top again; then a stop deferred, once no
    # stop is served or in a command that waited (see #pop_event).
    private def take_postponed
      depth = @subsession_stack.size
      i = @postponed.index{|pp| SentCommand === pp && pp.depth == depth} ||
          ((depth == 0 || running_commands.any?{|c| c.kind == :waited}) && @postponed.index{|pp| Array === pp})
      return unless i
      pp = @postponed.delete_at(i)
      return pp unless SentCommand === pp
      # A command sent later at the same wait may be on top of it.  (Of a thread that ended, none is left.)
      if (cmds = @sent.fetch(pp.reply[0], nil)) && (j = cmds.rindex{|c| c.equal?(pp)})
        cmds.delete_at(j)
      end
      pp.reply
    end

    private def deferred_stop?
      @postponed.any?{|pp| Array === pp}
    end

    QUEUE_POP_TIMEOUT = Thread::Queue.instance_method(:pop).parameters.any?{|_, name| name == :timeout}
    COMMAND_PATIENCE = 3 # seconds

    private def running_commands
      @sent.each_value.flat_map{|cmds| cmds.reject(&:replied?)}
    end

    # A command that runs the other threads and waits while a stop is deferred may wait for that thread
    # (a lock it holds): after a while it is marked as waited, and the deferred stops are served in it, as in
    # an evaluation.  Returns :inspection_waits then.
    private def pop_event
      cmds = running_commands.select{|c| c.kind == :eval || c.kind == :inspect}
      return @q_evt.pop unless QUEUE_POP_TIMEOUT && deferred_stop? && !cmds.empty?
      evt = @q_evt.pop(timeout: COMMAND_PATIENCE)
      return evt if evt || @q_evt.closed?
      cmds.each{|c| c.kind = :waited}
      @ui.puts "(The command still runs: the stop of another thread is served now, as it may wait for that thread.)"
      :inspection_waits
    end

    # Records what the event tells; returns whether it is to be served now.
    private def receive_event evt
      tc, _output, ev, _internal_info, *ev_args = evt

      case ev
      when :pause
        @waits[tc] << :pause
        # A pause that comes after the session restarted the threads.
        end_wait tc if threads_running?
        false
      when :suspend, :init
        return reply_now?(evt) if ev_args.first == :replay # a step in a recording stops again at once
        @waits[tc] << :stop
        return true if serve_now?(tc)
        @postponed << evt
        false
      when :result, :protocol_result
        reply_now?(evt)
      when :thread_end
        thread_ended tc
      else
        true
      end
    end

    # Forgets the thread; a command it did not reply to is answered by its end.  Returns whether that is to be
    # served now: the session waits for the reply at this stop.
    private def thread_ended tc
      @th_clients.delete(tc.thread)
      @waits.delete(tc)
      # Its stops deferred end; its replies kept are answers of an ended thread too: it cannot be selected.
      @postponed.reject!{|pp| Array === pp && pp[0].equal?(tc)}
      serve = false
      (@sent.delete(tc) || []).each do |sent|
        if sent.replied?
          sent.reply = [tc, sent.reply[1], :thread_end, :replied]
        elsif sent.depth == @subsession_stack.size
          serve = true
        else
          sent.reply = [tc, [], :thread_end]
          @postponed << sent
        end
      end
      serve
    end

    private def reply_now? evt
      sent = @sent[evt[0]].last
      if !sent || sent.depth == @subsession_stack.size
        @sent[evt[0]].pop
        true
      else
        # A stop nested above the one it was sent at: served when that one is on top again.
        sent.reply = evt
        @postponed << sent
        false
      end
    end

    # A stop is served at once when no stop is served, when an evaluation runs (it may wait for this thread),
    # when the thread has a stop served already (it waits there, not here), or when the thread runs a command
    # (the session waits for its reply).
    private def serve_now? tc
      !in_subsession? || evaluation_running? || @subsession_stack.any?{|s| s.tc == tc} || !@sent[tc].empty?
    end

    # Whether an event needs no prompt: one the session can take while it is at a prompt.
    private def quiet_event? evt
      tc, _output, ev, _internal_info, *ev_args = evt
      case ev
      when :pause, :load, :trace, :thread_begin, :add_line_breakpoint, :try_pending_method_breakpoints
        true
      when :thread_end
        @sent[tc].none?{|sent| !sent.replied? && sent.depth == @subsession_stack.size}
      when :suspend, :init
        if ev_args.first == :replay
          (sent = @sent[tc].last) && sent.depth != @subsession_stack.size
        else
          !serve_now?(tc)
        end
      when :result, :protocol_result
        (sent = @sent[tc].last) && sent.depth != @subsession_stack.size
      else
        false
      end
    end

    # At a prompt, takes the events that need none, so that the session knows of the threads paused meanwhile.
    private def take_quiet_events
      while true
        if evt = @peeked_event
          @peeked_event = nil
        else
          break if @q_evt.empty?
          break unless evt = @q_evt.pop
        end

        unless quiet_event?(evt)
          @peeked_event = evt
          break
        end
        unless receive_event(evt)
          return :left if evt[2] == :thread_end && evt[0].equal?(@tc) && selected_thread_ended
          next
        end
        internal_info = @internal_info # of the stop at the prompt
        process_event evt
        @internal_info = internal_info
      end
    end

    # At a prompt: the selected thread ended.  Its stop on top ends; else the stop's thread is selected.
    # Returns whether the stop was left.
    private def selected_thread_ended
      @ui.puts "#{@tc.thread.inspect} ended."
      if ended?(@subsession_stack.last.tc)
        leave_subsession nil
        true
      else
        @tc = @subsession_stack.last.tc
        false
      end
    end

    # A command sent at that stop depth runs, or its reply waits to be served there.
    private def outstanding? depth
      running_commands.any?{|c| c.depth == depth} ||
        @postponed.any?{|pp| SentCommand === pp && pp.depth == depth && pp.reply[2] != :thread_end}
    end

    private def threads_running?
      !in_subsession? || running_commands.any?{|c| c.kind != :query}
    end

    private def evaluation_running?
      running_commands.any?{|c| c.kind == :eval || c.kind == :waited}
    end

    # The session forgot the thread (see #thread_ended).  A lookup, not an iteration: other threads add to
    # @th_clients.
    private def ended? tc
      !@th_clients[tc.thread].equal?(tc)
    end

    # No command at the thread's innermost wait waits for a reply or to be served: a paused one can resume.
    private def idle? tc
      waits = @waits[tc]
      !waits.empty? && (!(sent = @sent[tc].last) || sent.level < waits.size)
    end

    # Whether the thread can take a command: none runs at its innermost wait (one may have replied
    # and wait to be served), and that wait is a pause or the stop served for it.
    def stopped_thread_client? tc
      waits = @waits[tc]
      return false if waits.empty?
      return false if (sent = @sent[tc].last) && sent.level == waits.size && !sent.replied?
      waits.last == :pause || @subsession_stack.any?{|stop| stop.tc == tc && stop.level == waits.size}
    end

    # Ends the thread's innermost wait: :continue or a step.
    private def end_wait tc, req = :continue
      @waits[tc].pop
      tc << req
    end

    private def send_command tc, req, kind
      @sent[tc] << SentCommand.new(kind, @subsession_stack.size, @waits[tc].size, nil)
      tc << req
    end

    def request_tc(req, tc = @tc)
      if req == :quit
        tc << req # waits for the exit
      else
        send_command tc, req, :query
      end
    end

    # An inspection (bt, info, outline) runs the other threads, as an inspect may wait for them (#877),
    # but a stop of theirs waits until the stop at the prompt ends, as for a query.
    def request_tc_with_restarted_threads(req)
      send_command @tc, req, :inspect
      restart_all_threads
    end

    def request_eval type, src
      request_evaluation [:eval, type, src]
    end

    def request_evaluation req
      send_command @tc, req, :eval
      restart_all_threads
    end

    def process_event evt
      tc, output, ev, internal_info, *ev_args = evt

      # variable `@internal_info` is only used for test
      @internal_info = internal_info

      output.each{|str| @ui.puts str} if ev != :suspend

      # special event, tc is nil
      # and we don't want to set @tc to the newly created thread's ThreadClient
      if ev == :thread_begin
        th = ev_args.shift
        q = ev_args.shift
        on_thread_begin th
        q << true

        return
      end

      # `debugger` can be called in a signal handler, which cannot take the lock.
      if ev == :add_line_breakpoint
        file, line, kw, q = ev_args
        begin
          add_line_breakpoint file, line, **kw
        ensure
          q << true
        end

        return
      end

      if ev == :try_pending_method_breakpoints
        try_pending_method_breakpoints(&ev_args.first)
        return
      end

      # A protocol query may have been sent to a different stopped thread.
      # No thread is selected when an evaluation returns after a nested stop.
      # A thread running an evaluation reports a load or a trace while another thread's stop may be served.
      @tc = tc unless (ev == :protocol_result && @tc) || ev == :load || ev == :trace

      case ev
      when :init
        enter_subsession
        wait_command_loop
      when :load
        iseq, src = ev_args
        on_load iseq, src
        tc << :continue

      when :trace
        trace_id, msg = ev_args
        if t = @tracers.values.find{|t| t.object_id == trace_id}
          t.puts msg
        end
        tc << :continue

      when :suspend
        if ev_args.first == :replay
          @ui.event :replay_position_changed
        else
          enter_subsession
          if @subsession_stack.size > 1
            # A stop nested in an evaluation of the enclosing stop's commands; those go on after it.
            @subsession_stack.last.outer_preset = [@preset_command]
            @preset_command = nil
          end
        end
        output.each{|str| @ui.puts str} unless @ui.ignore_output_on_suspend?

        case ev_args.first
        when :breakpoint
          bp, i = bp_index ev_args[1]
          clean_bps unless bp
          hits = ev_args[2] || []
          hits.each { |hit| hit.delete if hit.deleted? } # see LineBreakpoint#delete_on_hit
          # The commands of this stop, not of another thread's stop that is still waiting.
          if hits.any?(&:command)
            auto_continue = hits.all? { |hit| hit.command && hit.command[2] }
            hits.each { |hit| hit.prepare_suspend(auto_continue: auto_continue) }
          end
          @ui.event :suspend_bp, i, bp, @tc.id, ev_args[2]
        when :trap
          @ui.event :suspend_trap, sig = ev_args[1], @tc.id

          if sig == :SIGINT && (@intercepted_sigint_cmd.kind_of?(Proc) || @intercepted_sigint_cmd.kind_of?(String))
            @ui.puts "#{@intercepted_sigint_cmd.inspect} is registered as SIGINT handler."
            @ui.puts "`sigint` command execute it."
          end
        else
          @ui.event :suspended, @tc.id
        end

        if @displays.empty?
          wait_command_loop
        else
          request_eval :display, @displays
        end
      when :result
        raise "[BUG] not in subsession" if @subsession_stack.empty?

        case ev_args.first
        when :try_display
          failed_results = ev_args[1]
          if failed_results.size > 0
            i, _msg = failed_results.last
            if i+1 == @displays.size
              @ui.puts "canceled: #{@displays.pop}"
            end
          end

          stop_all_threads unless evaluation_running?
        when :method_breakpoint, :watch_breakpoint
          bp = ev_args[1]
          if bp
            add_bp(bp)
            show_bps bp
          elsif @preset_command&.source == 'breakpoints'
            # As for the failures seen at once in wait_command: this result comes after it.
            @preset_command.commands = ['quit! 1']
          end
        when :trace_pass
          obj_id = ev_args[1]
          obj_inspect = ev_args[2]
          opt = ev_args[3]
          add_tracer ObjectTracer.new(@ui, obj_id, obj_inspect, **opt)
          stop_all_threads unless evaluation_running?
        else
          stop_all_threads unless evaluation_running?
        end

        notify_stop_resumed
        wait_command_loop

      when :protocol_result
        stop_all_threads unless evaluation_running?
        process_protocol_result ev_args
        notify_stop_resumed
        wait_command_loop

      when :thread_end
        @ui.puts internal_info == :replied ? "#{tc.thread.inspect} ended." : "#{tc.thread.inspect} ended before it replied."
        if ended?(@subsession_stack.last.tc)
          # The stop of that thread ends too.
          @tc = @subsession_stack.last.tc
          leave_subsession nil
          return
        end
        stop_all_threads unless evaluation_running?
        @tc = @subsession_stack.last.tc
        notify_stop_resumed
        wait_command_loop
      end
    end

    # Continuing a nested stop told the client that the threads run, but the enclosing stop goes on.
    private def notify_stop_resumed
      return unless @nested_stop_left
      @nested_stop_left = false
      @ui.event :stop_resumed, @tc.id
    end

    def add_preset_commands name, cmds, kick: true, continue: true
      cs = cmds.map{|c|
        c.each_line.map{|line|
          line = line.strip.gsub(/\A\s*\#.*/, '').strip
          line unless line.empty?
        }.compact
      }.flatten.compact

      if @preset_command && !@preset_command.commands.empty?
        @preset_command.commands += cs
      else
        @preset_command = PresetCommands.new(cs, name, continue)
      end

      ThreadClient.current.on_init name if kick
    end

    def source iseq
      if !CONFIG[:no_color]
        @sr.get_colored(iseq)
      else
        @sr.get(iseq)
      end
    end

    def inspect
      "DEBUGGER__::SESSION"
    end

    def wait_command_loop
      loop do
        case wait_command
        when :retry
          # nothing
        else
          break
        end
      rescue Interrupt
        @ui.puts "\n^C"
        retry
      end
    end

    def prompt
      if @postmortem
        '(rdbg:postmortem) '
      elsif @process_group.multi?
        "(rdbg@#{process_info}) "
      else
        '(rdbg) '
      end
    end

    def wait_command
      if @preset_command
        if @preset_command.commands.empty?
          if @preset_command.auto_continue
            @preset_command = nil

            # No request of the client resumes the threads, so it is told.
            @ui.event :auto_continued, @tc.id
            leave_subsession :continue
            return
          else
            @preset_command = nil
            return :retry
          end
        else
          line = @preset_command.commands.shift
          @ui.puts "(rdbg:#{@preset_command.source}) #{line}"
          # A run must not go on without a --break or --catch it was given: --break skips the first stop.
          if @preset_command.source == 'breakpoints'
            @command_failed = false
            result = process_command line
            @preset_command.commands = ['quit! 1'] if @command_failed
            return result
          end
        end
      else
        @ui.puts "INTERNAL_INFO: #{JSON.generate(@internal_info)}" if ENV['RUBY_DEBUG_TEST_UI'] == 'terminal'
        line = @ui.readline prompt
      end

      # The command is dropped when the stop ended meanwhile; a protocol request still needs its response.
      if take_quiet_events == :left
        case line
        when Hash
          @ui.respond line, success: false, message: 'notStopped'
        when String
          @ui.puts "The stop has ended: `#{line.strip}` is not run." unless line.strip.empty?
        end
        return
      end

      case line
      when String
        process_command line
      when Hash
        process_protocol_request line # defined in server.rb
      else
        raise "unexpected input: #{line.inspect}"
      end
    end

    private def register_command *names,
                                 repeat: false, unsafe: true, cancel_auto_continue: false, postmortem: true, ruby_arg: false,
                                 &b
      cmd = SessionCommand.new(b, repeat, unsafe, cancel_auto_continue, postmortem, ruby_arg)

      names.each{|name|
        @commands[name] = cmd
      }
    end

    def register_default_command
      ### Control flow

      # * `s[tep]`
      #   * Step in. Resume the program until next breakable point.
      # * `s[tep] <n>`
      #   * Step in, resume the program at `<n>`th breakable point.
      register_command 's', 'step',
                       repeat: true,
                       cancel_auto_continue: true,
                       postmortem: false do |arg|
        step_command :in, arg
      end

      # * `n[ext]`
      #   * Step over. Resume the program until next line.
      # * `n[ext] <n>`
      #   * Step over, same as `step <n>`.
      register_command 'n', 'next',
                       repeat: true,
                       cancel_auto_continue: true,
                       postmortem: false do |arg|
        step_command :next, arg
      end

      # * `fin[ish]`
      #   * Finish this frame. Resume the program until the current frame is finished.
      # * `fin[ish] <n>`
      #   * Finish `<n>`th frames.
      register_command 'fin', 'finish',
                       repeat: true,
                       cancel_auto_continue: true,
                       postmortem: false do |arg|
        if arg&.to_i == 0
          raise 'finish command with 0 does not make sense.'
        end

        step_command :finish, arg
      end

      # * `u[ntil]`
      #   * Similar to `next` command, but only stop later lines or the end of the current frame.
      #   * Similar to gdb's `advance` command.
      # * `u[ntil] <[file:]line>`
      #   * Run til the program reaches given location or the end of the current frame.
      # * `u[ntil] <name>`
      #   * Run til the program invokes a method `<name>`. `<name>` can be a regexp with `/name/`.
      register_command 'u', 'until',
                       repeat: true,
                       cancel_auto_continue: true,
                       postmortem: false do |arg|

        step_command :until, arg
      end

      # * `c` or `cont` or `continue`
      #   * Resume the program.
      register_command 'c', 'cont', 'continue',
                       repeat: true,
                       cancel_auto_continue: true do |arg|
        leave_subsession :continue
      end

      # * `q[uit]` or `Ctrl-D`
      #   * Finish debugger (with the debuggee process on non-remote debugging).
      register_command 'q', 'quit' do |arg|
        if ask 'Really quit?'
          @ui.quit arg.to_i do
            request_tc :quit
          end
          leave_subsession :continue
        else
          next :retry
        end
      end

      # * `q[uit]!`
      #   * Same as q[uit] but without the confirmation prompt.
      register_command 'q!', 'quit!', unsafe: false do |arg|
        @ui.quit arg.to_i do
          request_tc :quit
        end
        leave_subsession :continue
      end

      # * `kill`
      #   * Stop the debuggee process with `Kernel#exit!`.
      register_command 'kill' do |arg|
        if ask 'Really kill?'
          exit! (arg || 1).to_i
        else
          next :retry
        end
      end

      # * `kill!`
      #   * Same as kill but without the confirmation prompt.
      register_command 'kill!', unsafe: false do |arg|
        exit! (arg || 1).to_i
      end

      # * `sigint`
      #   * Execute SIGINT handler registered by the debuggee.
      #   * Note that this command should be used just after stop by `SIGINT`.
      register_command 'sigint' do
        begin
          case cmd = @intercepted_sigint_cmd
          when nil, 'IGNORE', :IGNORE, 'DEFAULT', :DEFAULT
            # ignore
          when String
            eval(cmd)
          when Proc
            cmd.call
          end

          leave_subsession :continue

        rescue Exception => e
          @ui.puts "Exception: #{e}"
          @ui.puts e.backtrace.map{|line| "  #{e}"}
          next :retry
        end
      end

      ### Breakpoint

      # * `b[reak]`
      #   * Show all breakpoints.
      # * `b[reak] <line>`
      #   * Set breakpoint on `<line>` at the current frame's file.
      # * `b[reak] <file>:<line>` or `<file> <line>`
      #   * Set breakpoint on `<file>:<line>`.
      # * `b[reak] <class>#<name>`
      #    * Set breakpoint on the method `<class>#<name>`.
      # * `b[reak] <expr>.<name>`
      #    * Set breakpoint on the method `<expr>.<name>`.
      # * `b[reak] ... if: <expr>`
      #   * break if `<expr>` is true at specified location.
      # * `b[reak] ... pre: <command>`
      #   * break and run `<command>` before stopping.
      # * `b[reak] ... do: <command>`
      #   * break and run `<command>`, and continue.
      # * `b[reak] ... path: <path>`
      #   * break if the path matches to `<path>`. `<path>` can be a regexp with `/regexp/`.
      # * `b[reak] ... log: <message>`
      #   * print `<message>` and continue without stopping. Each `{expr}` in `<message>` is replaced by its value.
      #   * The console shows it as `DEBUGGER (log@<file>:<line>): <message>`, with where the method is defined for a method.
      #   * Only for a line or a method, and not with `do:` or `pre:`.
      # * `b[reak] if: <expr>`
      #   * break if: `<expr>` is true at any lines.
      #   * Note that this feature is super slow.
      register_command 'b', 'break', postmortem: false, unsafe: false do |arg|
        if arg == nil
          show_bps
          next :retry
        else
          case bp = repl_add_breakpoint(arg)
          when :noretry
          when nil
            next :retry
          else
            show_bps bp
            next :retry
          end
        end
      end

      # * `catch <Error>`
      #   * Set breakpoint on raising `<Error>`.
      # * `catch ... if: <expr>`
      #   * stops only if `<expr>` is true as well.
      # * `catch ... pre: <command>`
      #   * runs `<command>` before stopping.
      # * `catch ... do: <command>`
      #   * stops and run `<command>`, and continue.
      # * `catch ... path: <path>`
      #   * stops if the exception is raised from a `<path>`. `<path>` can be a regexp with `/regexp/`.
      register_command 'catch', postmortem: false, unsafe: false do |arg|
        if arg
          bp = repl_add_catch_breakpoint arg
          show_bps bp if bp
        else
          show_bps
        end

        :retry
      end

      # * `watch @ivar`
      #   * Stop the execution when the result of current scope's `@ivar` is changed.
      #   * Note that this feature is super slow.
      # * `watch ... if: <expr>`
      #   * stops only if `<expr>` is true as well.
      # * `watch ... pre: <command>`
      #   * runs `<command>` before stopping.
      # * `watch ... do: <command>`
      #   * stops and run `<command>`, and continue.
      # * `watch ... path: <path>`
      #   * stops if the path matches `<path>`. `<path>` can be a regexp with `/regexp/`.
      register_command 'wat', 'watch', postmortem: false, unsafe: false do |arg|
        if arg && arg.match?(/\A@\w+/)
          repl_add_watch_breakpoint(arg)
        else
          show_bps
          :retry
        end
      end

      # * `del[ete]`
      #   * delete all breakpoints.
      # * `del[ete] <bpnum>`
      #   * delete specified breakpoint.
      register_command 'del', 'delete', postmortem: false, unsafe: false do |arg|
        case arg
        when nil
          show_bps
          if ask "Remove all breakpoints?", 'N'
            delete_bp
          end
        when /\A\d+\s*\z/
          bp = delete_bp arg.to_i
        else
          @ui.puts "unknown breakpoint number: #{arg}"
        end
        @ui.puts "deleted: \##{bp[0]} #{bp[1]}" if bp
        :retry
      end

      ### Information

      # * `bt` or `backtrace`
      #   * Show backtrace (frame) information.
      # * `bt <num>` or `backtrace <num>`
      #   * Only shows first `<num>` frames.
      # * `bt /regexp/` or `backtrace /regexp/`
      #   * Only shows frames with method name or location info that matches `/regexp/`.
      # * `bt <num> /regexp/` or `backtrace <num> /regexp/`
      #   * Only shows first `<num>` frames with method name or location info that matches `/regexp/`.
      register_command 'bt', 'backtrace', unsafe: false do |arg|
        case arg
        when /\A(\d+)\z/
          request_tc_with_restarted_threads [:show, :backtrace, arg.to_i, nil]
        when /\A\/(.*)\/\z/
          pattern = $1
          request_tc_with_restarted_threads [:show, :backtrace, nil, Regexp.compile(pattern)]
        when /\A(\d+)\s+\/(.*)\/\z/
          max, pattern = $1, $2
          request_tc_with_restarted_threads [:show, :backtrace, max.to_i, Regexp.compile(pattern)]
        else
          request_tc_with_restarted_threads [:show, :backtrace, nil, nil]
        end
      end

      # * `l[ist]`
      #   * Show current frame's source code.
      #   * Next `list` command shows the successor lines.
      # * `l[ist] -`
      #   * Show predecessor lines as opposed to the `list` command.
      # * `l[ist] <start>` or `l[ist] <start>-<end>`
      #   * Show current frame's source code from the line <start> to <end> if given.
      register_command 'l', 'list', repeat: true, unsafe: false do |arg|
        case arg ? arg.strip : nil
        when /\A(\d+)\z/
          request_tc [:show, :list, {start_line: arg.to_i - 1}]
        when /\A-\z/
          request_tc [:show, :list, {dir: -1}]
        when /\A(\d+)-(\d+)\z/
          request_tc [:show, :list, {start_line: $1.to_i - 1, end_line: $2.to_i}]
        when nil
          request_tc [:show, :list]
        else
          @ui.puts "Can not handle list argument: #{arg}"
          :retry
        end
      end

      # * `whereami`
      #   * Show the current frame with source code.
      # * `whereami -n`
      #   * Show the current frame with source code without line numbers.
      register_command 'whereami', unsafe: false do |arg|
        case arg ? arg.strip : nil
        when "-n"
          request_tc [:show, :whereami, {no_lineno: true}]
        else
          request_tc [:show, :whereami]
        end
      end

      # * `edit`
      #   * Open the current file on the editor (use `EDITOR` environment variable).
      #   * Note that edited file will not be reloaded.
      # * `edit <file>`
      #   * Open <file> on the editor.
      register_command 'edit' do |arg|
        if @ui.remote?
          @ui.puts "not supported on the remote console."
          next :retry
        end

        begin
          arg = resolve_path(arg) if arg
        rescue Errno::ENOENT
          @ui.puts "not found: #{arg}"
          next :retry
        end

        request_tc [:show, :edit, arg]
      end

      info_subcommands = nil
      info_subcommands_abbrev = nil

      # * `i[nfo]`
      #   * Show information about current frame (local/instance variables and defined constants).
      # * `i[nfo]` <subcommand>
      #   * `info` has the following sub-commands.
      #   * Sub-commands can be specified with few letters which is unambiguous, like `l` for 'locals'.
      # * `i[nfo] l or locals or local_variables`
      #   * Show information about the current frame (local variables)
      #   * It includes `self` as `%self` and a return value as `_return`.
      # * `i[nfo] i or ivars or instance_variables`
      #   * Show information about instance variables about `self`.
      #   * `info ivars <expr>` shows the instance variables of the result of `<expr>`.
      # * `i[nfo] c or consts or constants`
      #   * Show information about accessible constants except toplevel constants.
      #   * `info consts <expr>` shows the constants of a class/module of the result of `<expr>`
      # * `i[nfo] g or globals or global_variables`
      #   * Show information about global variables
      # * `i[nfo] th or threads`
      #   * Show all threads (same as `th[read]`).
      # * `i[nfo] b or breakpoints or w or watchpoints`
      #   * Show all breakpoints and watchpoints.
      # * `i[nfo] ... /regexp/`
      #   * Filter the output with `/regexp/`.
      register_command 'i', 'info', unsafe: false do |arg|
        if /\/(.+)\/\z/ =~ arg
          pat = Regexp.compile($1)
          sub = $~.pre_match.strip
        else
          sub = arg
        end

        if /\A(.+?)\b(.+)/ =~ sub
          sub = $1
          opt = $2.strip
          opt = nil if opt.empty?
        end

        if sub && !info_subcommands
          info_subcommands = {
            locals: %w[ locals local_variables ],
            ivars:  %w[ ivars instance_variables ],
            consts: %w[ consts constants ],
            globals:%w[ globals global_variables ],
            threads:%w[ threads ],
            breaks: %w[ breakpoints ],
            watchs: %w[ watchpoints ],
          }

          require_relative 'abbrev_command'
          info_subcommands_abbrev = AbbrevCommand.new(info_subcommands)
        end

        if sub
          sub = info_subcommands_abbrev.search sub, :unknown do |candidates|
            # note: unreached now
            @ui.puts "Ambiguous command '#{sub}': #{candidates.join(' ')}"
          end
        end

        case sub
        when nil
          request_tc_with_restarted_threads [:show, :default, pat] # something useful
        when :locals
          request_tc_with_restarted_threads [:show, :locals, pat]
        when :ivars
          request_tc_with_restarted_threads [:show, :ivars, pat, opt]
        when :consts
          request_tc_with_restarted_threads [:show, :consts, pat, opt]
        when :globals
          request_tc_with_restarted_threads [:show, :globals, pat]
        when :threads
          thread_list
          :retry
        when :breaks, :watchs
          show_bps
          :retry
        else
          @ui.puts "unrecognized argument for info command: #{arg}"
          show_help 'info'
          :retry
        end
      end

      # * `o[utline]` or `ls`
      #   * Show you available methods, constants, local variables, and instance variables in the current scope.
      # * `o[utline] <expr>` or `ls <expr>`
      #   * Show you available methods and instance variables of the given object.
      #   * If the object is a class/module, it also lists its constants.
      register_command 'outline', 'o', 'ls', unsafe: false, ruby_arg: true do |arg|
        request_tc_with_restarted_threads [:show, :outline, arg]
      end

      # * `display`
      #   * Show display setting.
      # * `display <expr>`
      #   * Show the result of `<expr>` at every suspended timing.
      register_command 'display', postmortem: false, ruby_arg: true do |arg|
        if arg && !arg.empty?
          @displays << arg
          request_eval :try_display, @displays
        else
          request_eval :display, @displays
        end
      end

      # * `undisplay`
      #   * Remove all display settings.
      # * `undisplay <displaynum>`
      #   * Remove a specified display setting.
      register_command 'undisplay', postmortem: false, unsafe: false do |arg|
        case arg
        when /\A(\d+)\s*\z/
          if @displays[n = $1.to_i]
            @displays.delete_at n
          end
          request_eval :display, @displays
        when nil
          if ask "clear all?", 'N'
            @displays.clear
          end
          :retry
        else
          @ui.puts "unknown display number: #{arg}"
          :retry
        end
      end

      ### Frame control

      # * `f[rame]`
      #   * Show the current frame.
      # * `f[rame] <framenum>`
      #   * Specify a current frame. Evaluation are run on specified frame.
      register_command 'frame', 'f', unsafe: false do |arg|
        request_tc [:frame, :set, arg]
      end

      # * `up`
      #   * Specify the upper frame.
      register_command 'up', repeat: true, unsafe: false do |arg|
        request_tc [:frame, :up]
      end

      # * `down`
      #   * Specify the lower frame.
      register_command 'down', repeat: true, unsafe: false do |arg|
        request_tc [:frame, :down]
      end

      ### Evaluate

      # * `p <expr>`
      #   * Evaluate like `p <expr>` on the current frame.
      register_command 'p', ruby_arg: true do |arg|
        request_eval :p, arg.to_s
      end

      # * `pp <expr>`
      #   * Evaluate like `pp <expr>` on the current frame.
      register_command 'pp', ruby_arg: true do |arg|
        request_eval :pp, arg.to_s
      end

      # * `eval <expr>`
      #   * Evaluate `<expr>` on the current frame.
      register_command 'eval', 'call', ruby_arg: true do |arg|
        if arg == nil || arg.empty?
          show_help 'eval'
          :retry
        else
          request_eval :call, arg
        end
      end

      # * `irb`
      #   * Activate and switch to `irb:rdbg` console
      register_command 'irb' do |arg|
        if @ui.remote?
          @ui.puts "\nIRB is not supported on the remote console."
        elsif CONFIG[:batch]
          @ui.puts "IRB is not supported in batch mode."
        else
          config_set :irb_console, true
        end

        :retry
      end

      ### Trace
      # * `trace`
      #   * Show available tracers list.
      # * `trace line`
      #   * Add a line tracer. It indicates line events.
      # * `trace call`
      #   * Add a call tracer. It indicate call/return events.
      # * `trace exception`
      #   * Add an exception tracer. It indicates raising exceptions.
      # * `trace object <expr>`
      #   * Add an object tracer. It indicates that an object by `<expr>` is passed as a parameter or a receiver on method call.
      # * `trace ... /regexp/`
      #   * Indicates only matched events to `/regexp/`.
      # * `trace ... into: <file>`
      #   * Save trace information into: `<file>`.
      # * `trace off <num>`
      #   * Disable tracer specified by `<num>` (use `trace` command to check the numbers).
      # * `trace off [line|call|pass]`
      #   * Disable all tracers. If `<type>` is provided, disable specified type tracers.
      register_command 'trace', postmortem: false, unsafe: false do |arg|
        if (re = /\s+into:\s*(.+)/) =~ arg
          into = $1
          arg.sub!(re, '')
        end

        if (re = /\s\/(.+)\/\z/) =~ arg
          pattern = $1
          arg.sub!(re, '')
        end

        case arg
        when nil
          @ui.puts 'Tracers:'
          @tracers.values.each_with_index{|t, i|
            @ui.puts "* \##{i} #{t}"
          }
          @ui.puts
          :retry

        when /\Aline\z/
          add_tracer LineTracer.new(@ui, pattern: pattern, into: into)
          :retry

        when /\Acall\z/
          add_tracer CallTracer.new(@ui, pattern: pattern, into: into)
          :retry

        when /\Aexception\z/
          add_tracer ExceptionTracer.new(@ui, pattern: pattern, into: into)
          :retry

        when /\Aobject\s+(.+)/
          request_tc_with_restarted_threads [:trace, :object, $1.strip, {pattern: pattern, into: into}]

        when /\Aoff\s+(\d+)\z/
          if t = @tracers.values[$1.to_i]
            t.disable
            @ui.puts "Disable #{t.to_s}"
          else
            @ui.puts "Unmatched: #{$1}"
          end
          :retry

        when /\Aoff(\s+(line|call|exception|object))?\z/
          @tracers.values.each{|t|
            if $2.nil? || t.type == $2
              t.disable
              @ui.puts "Disable #{t.to_s}"
            end
          }
          :retry

        else
          @ui.puts "Unknown trace option: #{arg.inspect}"
          :retry
        end
      end

      # Record
      # * `record`
      #   * Show recording status.
      # * `record [on|off]`
      #   * Start/Stop recording.
      # * `step back`
      #   * Start replay. Step back with the last execution log.
      #   * `s[tep]` does stepping forward with the last log.
      # * `step reset`
      #   * Stop replay .
      register_command 'record', postmortem: false, unsafe: false do |arg|
        case arg
        when nil, 'on', 'off'
          request_tc [:record, arg&.to_sym]
        else
          @ui.puts "unknown command: #{arg}"
          :retry
        end
      end

      ### Thread control

      # * `th[read]`
      #   * Show all threads.
      # * `th[read] <thnum>`
      #   * Switch thread specified by `<thnum>`.
      register_command 'th', 'thread', unsafe: false do |arg|
        case arg
        when nil, 'list', 'l'
          thread_list
        when /\A(\d+)\s*\z/
          switch_thread $1.to_i
        else
          @ui.puts "unknown thread command: #{arg}"
        end
        :retry
      end

      ### Configuration
      # * `config`
      #   * Show all configuration with description.
      # * `config <name>`
      #   * Show current configuration of <name>.
      # * `config set <name> <val>` or `config <name> = <val>`
      #   * Set <name> to <val>.
      # * `config append <name> <val>` or `config <name> << <val>`
      #   * Append `<val>` to `<name>` if it is an array.
      # * `config unset <name>`
      #   * Set <name> to default.
      register_command 'config', unsafe: false do |arg|
        config_command arg
        :retry
      end

      # * `source <file>`
      #   * Evaluate lines in `<file>` as debug commands.
      register_command 'source' do |arg|
        if arg
          begin
            cmds = File.readlines(path = File.expand_path(arg))
            add_preset_commands path, cmds, kick: true, continue: false
          rescue Errno::ENOENT
            @ui.puts "File not found: #{arg}"
          end
        else
          show_help 'source'
        end
        :retry
      end

      # * `open`
      #   * open debuggee port on UNIX domain socket and wait for attaching.
      #   * Note that `open` command is EXPERIMENTAL.
      # * `open [<host>:]<port>`
      #   * open debuggee port on TCP/IP with given `[<host>:]<port>` and wait for attaching.
      # * `open vscode`
      #   * open debuggee port for VSCode and launch VSCode if available.
      # * `open chrome`
      #   * open debuggee port for Chrome and wait for attaching.
      register_command 'open' do |arg|
        case arg&.downcase
        when '', nil
          ::DEBUGGER__.open nonstop: true
        when /\A(\d+)\z/
          ::DEBUGGER__.open_tcp host: nil, port: $1.to_i, nonstop: true
        when /\A(.+):(\d+)\z/
          ::DEBUGGER__.open_tcp host: $1, port: $2.to_i, nonstop: true
        when 'tcp'
          ::DEBUGGER__.open_tcp host: CONFIG[:host], port: (CONFIG[:port] || 0), nonstop: true
        when 'vscode'
          CONFIG[:open] = 'vscode'
          ::DEBUGGER__.open nonstop: true
        when 'chrome', 'cdp'
          CONFIG[:open] = 'chrome'
          ::DEBUGGER__.open_tcp host: CONFIG[:host], port: (CONFIG[:port] || 0), nonstop: true
        else
          raise "Unknown arg: #{arg}"
        end

        :retry
      end

      ### Help

      # * `h[elp]`
      #   * Show help for all commands.
      # * `h[elp] <command>`
      #   * Show help for the given command.
      register_command 'h', 'help', '?', unsafe: false do |arg|
        show_help arg
        :retry
      end
    end

    # The local variables of the current frame, which the console needs to parse a Ruby input.
    def input_local_variables
      @tc&.current_frame&.local_variable_names || []
    rescue StandardError
      []
    end

    # Candidates to complete a Ruby expression at the current frame with, for the console at its prompt.
    # The stopped thread computes them (see RubyCompletion) and answers on its own queue, as the session
    # thread is in the console's readline, not taking events.
    def ruby_completion_candidates preposing, target
      return [] unless (tc = @tc)&.current_frame
      require_relative 'ruby_completion'
      RubyCompletion.prepare
      answer = Thread::Queue.new
      tc << [:complete, preposing, target, answer]
      # Another thread that is not paused can kill it meanwhile: then no answer comes.
      while tc.thread.alive?
        if QUEUE_POP_TIMEOUT
          candidates = answer.pop(timeout: 0.5) and return candidates
        else
          return answer.pop unless answer.empty?
          sleep 0.1 # a TAB waits up to this for its answer
        end
      end
      answer.empty? ? [] : answer.pop
    end

    def process_command line
      # irb's console gives the line with its newline.
      line = line.chomp
      if line.empty?
        if @repl_prev_line && !CONFIG[:no_repeat]
          line = @repl_prev_line
        else
          return :retry
        end
      else
        @repl_prev_line = line
      end

      /([^\s]+)(?:\s+(.+))?/m =~ line
      cmd_name, cmd_arg = $1, $2

      if cmd = @commands[cmd_name]
        check_postmortem      if !cmd.postmortem
        check_unsafe          if cmd.unsafe
        cancel_auto_continue  if cmd.cancel_auto_continue
        @repl_prev_line = nil if !cmd.repeat

        cmd.block.call(cmd_arg)
      else
        @repl_prev_line = nil
        check_unsafe

        request_eval :pp, line
      end

    rescue Interrupt
      return :retry
    rescue SystemExit
      raise
    rescue PostmortemError, CommandError => e
      @command_failed = true
      @ui.puts e.message
      return :retry
    rescue Exception => e
      @ui.puts "[REPL ERROR] #{e.inspect}"
      @ui.puts e.backtrace.map{|e| '  ' + e}
      return :retry
    end

    def step_command type, arg
      if type == :until
        leave_subsession [:step, type, arg]
        return
      end

      case arg
      when nil, /\A\d+\z/
        if type == :in && @tc.recorder&.replaying?
          request_tc [:step, type, arg&.to_i]
        else
          leave_subsession [:step, type, arg&.to_i]
        end
      when /\A(back)\z/, /\A(back)\s+(\d+)\z/, /\A(reset)\z/
        if type != :in
          @ui.puts "only `step #{arg}` is supported."
          :retry
        else
          type = $1.to_sym
          iter = $2&.to_i
          request_tc [:step, type, iter]
        end
      else
        @ui.puts "Unknown option: #{arg}"
        :retry
      end
    end

    def config_show key
      key = key.to_sym
      config_detail = CONFIG_SET[key]

      if config_detail
        v = CONFIG[key]
        kv = "#{key} = #{v.inspect}"
        desc = config_detail[1]

        if config_default = config_detail[3]
          desc += " (default: #{config_default})"
        end

        line = "%-34s \# %s" % [kv, desc]
        if line.size > SESSION.width
          @ui.puts "\# #{desc}\n#{kv}"
        else
          @ui.puts line
        end
      else
        @ui.puts "Unknown configuration: #{key}. 'config' shows all configurations."
      end
    end

    def config_set key, val, append: false
      if CONFIG_SET[key = key.to_sym]
        begin
          if append
            CONFIG.append_config(key, val)
          else
            CONFIG[key] = val
          end
        rescue => e
          @ui.puts e.message
        end
      end

      config_show key
    end

    def config_command arg
      case arg
      when nil
        CONFIG_SET.each do |k, _|
          config_show k
        end

      when /\Aunset\s+(.+)\z/
        if CONFIG_SET[key = $1.to_sym]
          CONFIG[key] = nil
        end
        config_show key

      when /\A(\w+)\s*=\s*(.+)\z/
        config_set $1, $2

      when /\A\s*set\s+(\w+)\s+(.+)\z/
        config_set $1, $2

      when /\A(\w+)\s*<<\s*(.+)\z/
        config_set $1, $2, append: true

      when /\A\s*append\s+(\w+)\s+(.+)\z/
        config_set $1, $2, append: true

      when /\A(\w+)\z/
        config_show $1

      else
        @ui.puts "Can not parse parameters: #{arg}"
      end
    end


    def cancel_auto_continue
      if @preset_command&.auto_continue
        @preset_command.auto_continue = false
      end
    end

    def show_help arg = nil
      instructions = (DEBUGGER__.commands.keys + DEBUGGER__.commands.values).uniq
      print_instructions = proc do |desc|
        desc.split("\n").each do |line|
          next if line.start_with?(" ") # workaround for step back
          formatted_line = line.gsub(/[\[\]\*]/, "").strip
          instructions.each do |inst|
            if formatted_line.start_with?("`#{inst}")
              desc.sub!(line, colorize(line, [:CYAN, :BOLD]))
            end
          end
        end
        @ui.puts desc
      end

      print_category = proc do |cat|
        @ui.puts "\n"
        @ui.puts colorize("### #{cat}", [:GREEN, :BOLD])
        @ui.puts "\n"
      end

      DEBUGGER__.helps.each { |cat, cs|
        # categories
        if arg.nil?
          print_category.call(cat)
        else
          cs.each { |ws, _|
            if ws.include?(arg)
              print_category.call(cat)
              break
            end
          }
        end

        # instructions
        cs.each { |ws, desc|
          if arg.nil? || ws.include?(arg)
            print_instructions.call(desc.dup)
            return if arg
          end
        }
      }

      @ui.puts "not found: #{arg}" if arg
    end

    def ask msg, default = 'Y'
      opts = '[y/n]'.tr(default.downcase, default)
      input = @ui.ask("#{msg} #{opts} ")
      input = default if input.empty?
      case input
      when 'y', 'Y'
        true
      else
        false
      end
    end

    # breakpoint management

    # A DAP client changes @bps from its reader thread; take the lock while iterating or changing it.
    def iterate_bps
      synchronize_line_breakpoints do
        begin
          deleted_bps = []
          i = 0
          @bps.each{|key, bp|
            if !bp.deleted?
              yield key, bp, i
              i += 1
            else
              deleted_bps << key
            end
          }
        ensure
          deleted_bps.each{|key| @bps.delete(key) if @bps[key]&.deleted?}
        end
      end
    end

    def show_bps specific_bp = nil
      iterate_bps do |key, bp, i|
        @ui.puts "#%d %s" % [i, bp.to_s] if !specific_bp || bp == specific_bp
      end
    end

    def bp_index specific_bp_key
      iterate_bps do |key, bp, i|
        if key == specific_bp_key
          return [bp, i]
        end
      end
      nil
    end

    def rehash_bps
      synchronize_line_breakpoints do
        bps = @bps.values
        @bps.clear
        bps.each{|bp|
          add_bp bp
        }
      end
    end

    def clean_bps
      synchronize_line_breakpoints do
        @bps.delete_if{|_k, bp|
          bp.deleted?
        }
      end
    end

    def add_bp bp
      synchronize_line_breakpoints do
        # don't repeat commands that add breakpoints
        if @bps.has_key? bp.key
          if bp.duplicable?
            bp
          else
            @ui.puts "duplicated breakpoint: #{bp}"
            bp.disable
            nil
          end
        else
          @bps[bp.key] = bp
        end
      end
    end

    def delete_bp arg = nil
      synchronize_line_breakpoints do
        if arg.nil?
          @bps.each_value(&:delete)
          @bps.clear
        else
          del_bp = nil
          iterate_bps{|_key, bp, i| del_bp = bp if i == arg}
          if del_bp
            del_bp.delete
            @bps.delete del_bp.key
            [arg, del_bp]
          end
        end
      end
    end

    BREAK_KEYWORDS = %w(if: do: pre: path: log:).freeze
    BREAK_KEYWORD = /(?:\A|\s+)(#{Regexp.union(BREAK_KEYWORDS).source})(?=\s|\z)/

    # Character ranges of the string and regexp literal contents in src.
    private def literal_ranges src
      require 'ripper'
      Ripper.lex(src).filter_map{|(_, col), type, tok|
        next unless type == :on_tstring_content
        b = src.byteslice(0, col).size
        b...(b + tok.size)
      }
    end

    private def parse_break type, arg
      mode = :sig
      expr = Hash.new{|h, k| h[k] = []}
      add = -> s do
        case mode
        when :sig
          words = s.split(' ')
          expr[:sig].concat words unless words.empty?
        when :log
          expr[:log] << s.strip
        else
          s = s.strip
          expr[mode] << s unless s.empty?
        end
      end

      start = 0 # where the current part begins
      search = 0
      literals = nil

      while (m = BREAK_KEYWORD.match(arg, search))
        # A keyword in a string literal of a Ruby expression or a command does not end it.
        if literals&.any?{|r| r.cover?(m.begin(1) - start)}
          search = m.end(0)
          next
        end

        add.(arg[start...m.begin(0)])
        if m[1] == 'log:' && (mode == :do || mode == :pre)
          # v1.11.2 had no log:, so there it is part of the command.
          expr[mode] << m[1]
        else
          mode = m[1][0..-2].to_sym
        end

        start = search = m.end(0)
        literals = (mode == :if || mode == :do || mode == :pre) ? literal_ranges(arg[start..]) : nil
      end
      add.(arg[start..])
      expr.default_proc = nil
      expr = expr.transform_values{|v| v.join(' ')}

      if (log = expr[:log])
        if type != 'break'
          raise CommandError, "log: can not be used with #{type}"
        elsif log.empty?
          raise CommandError, "log: needs a message"
        elsif expr[:do] || expr[:pre]
          raise CommandError, "log: can not be used with do: or pre:"
        end
      end

      if (path = expr[:path]) && path =~ /\A\/(.*)\/\z/
        expr[:path] = Regexp.compile($1)
      end

      if expr[:do] || expr[:pre]
        check_unsafe
        expr[:cmd] = [type, expr[:pre], expr[:do]]
      end

      expr
    end

    def repl_add_breakpoint arg
      expr = parse_break 'break', arg.strip
      cond = expr[:if]
      cmd  = expr[:cmd]
      path = expr[:path]
      log  = expr[:log]

      case expr[:sig]
      when /\A(\d+)\z/
        # No frame yet when set at start (--break, -x).
        raise CommandError, "break #{$1}: give the file too, as FILE:#{$1}" unless (loc = @tc.location)
        add_line_breakpoint loc.path, $1.to_i, cond: cond, command: cmd, log_message: log
      when /\A(.+)[:\s+](\d+)\z/
        add_line_breakpoint $1, $2.to_i, cond: cond, command: cmd, log_message: log
      when /\A(.+)([\.\#])(.+)\z/
        request_tc [:breakpoint, :method, $1, $2, $3, cond, cmd, path, log]
        return :noretry
      when nil
        raise CommandError, "log: needs a line or a method" if log
        add_check_breakpoint cond, path, cmd
      else
        @command_failed = true
        @ui.puts "Unknown breakpoint format: #{arg}"
        @ui.puts
        show_help 'b'
      end
    end

    def repl_add_catch_breakpoint arg
      expr = parse_break 'catch', arg.strip
      cond = expr[:if]
      cmd  = expr[:cmd]
      path = expr[:path]

      bp = CatchBreakpoint.new(expr[:sig], cond: cond, command: cmd, path: path)
      add_bp bp
    end

    def repl_add_watch_breakpoint arg
      expr = parse_break 'watch', arg.strip
      cond = expr[:if]
      cmd  = expr[:cmd]
      path = Regexp.compile(expr[:path]) if expr[:path]

      request_tc [:breakpoint, :watch, expr[:sig], cond, cmd, path]
    end

    def add_catch_breakpoint pat, cond: nil, owner: nil
      bp = CatchBreakpoint.new(pat, cond: cond, owner: owner)
      add_bp bp
    end

    def add_check_breakpoint cond, path, command
      bp = CheckBreakpoint.new(cond: cond, path: path, command: command)
      add_bp bp
    end

    def add_line_breakpoint file, line, **kw
      file = resolve_path(file)
      synchronize_line_breakpoints do
        add_bp LineBreakpoint.new(file, line, **kw)
      end
    rescue Errno::ENOENT => e
      @command_failed = true
      @ui.puts e.message
    end

    def clear_breakpoints(owner)
      @bps.delete_if do |_k, bp|
        if bp.owner.equal?(owner) && (!block_given? || yield(bp))
          bp.delete
          true
        end
      end
    end

    def clear_line_breakpoints path, owner:
      path = resolve_path(path)
      clear_breakpoints(owner) do |bp|
        bp.is_a?(LineBreakpoint) && bp.path_is?(path)
      end
    rescue Errno::ENOENT
      # just ignore
    end

    # klass_name is a constant path resolved from the top level, for a client that has no frame.
    # Returns nil if it cannot be set; an undefined class or method leaves it pending.
    def add_method_breakpoint klass_name, op, method_name, cond: nil, hit_condition: nil, owner: nil
      bp = MethodBreakpoint.new(nil, klass_name, op, method_name, cond: cond, hit_condition: hit_condition, owner: owner)
      begin
        bp.enable
      rescue NameError
        Session.activate_method_added_trackers
      rescue ScriptError # an autoload that fails
        bp.delete
        return nil
      end
      add_bp bp
    end

    def add_iseq_breakpoint iseq, **kw
      bp = ISeqBreakpoint.new(iseq, [:line], **kw)
      add_bp bp
    end

    # tracers

    def add_tracer tracer
      if @tracers[tracer.key]&.enabled?
        tracer.disable
        @ui.puts "Duplicated tracer: #{tracer}"
      else
        @tracers[tracer.key] = tracer
        @ui.puts "Enable #{tracer}"
      end
    end

    # threads

    def update_thread_list
      list = Thread.list
      thcs = []
      unmanaged = []

      list.each{|th|
        if thc = @th_clients[th]
          if !thc.management?
            thcs << thc
          end
        else
          unmanaged << th
        end
      }

      return thcs.sort_by{|thc| thc.id}, unmanaged
    end

    def thread_list
      thcs, unmanaged_ths = update_thread_list
      thcs.each_with_index{|thc, i|
        @ui.puts "#{@tc == thc ? "--> " : "    "}\##{i} #{thc}#{' (not under control)' unless stopped_thread_client?(thc)}"
      }

      if !unmanaged_ths.empty?
        @ui.puts "The following threads are not managed yet by the debugger:"
        unmanaged_ths.each{|th|
          @ui.puts "     " + th.to_s
        }
      end
    end

    def managed_thread_clients
      thcs, _unmanaged_ths = update_thread_list
      thcs
    end

    def switch_thread n
      thcs, _unmanaged_ths = update_thread_list

      if tc = thcs[n]
        if stopped_thread_client?(tc)
          @tc = tc
        else
          @ui.puts "#{tc.thread} is not controllable yet."
        end
      end
      thread_list
    end

    def setup_threads
      prev_clients = @th_clients
      @th_clients = {}

      Thread.list.each{|th|
        if tc = prev_clients[th]
          @th_clients[th] = tc
        else
          create_thread_client(th)
        end
      }
      # A forked child has only the thread that forked: the others' waits and stops end.
      (prev_clients.values - @th_clients.values).each{|tc| thread_ended tc}
    end

    def on_thread_begin th
      if @th_clients.has_key? th
        # TODO: NG?
      else
        create_thread_client th
      end
    end

    private def create_thread_client th
      # TODO: Ractor support
      raise "Only session_server can create thread_client" unless Thread.current == @session_server
      @th_clients[th] = ThreadClient.new((@tc_id += 1), @q_evt, Queue.new, th)
    end

    private def ask_thread_client th
      # TODO: Ractor support
      q2 = Queue.new
      # tc, output, ev, @internal_info, *ev_args = evt
      @q_evt << [nil, [], :thread_begin, nil, th, q2]
      q2.pop

      @th_clients[th] or raise "unexpected error"
    end

    # can be called by other threads
    def get_thread_client th = Thread.current
      if @th_clients.has_key? th
        @th_clients[th]
      else
        if Thread.current == @session_server
          create_thread_client th
        else
          ask_thread_client th
        end
      end
    end

    # Decides by the thread's own state only: the session answers a pause it does not need with a :continue.
    private def thread_stopper
      TracePoint.new(:line) do
        # run on each thread
        tc = ThreadClient.current
        next if tc.management?
        next unless tc.running?
        next if tc.executing?

        tc.on_pause
      end
    end

    private def stop_all_threads
      # Even a thread that looks stopped may be about to run; see ThreadClient#suspend.
      return if @th_clients.none?{|th, tc| !tc.management? && tc != @tc}

      stopper = @thread_stopper
      stopper.enable unless stopper.enabled?
    end

    # Resumes the pauses the session knows of; it answers a later one at once (see #receive_event).
    private def restart_all_threads
      stopper = @thread_stopper
      stopper.disable if stopper.enabled?

      @waits.keys.each{|tc|
        end_wait tc if @waits[tc].last == :pause && idle?(tc)
      }
    end

    private def enter_subsession
      @ui.event :subsession_entered
      @subsession_id += 1
      # A stop again (e.g. a step) after leaving a nested one: the enclosing stop has not resumed yet.
      @nested_stop_left = false
      if !@subsession_stack.empty?
        DEBUGGER__.debug{ "Enter subsession (nested #{@subsession_stack.size})" }
      else
        DEBUGGER__.debug{ "Enter subsession" }
        stop_all_threads
        @process_group.lock
      end

      @stop_lock.synchronize{ @subsession_stack << Stop.new(@tc, @waits[@tc].size, nil, @subsession_id) }
    end

    private def leave_subsession type
      raise '[BUG] leave_subsession: not entered' if @subsession_stack.empty?
      stop = @stop_lock.synchronize do
        s = @subsession_stack.pop
        @ui.stops_left if @subsession_stack.empty?
        s
      end
      @preset_command = stop.outer_preset.first if stop.outer_preset
      served_tc = stop.tc
      @ui.event :subsession_leaving

      if @subsession_stack.empty?
        DEBUGGER__.debug{ "Leave subsession" }
        @nested_stop_left = false
        @process_group.unlock
      else
        DEBUGGER__.debug{ "Leave subsession (nested #{@subsession_stack.size})" }
        @nested_stop_left = true
      end

      # The user may have switched to another thread; the stop served here ends anyway.
      end_wait served_tc if served_tc != @tc && !ended?(served_tc)
      # A thread waiting at an enclosing stop stays there, as when no thread was switched to.
      if served_tc != @tc && @subsession_stack.any?{|s| s.tc == @tc}
        @ui.puts "The selected thread stays at its enclosing stop; the step was not taken." if type != :continue
      elsif type
        end_wait @tc, type
      end
      # After the selected thread took its command, which may end a pause.
      restart_all_threads if @subsession_stack.empty?
      @tc = nil

      # A stop whose thread ended meanwhile ends too, unless a command sent there goes on.
      if (top = @subsession_stack.last) && ended?(top.tc) && !outstanding?(@subsession_stack.size)
        @tc = top.tc
        leave_subsession nil
      end
      # The answers of an ended thread kept for a stop that ended too are dropped.
      @postponed.reject!{|pp| SentCommand === pp && pp.depth > @subsession_stack.size}
    rescue Exception => e
      STDERR.puts PP.pp([e, e.backtrace], ''.dup)
      raise
    end

    def in_subsession?
      !@subsession_stack.empty?
    end

    # can be called by other threads: no last stop ends meanwhile.
    def synchronize_stops(&block)
      @stop_lock.synchronize(&block)
    end

    # can be called by other threads
    def current_stop_id
      @subsession_stack.last&.id
    end

    # can be called by other threads
    def loaded_source_paths
      @sr.loaded_paths
    end

    # can be called by other threads
    def serving_thread_client
      @tc if in_subsession?
    end

    ## event

    def synchronize_line_breakpoints(&block)
      ThreadClient.defer_trap{ @line_breakpoint_lock.synchronize(&block) }
    end

    # can be called by other threads
    def logpoint_output bp, text
      @ui.event :logpoint_output, bp, text
    end

    def add_line_breakpoint_hook(bp, iseq, event)
      key = bp.location_key
      hooks = @line_breakpoint_hooks[key] || []
      hook = hooks.find { |candidate| candidate.event == event && iseq.same_iseq?(candidate.iseq) }
      unless hook
        hook = LineBreakpoint::Hook.new(iseq, event, bp.line)
        hook.add(bp)
        @line_breakpoint_hooks[key] = hooks + [hook]
        update_line_breakpoint_lines
      else
        hook.add(bp)
      end
      hook
    end

    def remove_line_breakpoint_hook(bp, hook)
      hook.remove(bp)
      if hook.empty?
        key = bp.location_key
        remaining = @line_breakpoint_hooks.fetch(key) - [hook]
        if remaining.empty?
          @line_breakpoint_hooks.delete(key)
          update_line_breakpoint_lines
        else
          @line_breakpoint_hooks[key] = remaining
        end
      end
    end

    # Replaced, not changed: stepping threads read it without the lock.
    private def update_line_breakpoint_lines
      @line_breakpoint_lines = @line_breakpoint_hooks.each_key.map { |_, line| [line, true] }.to_h
    end

    def on_load iseq, src
      DEBUGGER__.info "Load #{iseq.absolute_path || iseq.path}"

      file_path, reloaded = @sr.add(iseq, src)
      @ui.event :load, file_path, reloaded

      synchronize_line_breakpoints do
        update_line_breakpoints(iseq, file_path, reloaded)
      end
    end

    private def update_line_breakpoints(iseq, file_path, reloaded)
      @bps.values.select do |bp|
        next false unless LineBreakpoint === bp

        if file_path
          bp.path_is?(file_path) && (iseq.first_lineno..iseq.last_line).cover?(bp.line)
        else
          !bp.iseq && bp.path_is?(iseq.absolute_path || iseq.path)
        end
      end.each do |bp|
        unless @bps[bp.key].equal?(bp)
          @ui.event :line_breakpoint_changed, bp, nil
          next
        end

        if !bp.iseq
          bp.try_activate iseq
          if bp.iseq
            replacement = bp if @bps[bp.key].equal?(bp)
            @ui.event :line_breakpoint_changed, bp, replacement
          end
        elsif reloaded
          @bps.delete bp.key
          bp.delete
          replacement = add_bp LineBreakpoint.copy(bp, iseq)
          @ui.event :line_breakpoint_changed, bp, replacement
        end
      end
    end

    def resolve_path file
      File.realpath(File.expand_path(file))
    rescue Errno::ENOENT
      case file
      when '-e', '-'
        return file
      else
        $LOAD_PATH.each do |lp|
          libpath = File.join(lp, file)
          return File.realpath(libpath)
        rescue Errno::ENOENT
          # next
        end
      end

      raise
    end

    # Tries the pending method breakpoints the block selects; returns true if none is left pending.
    private def try_pending_method_breakpoints(&selector)
      resolved = true

      # A DAP client changes @bps and its breakpoint IDs under this lock.
      begin
        synchronize_line_breakpoints do
          @bps.each_value{|bp|
            next unless MethodBreakpoint === bp

            if bp.method.nil? && selector.call(bp)
              bp.try_enable(added: true)
              @ui.event :method_breakpoint_enabled, bp if bp.enabled?
            end
            resolved = false if !bp.enabled?
          }
        end
      rescue ThreadError
        # A signal handler cannot take the lock, nor wait for a thread that may hold it.
        @q_evt << [nil, [], :try_pending_method_breakpoints, nil, selector]
        return false
      end

      Session.deactivate_method_added_trackers if resolved
      resolved
    end

    def method_added tp
      b = tp.binding

      if var_name = b.local_variables.first
        mid = b.local_variable_get(var_name)
        resolved = try_pending_method_breakpoints { |bp| bp.sig_method_name == mid.to_s }

        case mid
        when :method_added, :singleton_method_added
          Session.create_method_added_tracker(tp.self, mid)
          Session.activate_method_added_trackers unless resolved
        end
      end
    end

    class ::Module
      undef method_added
      def method_added mid; end
    end

    class ::BasicObject
      undef singleton_method_added
      def singleton_method_added mid; end
    end

    # Bound methods, as a class may define its own `name` or `method`.
    MODULE_NAME = Module.instance_method(:name)
    KERNEL_METHOD = Kernel.instance_method(:method)

    def self.create_method_added_tracker mod, method_added_id, method_accessor = :method
      m = method_accessor == :method ? KERNEL_METHOD.bind_call(mod, method_added_id) : mod.instance_method(method_added_id)
      METHOD_ADDED_TRACKERS[m] = TracePoint.new(:call) do |tp|
        SESSION.method_added tp
      end
    end

    # A class that defines no method itself, such as one that inherits the method, resolves at the end of its body.
    def class_end mod
      if name = MODULE_NAME.bind_call(mod)
        try_pending_method_breakpoints { |bp| bp.klass_name?(name) }
      end
    end

    def self.activate_method_added_trackers
      METHOD_ADDED_TRACKERS.each do |m, tp|
        tp.enable(target: m) unless tp.enabled?
      rescue ArgumentError
        DEBUGGER__.warn "Methods defined under #{m.owner} can not track by the debugger."
      end
      CLASS_END_TRACKER.enable unless CLASS_END_TRACKER.enabled?
    end

    def self.deactivate_method_added_trackers
      METHOD_ADDED_TRACKERS.each do |m, tp|
        tp.disable if tp.enabled?
      end
      CLASS_END_TRACKER.disable if CLASS_END_TRACKER.enabled?
    end

    CLASS_END_TRACKER = TracePoint.new(:end) do |tp|
      SESSION.class_end tp.self
    end

    METHOD_ADDED_TRACKERS = Hash.new
    create_method_added_tracker Module, :method_added, :instance_method
    create_method_added_tracker BasicObject, :singleton_method_added, :instance_method

    UNLIMITED_WIDTH = 2 ** 30
    BATCH_WIDTH = 1000

    def width
      if (w = CONFIG[:width]).nil?
        # Batch mode has nobody's window to fit in; the limit keeps a huge value from flooding the output.
        CONFIG[:batch] ? BATCH_WIDTH : @ui.width
      elsif w > 0
        w
      else
        UNLIMITED_WIDTH
      end
    end

    def check_postmortem
      if @postmortem
        raise PostmortemError, "Can not use this command on postmortem mode."
      end
    end

    def check_unsafe
      if @unsafe_context
        raise RuntimeError, "#{@repl_prev_line.dump} is not allowed on unsafe context."
      end
    end

    def activate_irb_integration
      # IRB reads the input itself; batch mode must read none.
      return if CONFIG[:batch]

      require_relative "irb_integration"
      thc = get_thread_client(@session_server)
      thc.activate_irb_integration
    end

    def enter_postmortem_session exc
      return unless exc.instance_variable_defined? :@__debugger_postmortem_frames

      frames = exc.instance_variable_get(:@__debugger_postmortem_frames)
      @postmortem = true
      ThreadClient.current.suspend :postmortem, postmortem_frames: frames, postmortem_exc: exc
    ensure
      @postmortem = false
    end

    def capture_exception_frames *exclude_path
      postmortem_hook = TracePoint.new(:raise){|tp|
        exc = tp.raised_exception
        frames = DEBUGGER__.capture_frames(__dir__)

        exclude_path.each{|ex|
          if Regexp === ex
            frames.delete_if{|e| ex =~ e.path}
          else
            frames.delete_if{|e| e.path.start_with? ex.to_s}
          end
        }
        exc.instance_variable_set(:@__debugger_postmortem_frames, frames)
      }
      postmortem_hook.enable

      begin
        yield
        nil
      rescue Exception => e
        if e.instance_variable_defined? :@__debugger_postmortem_frames
          e
        else
          raise
        end
      ensure
        postmortem_hook.disable
      end
    end

    def postmortem=(is_enable)
      if is_enable
        unless @postmortem_hook
          @postmortem_hook = TracePoint.new(:raise){|tp|
            exc = tp.raised_exception
            frames = DEBUGGER__.capture_frames(__dir__)
            exc.instance_variable_set(:@__debugger_postmortem_frames, frames)
          }
          at_exit{
            @postmortem_hook.disable
            if CONFIG[:postmortem] && (exc = $!) != nil
              exc = exc.cause while exc.cause

              begin
                @ui.puts "Enter postmortem mode with #{exc.inspect}"
                @ui.puts exc.backtrace.map{|e| '  ' + e}
                @ui.puts "\n"

                enter_postmortem_session exc
              rescue SystemExit
                exit!
              rescue Exception => e
                @ui = STDERR unless @ui
                @ui.puts "Error while postmortem console: #{e.inspect}"
              end
            end
          }
        end

        if !@postmortem_hook.enabled?
          @postmortem_hook.enable
        end
      else
        if @postmortem_hook && @postmortem_hook.enabled?
          @postmortem_hook.disable
        end
      end
    end

    def set_no_sigint_hook old, new
      return unless old != new
      return unless @ui.respond_to? :activate_sigint

      if old # no -> yes
        @ui.activate_sigint
      else
        @ui.deactivate_sigint
      end
    end

    def save_int_trap cmd
      prev, @intercepted_sigint_cmd = @intercepted_sigint_cmd, cmd
      prev
    end

    def intercept_trap_sigint?
      @intercept_trap_sigint
    end

    def intercept_trap_sigint flag, &b
      prev = @intercept_trap_sigint
      @intercept_trap_sigint = flag
      yield
    ensure
      @intercept_trap_sigint = prev
    end

    def intercept_trap_sigint_start prev
      @intercept_trap_sigint = true
      @intercepted_sigint_cmd = prev
    end

    def intercept_trap_sigint_end
      @intercept_trap_sigint = false
      prev, @intercepted_sigint_cmd = @intercepted_sigint_cmd, nil
      prev
    end

    def process_info
      if @process_group.multi?
        "#{$0}\##{Process.pid}"
      end
    end

    def before_fork need_lock = true
      if need_lock
        @process_group.multi_process!
      end
    end

    def after_fork_parent
      @ui.after_fork_parent
    end

    # experimental API
    def extend_feature session: nil, thread_client: nil, ui: nil
      Session.include session if session
      ThreadClient.include thread_client if thread_client
      @ui.extend ui if ui
    end
  end

  class ProcessGroup
    def initialize
      @lock_file = nil
    end

    def locked?
      true
    end

    def trylock
      true
    end

    def lock
      true
    end

    def unlock
      true
    end

    def sync
      yield
    end

    def after_fork
    end

    def multi?
      @lock_file
    end

    def multi_process!
      require 'tempfile'
      @lock_tempfile = Tempfile.open("ruby-debug-lock-")
      @lock_tempfile.close
      extend MultiProcessGroup
    end
  end

  module MultiProcessGroup
    def multi_process!
    end

    def after_fork child: true
      if child || !@lock_file
        @m = Mutex.new unless @m
        @m.synchronize do
          @lock_level = 0
          @lock_file = open(@lock_tempfile.path, 'w')
        end
      end
    end

    def info msg
      DEBUGGER__.info "#{msg} (#{@lock_level})" #  #{caller.first(1).map{|bt| bt.sub(__dir__, '')}}"
    end

    def locked?
      # DEBUGGER__.debug{ "locked? #{@lock_level}" }
      @lock_level > 0
    end

    private def lock_level_up
      raise unless @m.owned?
      @lock_level += 1
    end

    private def lock_level_down
      raise unless @m.owned?
      raise "@lock_level underflow: #{@lock_level}" if @lock_level < 1
      @lock_level -= 1
    end

    private def trylock
      @m.synchronize do
        if locked?
          lock_level_up
          info "Try lock, already locked"
          true
        else
          case r = @lock_file.flock(File::LOCK_EX | File::LOCK_NB)
          when 0
            lock_level_up
            info "Try lock with file: success"
            true
          when false
            info "Try lock with file: failed"
            false
          else
            raise "unknown flock result: #{r.inspect}"
          end
        end
      end
    end

    def lock
      unless trylock
        @m.synchronize do
          if locked?
            lock_level_up
          else
            info "Lock: block"
            @lock_file.flock(File::LOCK_EX)
            lock_level_up
          end
        end

        info "Lock: success"
      end
    end

    def unlock
      @m.synchronize do
        raise "lock file is not opened (#{@lock_file.inspect})" if @lock_file.closed?
        lock_level_down
        @lock_file.flock(File::LOCK_UN) unless locked?
        info "Unlocked"
      end
    end

    def sync &b
      info "sync"

      lock
      begin
        b.call if b
      ensure
        unlock
      end
    end
  end

  class UI_Base
    # The last stop ended: called by the session thread in Session#synchronize_stops.
    def stops_left
    end

    def event type, *args
      case type
      when :suspend_bp
        i, bp = *args
        puts "\nStop by \##{i} #{bp}" if bp
      when :suspend_trap
        puts "\nStop by #{args.first}"
      when :logpoint_output
        bp, text = args
        path, line = bp.is_a?(LineBreakpoint) ? [bp.path, bp.line] : bp.source_location
        where = path ? "@#{FrameInfo.pretty_path(path)}:#{line}" : ''
        puts "DEBUGGER (log#{where}): #{text}"
      end
    end

    def ignore_output_on_suspend?
      false
    end

    def flush
    end
  end

  # manual configuration methods

  def self.add_line_breakpoint file, line, **kw
    ::DEBUGGER__::SESSION.add_line_breakpoint file, line, **kw
  end

  def self.add_catch_breakpoint pat
    ::DEBUGGER__::SESSION.add_catch_breakpoint pat
  end

  # String for requiring location
  # nil for -r
  def self.require_location
    locs = caller_locations
    dir_prefix = /#{Regexp.escape(__dir__)}/

    locs.each do |loc|
      case loc.absolute_path
      when dir_prefix
      when %r{rubygems/core_ext/kernel_require\.rb}
      when %r{bundled_gems\.rb}
      else
        return loc if loc.absolute_path
      end
    end
    nil
  end

  # start methods

  def self.start nonstop: false, **kw
    CONFIG.set_config(**kw)

    if CONFIG[:open]
      open nonstop: nonstop, **kw
    else
      unless defined? SESSION
        require_relative 'local'
        initialize_session{ UI_LocalConsole.new }
      end
      setup_initial_suspend unless nonstop
    end
  end

  def self.open host: nil, port: CONFIG[:port], sock_path: nil, sock_dir: nil, nonstop: false, **kw
    CONFIG.set_config(**kw)
    require_relative 'server'

    if port || CONFIG[:open] == 'chrome' || (!::Addrinfo.respond_to?(:unix))
      open_tcp host: host, port: (port || 0), nonstop: nonstop
    else
      open_unix sock_path: sock_path, sock_dir: sock_dir, nonstop: nonstop
    end
  end

  def self.open_tcp host: nil, port:, nonstop: false, **kw
    CONFIG.set_config(**kw)
    ignore_batch_with_remote_console
    require_relative 'server'

    if defined? SESSION
      SESSION.reset_ui UI_TcpServer.new(host: host, port: port)
    else
      initialize_session{ UI_TcpServer.new(host: host, port: port) }
    end

    setup_initial_suspend unless nonstop
  end

  def self.open_unix sock_path: nil, sock_dir: nil, nonstop: false, **kw
    CONFIG.set_config(**kw)
    ignore_batch_with_remote_console
    require_relative 'server'

    if defined? SESSION
      SESSION.reset_ui UI_UnixDomainServer.new(sock_dir: sock_dir, sock_path: sock_path)
    else
      initialize_session{ UI_UnixDomainServer.new(sock_dir: sock_dir, sock_path: sock_path) }
    end

    setup_initial_suspend unless nonstop
  end

  # boot utilities

  # Batch mode stands in for the local console's input; a remote client reads the commands.
  def self.ignore_batch_with_remote_console
    return unless CONFIG[:batch]

    warn 'batch mode is ignored with a remote console'
    CONFIG[:batch] = false
  end


  def self.setup_initial_suspend
    # --break and --catch say where to stop, as gdb's -ex 'break ...' -ex run.
    if !CONFIG[:nonstop] && !CONFIG[:breakpoints]
      case
      when CONFIG[:stop_at_load]
        add_line_breakpoint __FILE__, __LINE__ + 1, oneshot: true, hook_call: false
        nil # stop here
      when path = ENV['RUBY_DEBUG_INITIAL_SUSPEND_PATH']
        add_line_breakpoint path, 0, oneshot: true, hook_call: false
      when loc = ::DEBUGGER__.require_location
        # require 'debug/start' or 'debug'
        add_line_breakpoint loc.absolute_path, loc.lineno + 1, oneshot: true, hook_call: false
      else
        # -r
        add_line_breakpoint $0, 0, oneshot: true, hook_call: false
      end
    end
  end

  class << self
    define_method :initialize_session do |&init_ui|
      DEBUGGER__.info "Session start (pid: #{Process.pid})"
      ::DEBUGGER__.const_set(:SESSION, Session.new)
      SESSION.activate init_ui.call
      load_rc
    end
  end

  # Exiting control

  class << self
    def skip_all
      @skip_all = true
    end

    def skip?
      @skip_all
    end
  end

  def self.load_rc
    rc_file_paths = [
      [File.expand_path('~/.rdbgrc'), true],
      [File.expand_path('~/.rdbgrc.rb'), true],
      # ['./.rdbgrc', true], # disable because of security concern
    ]

    if (xdg_home = ENV["XDG_CONFIG_HOME"])
      rc_file_paths << [File.expand_path(File.join(xdg_home, "rdbg", "config")), true]
      rc_file_paths << [File.expand_path(File.join(xdg_home, "rdbg", "config.rb")), true]
    end

    rc_file_paths << [CONFIG[:init_script], false]

    rc_file_paths.each{|(path, rc)|
      next unless path
      next if rc && CONFIG[:no_rc] # ignore rc

      if File.file? path
        if path.end_with?('.rb')
          load path
        else
          ::DEBUGGER__::SESSION.add_preset_commands path, File.readlines(path)
        end
      elsif !rc
        warn "Not found: #{path}"
      end
    }

    # breakpoints given by --break and --catch
    if CONFIG[:breakpoints]
      cmds = CONFIG[:breakpoints].map{|cmd, arg| "#{cmd} #{arg}"}
      ::DEBUGGER__::SESSION.add_preset_commands "breakpoints", cmds
    end

    # given debug commands
    # In batch mode the console gives them where it would read input.
    if CONFIG[:commands] && !CONFIG[:batch]
      cmds = CONFIG[:commands].split(';;')
      if CONFIG[:breakpoints]
        # There is no stop at the beginning to run them at: run them now, then go on to the breakpoints.
        ::DEBUGGER__::SESSION.add_preset_commands "commands", cmds
      else
        ::DEBUGGER__::SESSION.add_preset_commands "commands", cmds, kick: false, continue: false
      end
    end
  end

  # Inspector

  SHORT_INSPECT_LENGTH = 40

  class LimitedPP
    def self.pp(obj, max=80)
      out = self.new(max)
      catch out do
        PP.singleline_pp(obj, out)
      end
      out.buf
    end

    attr_reader :buf

    def initialize max
      @max = max
      @cnt = 0
      @buf = String.new
    end

    def <<(other)
      @buf << other

      if @buf.size >= @max
        @buf = @buf[0..@max] + '...'
        throw self
      end
    end
  end

  def self.safe_inspect obj, max_length: SHORT_INSPECT_LENGTH, short: false
    if short
      LimitedPP.pp(obj, max_length)
    else
      obj.inspect
    end
  rescue NoMethodError => e
    klass, oid = M_CLASS.bind_call(obj), M_OBJECT_ID.bind_call(obj)
    if obj == (r = e.receiver)
      "<\##{klass.name}#{oid} does not have \#inspect>"
    else
      rklass, roid = M_CLASS.bind_call(r), M_OBJECT_ID.bind_call(r)
      "<\##{klass.name}:#{roid} contains <\##{rklass}:#{roid} and it does not have #inspect>"
    end
  rescue Exception => e
    "<#inspect raises #{e.inspect}>"
  end

  def self.warn msg
    log :WARN, msg
  end

  def self.info msg
    log :INFO, msg
  end

  def self.check_loglevel level
    lv = LOG_LEVELS[level]
    config_lv = LOG_LEVELS[CONFIG[:log_level]]
    lv <= config_lv
  end

  def self.debug(&b)
    if check_loglevel :DEBUG
      log :DEBUG, b.call
    end
  end

  def self.log level, msg
    if check_loglevel level
      @logfile = STDERR unless defined? @logfile
      return if @logfile.closed?

      if defined? SESSION
        pi = SESSION.process_info
        process_info = pi ? "[#{pi}]" : nil
      end

      if level == :WARN
        # :WARN on debugger is general information
        @logfile.puts "DEBUGGER#{process_info}: #{msg}"
        @logfile.flush
      else
        @logfile.puts "DEBUGGER#{process_info} (#{level}): #{msg}"
        @logfile.flush
      end
    end
  end

  def self.step_in &b
    if defined?(SESSION) && SESSION.active?
      SESSION.add_iseq_breakpoint RubyVM::InstructionSequence.of(b), oneshot: true
    end

    yield
  end

  if File.identical?(__FILE__.upcase, __FILE__.downcase)
    # For case insensitive file system (like Windows)
    # Note that this check is not enough because case sensitive/insensitive is
    # depend on the file system. So this check is only roughly estimation.

    def self.compare_path(a, b)
      a&.downcase == b&.downcase
    end
  else
    def self.compare_path(a, b)
      a == b
    end
  end

  module ForkInterceptor
    if Process.respond_to? :_fork
      def _fork
        return super unless defined?(SESSION) && SESSION.active?

        parent_hook, child_hook = __fork_setup_for_debugger

        super.tap do |pid|
          if pid != 0
            # after fork: parent
            parent_hook.call pid
          else
            # after fork: child
            child_hook.call
          end
        end
      end
    else
      def fork(&given_block)
        return super unless defined?(SESSION) && SESSION.active?
        parent_hook, child_hook = __fork_setup_for_debugger

        if given_block
          new_block = proc {
            # after fork: child
            child_hook.call
            given_block.call
          }
          super(&new_block).tap{|pid| parent_hook.call(pid)}
        else
          super.tap do |pid|
            if pid
              # after fork: parent
              parent_hook.call pid
            else
              # after fork: child
              child_hook.call
            end
          end
        end
      end
    end

    module DaemonInterceptor
      def daemon(*args)
        return super unless defined?(SESSION) && SESSION.active?

        _, child_hook = __fork_setup_for_debugger(:child)

        unless SESSION.remote?
          DEBUGGER__.warn "Can't debug the code after Process.daemon locally. Use the remote debugging feature."
        end

        super.tap do
          child_hook.call
        end
      end
    end

    private def __fork_setup_for_debugger fork_mode = nil
      fork_mode ||= CONFIG[:fork_mode]

      if fork_mode == :both && CONFIG[:parent_on_fork]
        fork_mode = :parent
      end

      parent_pid = Process.pid

      # before fork
      case fork_mode
      when :parent
        parent_hook = -> child_pid {
          # Do nothing
        }
        child_hook = -> {
          DEBUGGER__.info "Detaching after fork from child process #{Process.pid}"
          SESSION.deactivate
        }
      when :child
        SESSION.before_fork false

        parent_hook = -> child_pid {
          DEBUGGER__.info "Detaching after fork from parent process #{Process.pid}"
          SESSION.after_fork_parent
          SESSION.deactivate
        }
        child_hook = -> {
          DEBUGGER__.info "Attaching after process #{parent_pid} fork to child process #{Process.pid}"
          SESSION.activate on_fork: true
        }
      when :both
        SESSION.before_fork

        parent_hook = -> child_pid {
          SESSION.process_group.after_fork
          SESSION.after_fork_parent
        }
        child_hook = -> {
          DEBUGGER__.info "Attaching after process #{parent_pid} fork to child process #{Process.pid}"
          SESSION.process_group.after_fork child: true
          SESSION.activate on_fork: true
        }
      end

      return parent_hook, child_hook
    end
  end

  module TrapInterceptor
    def trap sig, *command, &command_proc
      sym =
        case sig
        when String
          sig.to_sym
        when Integer
          Signal.signame(sig)&.to_sym
        else
          sig
        end

      case sym
      when :INT, :SIGINT
        if defined?(SESSION) && SESSION.active? && SESSION.intercept_trap_sigint?
          return SESSION.save_int_trap(command.empty? ? command_proc : command.first)
        end
      end

      super
    end
  end

  if Process.respond_to? :_fork
    module ::Process
      class << self
        prepend ForkInterceptor
        prepend DaemonInterceptor
      end
    end

    # trap
    module ::Kernel
      prepend TrapInterceptor
    end
    module ::Signal
      class << self
        prepend TrapInterceptor
      end
    end
  else
    if RUBY_VERSION >= '3.0.0'
      module ::Kernel
        prepend ForkInterceptor
        prepend TrapInterceptor
      end
    else
      class ::Object
        include ForkInterceptor
        include TrapInterceptor
      end
    end

    module ::Kernel
      class << self
        prepend ForkInterceptor
        prepend TrapInterceptor
      end
    end

    module ::Process
      class << self
        prepend ForkInterceptor
        prepend DaemonInterceptor
      end
    end
  end

  module ::Signal
    class << self
      prepend TrapInterceptor
    end
  end
end

module Kernel
  def debugger pre: nil, do: nil, up_level: 0
    return if !defined?(::DEBUGGER__::SESSION) || !::DEBUGGER__::SESSION.active?

    if pre || (do_expr = binding.local_variable_get(:do))
      cmds = ['#debugger', pre, do_expr]
    end

    if ::DEBUGGER__::SESSION.in_subsession?
      if cmds
        commands = [*cmds[1], *cmds[2]].map{|c| c.split(';;').join("\n")}
        ::DEBUGGER__::SESSION.add_preset_commands cmds[0], commands, kick: false, continue: false
      end
    else
      loc = caller_locations(up_level, 1).first; ::DEBUGGER__::ThreadClient.current.add_line_breakpoint loc.path, loc.lineno + 1, oneshot: true, command: cmds, thread: Thread.current
    end
    self
  end

  alias bb debugger if ENV['RUBY_DEBUG_BB']
end

class Binding
  alias break debugger
  alias b debugger
end
