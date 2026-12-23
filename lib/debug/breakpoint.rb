# frozen_string_literal: true

require_relative 'color'

module DEBUGGER__
  class Breakpoint
    include SkipPathHelper

    attr_reader :key, :skip_src, :owner, :hit_condition, :command

    def initialize cond, command, path, do_enable: true, owner: nil, hit_condition: nil
      @deleted = false
      @owner = owner

      @cond = cond
      @command = command
      @path = path
      @hit_condition = hit_condition
      @hit_count = 0

      setup
      enable if do_enable
    end

    HIT_CONDITION = /\A\s*(==|!=|>=|<=|>|<|%)?\s*(\d+)\s*\z/

    # "N" (the Nth hit) or "OP N" with OP one of == != > >= < <= % (every Nth hit).
    # Returns [op, n], or nil if str is not one of them.
    def self.parse_hit_condition str
      if HIT_CONDITION =~ str
        op, n = ($1 || '=='), $2.to_i
        [op, n] unless op == '%' && n == 0
      end
    end

    # Counts a hit whose condition holds. No lock: a signal handler can get here,
    # and two threads hitting at once may miss one count.
    def hit_counted?
      return true unless @hit_condition

      count = @hit_count += 1
      op, n = @hit_condition
      case op
      when '==' then count == n
      when '!=' then count != n
      when '>'  then count > n
      when '>=' then count >= n
      when '<'  then count < n
      when '<=' then count <= n
      when '%'  then count % n == 0
      end
    end

    # {expr}, which may hold balanced braces.
    LOG_EXPRESSION = /\{(?<expr>(?:[^{}]|\{\g<expr>\})*)\}/

    # Prints the log message with each {expr} replaced by its value, as "#{expr}" would.
    # Sent on this thread, so that the program cannot end before it is.
    def log tp
      b = tp.binding
      # Each part in UTF-8, so that parts in other encodings can be joined and sent as JSON.
      text = Breakpoint.utf8(@log_message).gsub(LOG_EXPRESSION) {
        expr = $~[:expr]
        Breakpoint.utf8(begin
          "#{b.eval(expr)}"
        rescue Exception => e
          # One line: on Ruby 3.1, error_highlight adds the code to the message.
          "#<#{M_CLASS.bind_call(e)}: #{Breakpoint.error_message(e).lines.first&.chomp}>"
        end)
      }
      SESSION.logpoint_output self, text
    rescue ThreadError
      # in a signal handler, which cannot take the lock that sending takes
    end

    # A valid UTF-8 copy of str; the bytes of a binary or broken string are read as UTF-8.
    def self.utf8 str
      return str if str.encoding == Encoding::UTF_8 && str.valid_encoding?

      case str.encoding
      when Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII
        str.dup.force_encoding(Encoding::UTF_8).scrub
      else
        str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    rescue EncodingError
      str.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # The program's exception may break its own #message or #to_s.
    def self.error_message e, meth = :message
      e.__send__(meth).to_s
    rescue Exception => e2
      "(##{meth} raised #{M_CLASS.bind_call(e2)})"
    end

    def safe_eval b, expr
      b.eval(expr)
    rescue Exception => e
      puts "[EVAL ERROR]"
      puts "  expr: #{expr.inspect}"
      puts "  err: #{Breakpoint.error_message(e, :to_s)} (#{M_CLASS.bind_call(e)})"
      puts "Error caused by #{self}."
      nil
    end

    def oneshot?
      defined?(@oneshot) && @oneshot
    end

    def setup
      raise "not implemented..."
    end

    def enable
      @tp.enable
    end

    def disable
      @tp&.disable
    end

    def enabled?
      @tp.enabled?
    end

    def delete
      disable
      @deleted = true
    end

    def deleted?
      @deleted
    end

    def suspend
      ThreadClient.current.on_breakpoint @tp, self, breakpoints: [self]
    end

    # Called by the session when it serves the stop, which may come after another thread's.
    def prepare_suspend(auto_continue: true)
      if @command
        provider, pre_cmds, do_cmds = @command
        cmds = [*pre_cmds&.split(';;'), *do_cmds&.split(';;')]
        SESSION.add_preset_commands provider, cmds, kick: false, continue: auto_continue && !!do_cmds
      end
    end

    def to_s
      s = ''.dup
      s << " if: #{@cond}"        if defined?(@cond) && @cond
      s << " pre: #{@command[1]}" if defined?(@command) && @command && @command[1]
      s << " do: #{@command[2]}"  if defined?(@command) && @command && @command[2]
      s << " log: #{@log_message}" if defined?(@log_message) && @log_message
      s
    end

    def description
      to_s
    end

    def duplicable?
      false
    end

    def skip_path?(path)
      case @path
      when Regexp
        !path.match?(@path)
      when String
        !path.include?(@path)
      else
        super
      end
    end

    include Color

    def generate_label(name)
      colorize(" BP - #{name} ", [:YELLOW, :BOLD, :REVERSE])
    end
  end

  if RUBY_VERSION.to_f <= 2.7
    # workaround for https://bugs.ruby-lang.org/issues/17302
    TracePoint.new(:line){}.enable{}
  end

  class ISeqBreakpoint < Breakpoint
    def initialize iseq, events, oneshot: false
      @events = events
      @iseq = iseq
      @oneshot = oneshot
      @key = [:iseq, @iseq.path, @iseq.first_lineno].freeze

      super(nil, nil, nil)
    end

    def setup
      @tp = TracePoint.new(*@events) do |tp|
        delete if @oneshot
        suspend
      end
    end

    def enable
      @tp.enable(target: @iseq)
    end
  end

  class LineBreakpoint < Breakpoint
    attr_reader :path, :line, :iseq, :cond, :oneshot, :hook_call, :command, :location_key, :log_message, :thread

    class Hook
      attr_reader :iseq, :event

      def initialize(iseq, event, line)
        @iseq, @event, @line = iseq, event, line
        # A targeted :line TracePoint also fires in the iseqs nested in its target.
        @nested = event == :line ? LineBreakpoint.nested_iseqs(iseq, line) : []
        @breakpoints = []
        @tp = TracePoint.new(event) do |tp|
          hits = breakpoints_for_stop(tp)
          next if hits.empty?

          logs, hits = hits.partition(&:log_message)
          logs.each { |bp| bp.log(tp) } unless logs.empty? || ThreadClient.current.skip_events?
          next if hits.empty?

          hits.each { |bp| bp.delete_on_hit if bp.oneshot? }
          primary = hits.find { |bp| !bp.deleted? && bp.owner.nil? } || hits.first
          ThreadClient.current.on_breakpoint(tp, primary, breakpoints: hits)
        end
      end

      def add(bp)
        @breakpoints = @breakpoints + [bp]
        return if @tp.enabled?

        if @event == :line
          @tp.enable(target: @iseq, target_line: @line)
        else
          @tp.enable(target: @iseq)
        end
      end

      # Whether the hook fires in a frame of iseq.
      def fires_in?(iseq)
        iseq.same_iseq?(@iseq) || @nested.any? { |nested| iseq.same_iseq?(nested) }
      end

      def remove(bp)
        @breakpoints = @breakpoints - [bp]
        @tp.disable if empty?
      end

      def empty?
        @breakpoints.empty?
      end

      def suspend_on?(tp)
        return @breakpoints.any? { |bp| !bp.deleted? } if @breakpoints.none? { |bp| bp.cond || bp.hit_condition || bp.log_message || bp.thread }

        hits = matching_breakpoints(tp)
        # Reuse the conditions checked by the step's TracePoint; the hook logs the logpoints among them.
        depth = DEBUGGER__.frame_depth - 1
        (Thread.current[:DEBUGGER__line_bp_hits] ||= {}.compare_by_identity)[self] = [hits, depth]
        hits.any? { |bp| !bp.log_message }
      end

      private def breakpoints_for_stop(tp)
        hits, depth = Thread.current[:DEBUGGER__line_bp_hits]&.delete(self)
        if depth && depth == DEBUGGER__.frame_depth
          hits & @breakpoints
        else
          matching_breakpoints(tp)
        end
      end

      NO_HITS = [].freeze

      # Allocates nothing when no condition holds, the usual case on a hot line.
      private def matching_breakpoints(tp)
        hits = nil
        @breakpoints.each { |bp| (hits ||= []) << bp if !bp.deleted? && bp.in_thread? && bp.condition_met?(tp) }
        hits || NO_HITS
      end
    end

    def self.copy bp, root_iseq
      nbp = LineBreakpoint.new bp.path, bp.line,
                               cond: bp.cond, oneshot: bp.oneshot, hook_call: bp.hook_call,
                               command: bp.command, skip_activate: true, owner: bp.owner,
                               hit_condition: bp.hit_condition, log_message: bp.log_message, thread: bp.thread
      nbp.try_activate root_iseq
      nbp
    end

    def initialize path, line, cond: nil, oneshot: false, hook_call: true, command: nil, skip_activate: false, skip_src: false, owner: nil, hit_condition: nil, log_message: nil, thread: nil
      @line = line
      @log_message = log_message
      @thread = thread
      @oneshot = oneshot
      @hook_call = hook_call
      @skip_src = skip_src
      @pending = false

      @iseq = nil
      @type = nil
      @also = [] # [[iseq, event], ...] other iseqs that stop on the line
      @hooks = []

      super(cond, command, path, do_enable: false, owner: owner, hit_condition: hit_condition)
      update_key

      try_activate unless skip_activate
      @pending = !@iseq
    end

    def setup
    end

    # A signal handler can hit this but cannot take the lock, so the session thread releases the hook.
    def delete_on_hit
      @deleted = true
    end

    def condition_met?(tp)
      (!@cond || safe_eval(tp.binding, @cond)) && hit_counted?
    end

    # A breakpoint of binding.b stops only the thread that called it: all of them are at the same place.
    def in_thread?
      !@thread || @thread.equal?(Thread.current)
    end

    private def update_key
      @location_key = [@path, @line].freeze
      @key = @owner ? [@path, @line, @owner].freeze : @location_key
    end

    def enabled?
      !@hooks.empty?
    end

    def enable
      return unless @iseq

      SESSION.synchronize_line_breakpoints do
        if @hooks.empty?
          @hooks = [[@iseq, @type], *@also].map { |iseq, event| SESSION.add_line_breakpoint_hook(self, iseq, event) }
        end
      end
    end

    def disable
      SESSION.synchronize_line_breakpoints do
        @hooks.each { |hook| SESSION.remove_line_breakpoint_hook(self, hook) }
        @hooks = []
      end
    end

    def activate iseq, event, line, also = []
      @iseq = iseq
      @type = event
      @line = line
      @path = iseq.absolute_path || iseq.path # eval'ed code, such as ERB templates, has only path
      @also = also

      update_key
      enable
      SESSION.rehash_bps

      if @pending && !@oneshot
        DEBUGGER__.info "#{self} is activated."
      end

      @pending = false
    end

    def self.stop_event events
      case
      when events.include?(:RUBY_EVENT_CALL)
        # "def foo" line set bp on the beginning of method foo
        :call
      when events.include?(:RUBY_EVENT_LINE)
        :line
      when events.include?(:RUBY_EVENT_RETURN)
        :return
      when events.include?(:RUBY_EVENT_B_RETURN)
        :b_return
      when events.include?(:RUBY_EVENT_END)
        :end
      end
    end

    def duplicable?
      @oneshot
    end

    NearestISeq = Struct.new(:iseq, :line, :events)

    def iterate_iseq root_iseq
      if root_iseq
        is = [root_iseq]
        while iseq = is.pop
          yield iseq
          iseq.each_child do |child_iseq|
            is << child_iseq
          end
        end
      else
        ObjectSpace.each_iseq do |iseq|
          if DEBUGGER__.compare_path((iseq.absolute_path || iseq.path), self.path) &&
             iseq.first_lineno <= self.line &&
             iseq.type != :ensure # ensure iseq is copied (duplicated)
            yield iseq
          end
        end
      end
    end

    def try_activate root_iseq = nil
      # Most iseqs of a big file end before the line, and so have no line to stop on.
      candidates = enum_for(:iterate_iseq, root_iseq).filter_map { |iseq|
        [iseq, LineBreakpoint.line_events(iseq)] unless iseq.last_line < line
      }
      nearest = LineBreakpoint.nearest_iseq(candidates, line, @hook_call)

      if nearest
        (iseq, event), *also = LineBreakpoint.stop_targets(candidates, line, nearest)
        activate(iseq, event, nearest.line, also) if iseq
      end
    end

    # The iseqs nested in iseq that contain line.
    def self.nested_iseqs iseq, line
      nested = []
      iseq.each_child do |child|
        next unless child.first_lineno <= line && line <= child.last_line
        nested << child
        nested.concat nested_iseqs(child, line)
      end
      nested
    end

    # {line => events}, with the lines sorted.
    def self.line_events iseq
      iseq.traceable_lines_norec(line_events = {})
      line_events.sort.to_h
    end

    # When two iseqs stop on the requested line, as a method and a one-line block
    # in it do, take the inner one (else the one that starts first), so the
    # choice does not depend on the order the iseqs are visited in. A "def" line
    # keeps the method (see nearest_iseq).
    # A line with no stop (line 0 for the first stop) keeps the first found.
    def self.preferred_on_tie? iseq, other
      first, last = iseq.code_location.each_slice(2).to_a
      other_first, other_last = other.code_location.each_slice(2).to_a
      return false if first == other_first && last == other_last

      inside = (first <=> other_first) >= 0 && (last <=> other_last) <= 0
      outside = (first <=> other_first) <= 0 && (last <=> other_last) >= 0
      return inside if inside || outside

      (first <=> other_first) < 0
    end

    # [[iseq, event], ...] to hook, the outermost first: nearest, and if it is on the
    # line, every iseq that stops there, as a method and the one-line blocks in it
    # do. A :line hook covers the iseqs nested in its own, so they are left out,
    # as are copies of the same code a reload leaves. A "def" line stops on the call only.
    def self.stop_targets candidates, line, nearest
      event = stop_event(nearest.events)
      return [] unless event
      return [[nearest.iseq, event]] if nearest.line != line || def_line?(nearest.iseq, nearest.events, line)

      exact = candidates.filter_map do |iseq, line_events|
        events = line_events[line]
        next unless events && !def_line?(iseq, events, line) && (ev = stop_event(events))
        first, last = iseq.code_location.each_slice(2).to_a
        [iseq, ev, first, last]
      end
      exact.sort_by! { |_, _, first, last| [first, last.map(&:-@)] }

      picked = []
      exact.each do |target|
        _, _, first, last = target
        covered = picked.any? { |_, pev, pfirst, plast|
          (pfirst == first && plast == last) ||
            (pev == :line && (first <=> pfirst) >= 0 && (last <=> plast) <= 0)
        }
        picked << target unless covered
      end
      picked.map { |iseq, ev, _, _| [iseq, ev] }
    end

    private_class_method def self.def_line? iseq, events, line
      events.include?(:RUBY_EVENT_CALL) && iseq.first_lineno == line
    end

    # candidates: [[iseq, line_events], ...]
    def self.nearest_iseq candidates, line, hook_call
      nearest = nil # NearestISeq
      candidates.each do |iseq, line_events|
        lines = line_events.keys

        if !lines.empty? && lines.last >= line
          nline = lines.bsearch{|l| line <= l}
          events = line_events[nline]

          next if events == [:RUBY_EVENT_B_CALL]

          if hook_call &&
            events.include?(:RUBY_EVENT_CALL) &&
            line == iseq.first_lineno
            nline = iseq.first_lineno
          end

          if !nearest || ((line - nline).abs < (line - nearest.line).abs)
            nearest = NearestISeq.new(iseq, nline, events)
          elsif hook_call &&
                nearest.line == iseq.first_line &&
                events.include?(:RUBY_EVENT_CALL)
            nearest = NearestISeq.new(iseq, nline, events)
          elsif nline == line && nearest.line == line &&
                !(hook_call && def_line?(nearest.iseq, nearest.events, line)) &&
                LineBreakpoint.preferred_on_tie?(iseq, nearest.iseq)
            nearest = NearestISeq.new(iseq, nline, events)
          end
        end
      end
      nearest
    end

    STOP_EVENTS = %i(RUBY_EVENT_CALL RUBY_EVENT_LINE RUBY_EVENT_RETURN RUBY_EVENT_B_RETURN RUBY_EVENT_END).freeze

    # The lines in first..last where a breakpoint set on the line stops on that line,
    # found as try_activate finds them: in the loaded iseqs of path, or in path compiled
    # if none is loaded. Raises SyntaxError or SystemCallError if path cannot be compiled.
    def self.stop_lines path, first, last
      loaded = []
      ObjectSpace.each_iseq do |iseq|
        loaded << iseq if DEBUGGER__.compare_path((iseq.absolute_path || iseq.path), path) && iseq.type != :ensure
      end

      if loaded.empty?
        # Compiling fires no script_compiled, so the debugger does not take it as loaded.
        # Another file name keeps a breakpoint from activating on these iseqs, which never run.
        # Read as ruby reads a file: UTF-8 without a BOM; the parser honors a magic comment.
        src = File.read(path, mode: 'rb:BOM|UTF-8')
        iseqs = [RubyVM::InstructionSequence.compile(src, "(breakpointLocations) #{path}")]
        iseqs.each { |iseq| iseq.each_child { |child| iseqs << child } }
      else
        iseqs = loaded
      end
      events = iseqs.to_h { |iseq| [iseq, line_events(iseq)] }

      (first..last).select do |line|
        candidates = iseqs.filter_map { |iseq| [iseq, events[iseq]] if loaded.empty? || iseq.first_lineno <= line }
        nearest = nearest_iseq(candidates, line, true)
        nearest && nearest.line == line && nearest.events.any? { |ev| STOP_EVENTS.include?(ev) }
      end
    end

    def to_s
      oneshot = @oneshot ? " (oneshot)" : ""

      if @iseq
        "#{generate_label("Line")} #{@path}:#{@line} (#{@type})#{oneshot}" + super
      else
        "#{generate_label("Line (pending)")} #{@path}:#{@line}#{oneshot}" + super
      end
    end

    def inspect
      "<#{self.class.name} #{self.to_s}>"
    end

    def path_is? path
      DEBUGGER__.compare_path(@path, path)
    end
  end

  class CatchBreakpoint < Breakpoint
    attr_reader :last_exc

    def initialize pat, cond: nil, command: nil, path: nil, owner: nil
      @pat = pat.freeze
      @key = (owner ? [:catch, @pat, owner] : [:catch, @pat]).freeze
      @last_exc = nil

      super(cond, command, path, owner: owner)
    end

    # Enabled ones in order; the list is replaced, not changed, so a hook can read it without the lock.
    @enabled = [].freeze
    ENABLED_LOCK = Mutex.new

    class << self
      attr_accessor :enabled
    end

    def setup
      @tp = TracePoint.new(:raise){|tp|
        exc = tp.raised_exception
        next if SystemExit === exc

        # All catch breakpoints see the same raise; the first serves them all.
        peers = CatchBreakpoint.enabled
        next unless peers.first.equal?(self)

        # Newest first, each stopping in turn, as v1.11.2's own TracePoints ran: a stop or command
        # can change what the next condition sees. Plain ones see nothing of it, so they share a stop.
        # A while loop: a block method would show as a frame at the stop.
        plain = []
        i = peers.size
        while (i -= 1) >= 0
          bp = peers[i]
          next unless CatchBreakpoint.enabled.include?(bp) # a stop before may have deleted it

          if bp.plain?
            plain << bp if bp.hit?(tp, exc)
            next
          end

          unless plain.empty?
            CatchBreakpoint.stop_at(tp, plain)
            plain = []
            next unless CatchBreakpoint.enabled.include?(bp)
          end
          CatchBreakpoint.stop_at(tp, [bp]) if bp.hit?(tp, exc)
        end
        CatchBreakpoint.stop_at(tp, plain) unless plain.empty?
      }
    end

    def self.stop_at tp, hits
      primary = hits.find { |bp| bp.owner.nil? } || hits.first
      ThreadClient.current.on_breakpoint(tp, primary, breakpoints: hits)
    end

    attr_reader :command

    def plain?
      !@cond && !@command
    end

    def hit? tp, exc
      return false if skip_path?(tp.path)
      return false if @cond && !safe_eval(tp.binding, @cond)
      # Module#name: the program can override `name` on its classes, even to raise.
      return false unless exc.class.ancestors.any? { |cls| @pat === M_NAME.bind_call(cls) }

      @last_exc = exc
      true
    end

    def enable
      super
      ENABLED_LOCK.synchronize do
        peers = CatchBreakpoint.enabled
        CatchBreakpoint.enabled = [*peers, self].freeze unless peers.include?(self)
      end
    end

    def disable
      ENABLED_LOCK.synchronize do
        CatchBreakpoint.enabled = CatchBreakpoint.enabled.reject { |bp| bp.equal?(self) }.freeze
      end
      super
    end

    def to_s
      "#{generate_label("Catch")} #{@pat.inspect}"
    end

    def description
      "#{@last_exc.inspect} is raised."
    end
  end

  class CheckBreakpoint < Breakpoint
    def initialize cond:, command: nil, path: nil
      @key = [:check, cond].freeze

      super(cond, command, path)
    end

    def setup
      @tp = TracePoint.new(:line){|tp|
        next if SESSION.in_subsession? # TODO: Ractor support
        next if ThreadClient.current.management?
        next if skip_path?(tp.path)

        if @cond.nil? || need_suspend?(safe_eval(tp.binding, @cond))
          suspend
        end
      }
    end

    private def need_suspend? cond_result
      map = ThreadClient.current.check_bp_fulfillment_map
      if cond_result
        if map[self]
          false
        else
          map[self] = true
        end
      else
        map[self] = false
      end
    end

    def to_s
      s = "#{generate_label("Check")}"
      s += super
      s
    end
  end

  class WatchIVarBreakpoint < Breakpoint
    def initialize ivar, object, current, cond: nil, command: nil, path: nil
      @ivar = ivar.to_sym
      @object = object
      @key = [:watch, object.object_id, @ivar].freeze

      @current = current

      super(cond, command, path)
    end

    def watch_eval(tp)
      result = @object.instance_variable_get(@ivar)
      if result != @current
        begin
          @prev = @current
          @current = result

          if (@cond.nil? || @object.instance_eval(@cond)) && !skip_path?(tp.path)
            suspend
          end
        ensure
          remove_instance_variable(:@prev)
        end
      end
    rescue Exception
      false
    end

    def setup
      @tp = TracePoint.new(:line, :return, :b_return){|tp|
        watch_eval(tp)
      }
    end

    def to_s
      value_str =
        if defined?(@prev)
          "#{@prev} -> #{@current}"
        else
          "#{@current}"
        end
      "#{generate_label("Watch")} #{@object} #{@ivar} = #{value_str}"
    end
  end

  class MethodBreakpoint < Breakpoint
    attr_reader :sig_method_name, :method, :klass, :log_message

    def initialize b, klass_name, op, method_name, cond: nil, command: nil, path: nil, owner: nil, hit_condition: nil, log_message: nil
      @sig_klass_name = klass_name
      @log_message = log_message
      @sig_op = op
      @sig_method_name = method_name
      @klass_eval_binding = b
      @override_method = false

      @klass = nil
      @method = nil
      @cond_class = nil
      @method_id = nil
      @peers = [self]
      @sig = "#{klass_name}#{op}#{method_name}".freeze
      @key = owner ? [@sig, owner].freeze : @sig

      super(cond, command, path, do_enable: false, owner: owner, hit_condition: hit_condition)
    end

    # {method definition => [bp, ...]}; each list is replaced, not changed, so a hook can read it without the lock.
    ENABLED = {}
    ENABLED_LOCK = Mutex.new

    def setup
      @tp = TracePoint.new(:call){|tp|
        # All breakpoints on a method see the same call; the first serves one stop for all.
        peers = @peers
        next unless peers.first.equal?(self)

        # Conditions first, without allocating: the caller's location is costly on a hot method.
        hits = nil
        peers.each { |bp| (hits ||= []) << bp if bp.condition_met?(tp) }
        next unless hits

        caller_location = caller_locations(2, 1).first.to_s
        hits.select! { |bp| bp.hit_at?(caller_location) }
        logs, hits = hits.partition(&:log_message)
        logs.each { |bp| bp.log(tp) } unless logs.empty? || ThreadClient.current.management?
        next if hits.empty?

        primary = hits.find { |bp| bp.owner.nil? } || hits.first
        ThreadClient.current.on_breakpoint(tp, primary, breakpoints: hits)
      }
    end

    attr_reader :command
    # This breakpoint's ENABLED list, kept here so that the hook needs no hash lookup.
    attr_writer :peers

    def condition_met? tp
      return false if @cond && !safe_eval(tp.binding, @cond)
      !@cond_class || tp.self.kind_of?(@cond_class)
    end

    def hit_at? caller_location
      !skip_path?(caller_location) && hit_counted?
    end

    def disable
      if id = @method_id
        ENABLED_LOCK.synchronize do
          rest = ENABLED.fetch(id, []).reject { |bp| bp.equal?(self) }
          rest.empty? ? ENABLED.delete(id) : ENABLED[id] = rest
          rest.each { |bp| bp.peers = rest }
          @peers = [self]
        end
        @method_id = nil
      end
      super
    end

    def eval_class_name
      return @klass if @klass
      # Without a binding, the name is a constant path from the top level.
      @klass = @klass_eval_binding ? @klass_eval_binding.eval(@sig_klass_name) : Object.const_get(@sig_klass_name)
      @klass_eval_binding = nil
      @klass
    end

    # The program can override these on its classes; the DAP reader thread must not run its code.
    MODULE_INSTANCE_METHOD = Module.instance_method(:instance_method)

    def search_method
      case @sig_op
      when '.'
        @method = M_METHOD.bind_call(@klass, @sig_method_name)
      when '#'
        @method = MODULE_INSTANCE_METHOD.bind_call(@klass, @sig_method_name)
      else
        raise "Unknown op: #{@sig_op}"
      end
    end

    def enable
      try_enable
    end

    def override klass
      sig_method_name = @sig_method_name
      klass.prepend Module.new{
        define_method(sig_method_name) do |*args, **kw, &block|
          super(*args, **kw, &block)
        end
      }
    end

    def try_enable added: false
      eval_class_name
      search_method

      begin
        retried = false

        @tp.enable(target: @method)
        DEBUGGER__.info "#{self} is activated." if added

        if @sig_op == '#'
          @cond_class = @klass if @method.owner != @klass
        else # '.'
          begin
            singleton_class = M_SINGLETON_CLASS.bind_call(@klass)
            @cond_class = singleton_class if @method.owner != singleton_class
          rescue TypeError
          end
        end

        unless @method_id
          # Taken from the owner so a subclass's or an instance's breakpoint meets its parent's; a redefinition gets a new key.
          @method_id = MODULE_INSTANCE_METHOD.bind_call(@method.owner, @method.name)
          ENABLED_LOCK.synchronize do
            peers = ENABLED[@method_id] = [*ENABLED[@method_id], self]
            peers.each { |bp| bp.peers = peers }
          end
        end

      rescue ArgumentError
        raise if retried
        retried = true

        # maybe C method
        case @sig_op
        when '.'
          begin
            override M_SINGLETON_CLASS.bind_call(@klass)
          rescue TypeError
            override M_CLASS.bind_call(@klass)
          end
        when '#'
          override @klass
        end

        # re-collect the method object after the above patch
        search_method
        @override_method = true if @method
        retry
      end
    rescue Exception
      raise unless added
    end

    def sig
      @sig
    end

    def klass_name? name
      @sig_klass_name.delete_prefix('::') == name
    end

    # The method's place, not that of the wrapper set for a C method or an attr_reader.
    def source_location
      m = @override_method ? @method&.super_method : @method
      m&.source_location
    end

    def to_s
      if @method
        loc = source_location
        "#{generate_label("Method")} #{sig}#{" at #{loc.join(':')}" if loc}"
      else
        "#{generate_label("Method (pending)")} #{sig}"
      end + super
    end
  end
end
