# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'fileutils'
require_relative 'ruby_completion'

module DEBUGGER__
  module UI_DAP
    SHOW_PROTOCOL = ENV['DEBUG_DAP_SHOW_PROTOCOL'] == '1' || ENV['RUBY_DEBUG_DAP_SHOW_PROTOCOL'] == '1'

    attr_reader :dap_line_base, :dap_column_base

    def self.map_named_page(entries, arguments, &block)
      return [] if arguments['filter'] == 'indexed'

      page = entries.lazy.drop(arguments.fetch('start', 0))
      count = arguments.fetch('count', 0)
      page = page.take(count) if count > 0
      page.map(&block).force
    end

    def self.setup debug_port
      if File.directory? '.vscode'
        dir = Dir.pwd
      else
        dir = Dir.mktmpdir("ruby-debug-vscode-")
        tempdir = true
      end

      at_exit do
        DEBUGGER__.skip_all
        FileUtils.rm_rf dir if tempdir
      end

      key = rand.to_s

      Dir.chdir(dir) do
        Dir.mkdir('.vscode') if tempdir

        # vscode-rdbg 0.0.9 or later is needed
        open('.vscode/rdbg_autoattach.json', 'w') do |f|
          f.puts JSON.pretty_generate({
            type: "rdbg",
            name: "Attach with rdbg",
            request: "attach",
            rdbgPath: File.expand_path('../../exe/rdbg', __dir__),
            debugPort: debug_port,
            localfs: true,
            autoAttach: key,
          })
        end
      end

      cmds = ['code', "#{dir}/"]
      cmdline = cmds.join(' ')
      ssh_cmdline = "code --remote ssh-remote+[SSH hostname] #{dir}/"

      STDERR.puts "Launching: #{cmdline}"
      env = ENV.delete_if{|k, h| /RUBY/ =~ k}.to_h
      env['RUBY_DEBUG_AUTOATTACH'] = key

      unless system(env, *cmds)
        DEBUGGER__.warn <<~MESSAGE
        Can not invoke the command.
        Use the command-line on your terminal (with modification if you need).

          #{cmdline}

        If your application is running on a SSH remote host, please try:

          #{ssh_cmdline}

        MESSAGE
      end
    end

    def show_protocol dir, msg
      if SHOW_PROTOCOL
        $stderr.puts "\##{Process.pid}:[#{dir}] #{msg}"
      end
    end

    # true: all localfs
    # Array: part of localfs
    # nil: no localfs
    @local_fs_map = nil

    def self.remote_to_local_path path
      case @local_fs_map
      when nil
        nil
      when true
        path
      else # Array
        @local_fs_map.each do |(remote_path_prefix, local_path_prefix)|
          if path.start_with? remote_path_prefix
            return path.sub(remote_path_prefix){ local_path_prefix }
          end
        end

        nil
      end
    end

    def self.local_to_remote_path path
      case @local_fs_map
      when nil
        nil
      when true
        path
      else # Array
        @local_fs_map.each do |(remote_path_prefix, local_path_prefix)|
          if path.start_with? local_path_prefix
            return path.sub(local_path_prefix){ remote_path_prefix }
          end
        end

        nil
      end
    end

    def self.local_fs_map_set map
      return if @local_fs_map # already setup

      case map
      when String
        @local_fs_map = map.split(',').map{|e| e.split(':').map{|path| path.delete_suffix('/') + '/'}}
      when true
        @local_fs_map = map
      when nil
        @local_fs_map = CONFIG[:local_fs_map]
      end
    end

    def dap_setup bytes
      @seq = 0
      @send_lock = Mutex.new

      show_protocol :>, bytes
      req = JSON.load(bytes)
      arguments = req['arguments'] || {}
      path_format = arguments.fetch('pathFormat', 'path')
      unless path_format == 'path'
        message = "Unsupported pathFormat #{path_format.inspect}. Use \"path\"."
        send_response req, success: false, message: message
        raise UI_ServerBase::GreetingError, message
      end

      CONFIG.set_config no_color: true
      case self
      when UI_UnixDomainServer
        # If the user specified a mapping, respect it, otherwise, make sure that no mapping is used
        UI_DAP.local_fs_map_set CONFIG[:local_fs_map] || true
      when UI_TcpServer
        # TODO: loopback address can be used to connect other FS env, like Docker containers
        # UI_DAP.local_fs_set if @local_addr.ipv4_loopback? || @local_addr.ipv6_loopback?
      end

      @dap_vscode_client = arguments['clientID'] == 'vscode'
      @dap_variable_types = arguments['supportsVariableType'] == true
      @dap_line_base = arguments['linesStartAt1'] == false ? 0 : 1
      @dap_column_base = arguments['columnsStartAt1'] == false ? 0 : 1
      @dap_line_breakpoint_ids = {}.compare_by_identity
      @dap_function_breakpoint_ids = {}.compare_by_identity
      @next_dap_breakpoint_id = 0

      # capability
      send_response(req,
             ## Supported
             supportsConfigurationDoneRequest: true,
             supportsFunctionBreakpoints: true,
             supportsConditionalBreakpoints: true,
             supportsHitConditionalBreakpoints: true,
             supportsLogPoints: true,
             supportTerminateDebuggee: true,
             supportsTerminateRequest: true,
             exceptionBreakpointFilters: [
               {
                 filter: 'any',
                 label: 'rescue any exception',
                 supportsCondition: true,
                 #conditionDescription: '',
               },
               {
                 filter: 'RuntimeError',
                 label: 'rescue RuntimeError',
                 supportsCondition: true,
                 #conditionDescription: '',
               },
             ],
             supportsExceptionFilterOptions: true,
             supportsExceptionOptions: true,
             supportsStepBack: true,
             supportsEvaluateForHovers: true,
             supportsCompletionsRequest: true,
             supportsDelayedStackTraceLoading: true,
             supportsLoadedSourcesRequest: true,
             supportsExceptionInfoRequest: true,
             supportsBreakpointLocationsRequest: true,
             supportSuspendDebuggee: true,

             ## Not for now: see "Not supported for now" in misc/dap-conformance.md
             # supportsSetVariable:
             # supportsSetExpression:
             # supportsSingleThreadExecutionRequests:
             # supportsDataBreakpoints:

             ## Possible?
             # supportsRestartFrame:
             # completionTriggerCharacters:
             # supportsModulesRequest:
             # additionalModuleColumns:
             # supportedChecksumAlgorithms:
             # supportsRestartRequest:
             # supportsValueFormattingOptions:
             # supportsTerminateThreadsRequest:
             # supportsClipboardContext:

             ## Never
             # supportsGotoTargetsRequest:
             # supportsStepInTargetsRequest:
             # supportsReadMemoryRequest:
             # supportsDisassembleRequest:
             # supportsCancelRequest:
             # supportsSteppingGranularity:
             # supportsInstructionBreakpoints:
      )
      send_event 'initialized'
      puts <<~WELCOME
        Ruby REPL: You can run any Ruby expression here.
        [experimental]
          `,COMMAND` runs `COMMAND` debug command (ex: `,info`).
          `,help` to list all debug commands.
      WELCOME
    end

    def send **kw
      if sock = @sock
        str = ThreadClient.defer_trap do
          @send_lock.synchronize do
            # Debuggee threads also send (logpoint output); seq must stay unique and in order.
            kw[:seq] = @seq += 1
            str = begin
              JSON.dump(kw)
            rescue JSON::GeneratorError, EncodingError
              # A string from the program (an exception's message, a value) is not valid UTF-8.
              JSON.dump(utf8_strings(kw))
            end
            sock.write "Content-Length: #{str.bytesize}\r\n\r\n#{str}"
            str
          end
        end
        show_protocol '<', str
      end
    rescue Errno::EPIPE, Errno::ECONNRESET => e
      $stderr.puts "#{e.inspect} rescued during sending message"
    rescue IOError
      # The reader closed the socket when the client went away.
    end

    private def utf8_strings obj
      case obj
      when String then Breakpoint.utf8(obj)
      when Hash then obj.to_h { |k, v| [k, utf8_strings(v)] }
      when Array then obj.map { |v| utf8_strings(v) }
      else obj
      end
    end

    def send_response req, success: true, message: nil, **kw
      if kw.empty?
        send type: 'response',
             command: req['command'],
             request_seq: req['seq'],
             success: success,
             message: message || (success ? 'Success' : 'Failed')
      else
        send type: 'response',
             command: req['command'],
             request_seq: req['seq'],
             success: success,
             message: message || (success ? 'Success' : 'Failed'),
             body: kw
      end
    end

    def send_event name, **kw
      if kw.empty?
        send type: 'event', event: name
      else
        send type: 'event', event: name, body: kw
      end
    end

    class RetryBecauseCantRead < Exception
    end

    def recv_request
      IO.select([@sock])

      @session.process_group.sync do
        raise RetryBecauseCantRead unless IO.select([@sock], nil, nil, 0)

        case line = @sock.gets
        when /Content-Length: (\d+)/
          b = @sock.read(2)
          raise b.inspect unless b == "\r\n"

          l = @sock.read($1.to_i)
          show_protocol :>, l
          JSON.load(l)
        when nil
          nil
        else
          raise "unrecognized line: #{line.inspect}"
        end
      end
    rescue RetryBecauseCantRead
      retry
    end

    def load_extensions req
      if exts = req.dig('arguments', 'rdbgExtensions')
        exts.each{|ext|
          require_relative "dap_custom/#{File.basename(ext)}"
        }
      end

      if scripts = req.dig('arguments', 'rdbgInitialScripts')
        scripts.each do |script|
          begin
            eval(script)
          rescue Exception => e
            puts e.message
            puts e.backtrace.inspect
          end
        end
      end
    end

    def process
      while req = recv_request
        process_request(req)
      end
    rescue Errno::ECONNRESET
    ensure
      # At exit the VM kills this thread and the session raises Terminate into it: the second
      # must not cut this short, or the client never gets terminated.
      Thread.handle_interrupt(Object => :never) do
        # Also after an error, such as a malformed frame: the next client cannot remove them.
        clear_dap_breakpoints
        # The objects its evaluations keep are freed; the next client has its own references.
        @dap_references = nil
        restore_debuggee_stdio
        send_event :terminated unless @sock.closed?
      end
    end

    def valid_exception_filter_option?(option)
      return false unless Hash === option && String === option['filterId']

      condition = option['condition']
      condition.nil? || String === condition
    end

    def valid_exception_option?(option)
      return false unless Hash === option && String === option['breakMode']
      return true unless option.key?('path')

      path = option['path']
      Array === path && path.all? do |segment|
        Hash === segment && Array === segment['names'] &&
          segment['names'].all? { |name| String === name }
      end
    end

    # Supports a subset of DAP's ExceptionOptions: a path of exactly one
    # segment whose names are exception class names, with breakMode "always".
    # Other forms are reported as unverified and register nothing.
    def process_exception_option opt
      path = opt['path']
      mode = opt['breakMode']

      if path.nil? || path.size != 1
        { verified: false, message: 'only a path of exactly one segment (exception class names) is supported' }
      elsif path[0]['negate']
        { verified: false, message: 'negated exception path segments are not supported' }
      elsif (names = path[0]['names'] || []).empty?
        { verified: false, message: 'no exception class name given' }
      elsif mode != 'always'
        # Ruby cannot tell at raise time whether the exception will be rescued.
        { verified: false, message: "breakMode #{mode.inspect} is not supported (only \"always\")" }
      else
        bps = names.map{|name|
          SESSION.add_catch_breakpoint name, owner: @sock
        }
        if bps.all?
          { verified: true, message: bps.map(&:inspect).join(', ') }
        else
          { verified: false, message: 'Could not set every requested exception breakpoint' }
        end
      end
    end

    def process_request req
      raise "not a request: #{req.inspect}" unless req['type'] == 'request'
      args = req.dig('arguments')

      case req['command']

      ## boot/configuration
      when 'launch'
        send_response req
        # `launch` runs on debuggee on the same file system
        UI_DAP.local_fs_map_set req.dig('arguments', 'localfs') || req.dig('arguments', 'localfsMap') || true
        @nonstop = true

        capture_debuggee_stdio
        load_extensions req

      when 'attach'
        send_response req
        UI_DAP.local_fs_map_set req.dig('arguments', 'localfs') || req.dig('arguments', 'localfsMap')

        if req.dig('arguments', 'nonstop') == true
          @nonstop = true
        else
          @nonstop = false
        end

        capture_debuggee_stdio
        load_extensions req

      when 'configurationDone'
        send_response req

        if @nonstop
          enqueue 'continue'
        else
          # Under the lock: an event for a stop that ended meanwhile would tell the client it is stopped.
          @session.synchronize_stops do
            if tc = SESSION.serving_thread_client
              send_stopped reason: 'pause', threadId: tc.id, allThreadsStopped: true
            end
          end
        end

      when 'setBreakpoints'
        set_dap_line_breakpoints(req, args)

      when 'setFunctionBreakpoints'
        set_dap_function_breakpoints(req, args)

      when 'setExceptionBreakpoints'
        if Hash === args
          filters = args['filters']
          filter_options = args.fetch('filterOptions', [])
          exception_options = args.fetch('exceptionOptions', [])
        end
        unless Array === filters && filters.all? { |id| String === id } &&
               Array === filter_options && filter_options.all? { |opt| valid_exception_filter_option?(opt) } &&
               Array === exception_options && exception_options.all? { |opt| valid_exception_option?(opt) }
          return send_response req, success: false, message: 'Invalid exception breakpoint arguments'
        end

        process_filter = ->(filter_id, cond = nil) {
          bp =
            case filter_id
            when 'any'
              SESSION.add_catch_breakpoint 'Exception', cond: cond, owner: @sock
            when 'RuntimeError'
              SESSION.add_catch_breakpoint 'RuntimeError', cond: cond, owner: @sock
            else
              nil
            end
          {
            verified: !bp.nil?,
            message: bp.inspect,
          }
        }

        SESSION.synchronize_line_breakpoints do
          SESSION.clear_breakpoints(@sock) { |bp| bp.is_a?(CatchBreakpoint) }

          breakpoints = filters.map {|filter_id|
            process_filter.call(filter_id)
          }

          breakpoints += filter_options.map{|bp_info|
            process_filter.call(bp_info['filterId'], bp_info['condition'])
          }

          breakpoints += exception_options.map{|opt|
            process_exception_option opt
          }

          send_response req, breakpoints: breakpoints
        end

      when 'disconnect'
        args = {} if args.nil?
        unless Hash === args
          return send_response req, success: false, message: 'disconnect arguments must be an object'
        end

        terminate = args.fetch("terminateDebuggee", false)
        unless terminate == true || terminate == false
          return send_response req, success: false, message: 'terminateDebuggee must be a boolean'
        end

        suspend = args.fetch("suspendDebuggee", false)
        unless suspend == true || suspend == false
          return send_response req, success: false, message: 'suspendDebuggee must be a boolean'
        end

        clear_dap_breakpoints
        restore_debuggee_stdio
        send_response req

        if SESSION.in_subsession?
          if terminate
            enqueue 'kill!'
          elsif suspend
            enqueue UI_ServerBase::KEEP_SUSPENDED
          else
            enqueue 'continue'
          end
        else
          if terminate
            @after_disconnect = 'kill!'
            pause
          elsif suspend
            @after_disconnect = UI_ServerBase::KEEP_SUSPENDED
            pause
          end
        end

      ## control
      when 'continue'
        # Resumes every thread, so any threadId: without thread events, the client's may have ended.
        enqueue_at_stop req.merge(dap_stop_id: @announced_stop_id)
      when 'pause'
        # Process-wide, so any threadId: without thread events, the client's may have ended.
        send_response req
        pause
      when 'next', 'stepIn', 'stepOut', 'stepBack'
        enqueue_at_stop req.merge(dap_stop_id: @announced_stop_id)
      when 'terminate'
        send_response req
        exit
      when 'reverseContinue'
        send_response req,
                      success: false, message: 'cancelled',
                      result: "Reverse Continue is not supported. Only \"Step back\" is supported."
      ## query
      when 'loadedSources'
        send_response req, sources: dap_loaded_sources
      when 'breakpointLocations'
        dap_breakpoint_locations req, args
      when 'threads'
        send_response req, threads: SESSION.managed_thread_clients.map{|tc|
          { id: tc.id,
            name: tc.name,
          }
        }

      when 'evaluate'
        expr = args['expression'] if Hash === args
        unless String === expr
          return send_response req, success: false, message: 'evaluate requires an expression string'
        end

        if /\A\s*,(.+)\z/ =~ expr
          dbg_expr = $1.strip
          dbg_expr.split(';;') { |cmd| enqueue cmd }

          send_response req,
                        result: "(rdbg:command) #{dbg_expr}",
                        variablesReference: 0
        else
          enqueue_at_stop req
        end
      when 'stackTrace',
           'scopes',
           'variables',
           'source',
           'completions',
           'exceptionInfo'
        enqueue_at_stop req

      else
        if respond_to? mid = "custom_dap_request_#{req['command']}"
          __send__ mid, req
        else
          send_response req, success: false, message: 'Unsupported request'
        end
      end
    end

    # Every message to the session goes in with the stops locked, so that #stops_left keeps the order.
    def enqueue msg
      @session.synchronize_stops { @q_msg << msg }
    end

    # A request for the stop served: failed at once while the program runs, and by #stops_left if the stop
    # ends before the session reads it.
    private def enqueue_at_stop req
      queued = @session.synchronize_stops do
        @q_msg << req if @session.in_subsession?
      end
      send_response req, success: false, message: 'notStopped' unless queued
    end

    # The stop whose stopped event went out last; continue and step act only on it.  Set after the event is
    # written, so that a request read meanwhile fails rather than acts on a stop not yet told.
    private def send_stopped **body
      send_event 'stopped', **body
      @announced_stop_id = @session.current_stop_id
    end

    ## called by the SESSION thread

    def stops_left
      return unless q = @q_msg
      msgs = []
      msgs << q.pop until q.empty?
      msgs.each do |msg|
        if Hash === msg
          send_response msg, success: false, message: 'notStopped'
        else
          q << msg
        end
      end
    end

    def respond req, res
      case req['command']
      when 'stackTrace'
        if dap_line_base == 0 || dap_column_base == 0
          res[:stackFrames]&.each do |frame|
            frame[:line] -= 1 if dap_line_base == 0 && frame[:line] > 0
            frame[:column] -= 1 if dap_column_base == 0
          end
        end
      when 'completions'
        if @dap_vscode_client || dap_column_base == 0
          # The VS Code Debug Console always uses a zero-based start offset.
          res[:targets]&.each { |target| target[:start] -= 1 }
        end
      when 'variables'
        res[:variables]&.each { |variable| variable.delete(:type) } unless @dap_variable_types
      when 'evaluate'
        res.delete(:type) unless @dap_variable_types
      end
      send_response(req, **res)
    end

    # A DAP client has no way to answer, so answer no: every question asks
    # before removing something.
    def ask prompt
      puts "#{prompt.strip} -- can not be answered through DAP; nothing is done."
      'n'
    end

    DEBUGGER_LIB_DIR = File.join(__dir__, '')

    # The files loaded while debugging, and the files required before the debugger started.
    private def dap_loaded_sources
      # $LOADED_FEATURES also names features built into Ruby, such as "thread.rb".
      required = $LOADED_FEATURES.select { |path| path.end_with?('.rb') && File.absolute_path?(path) && File.exist?(path) }
      paths = SESSION.loaded_source_paths | required
      paths.reject { |path| path.start_with?(DEBUGGER_LIB_DIR) }.map do |path|
        {name: File.basename(path), path: UI_DAP.remote_to_local_path(path) || path}
      end
    end

    def puts result = ""
      # STDERR.puts "puts: #{result}"
      send_event 'output', category: 'console', output: "#{result&.chomp}\n"
    end

    def capture_debuggee_stdio
      return if @stdio_captured

      @original_stdout = $stdout
      @original_stderr = $stderr

      @stdout_reader, @stdout_writer = IO.pipe
      @stderr_reader, @stderr_writer = IO.pipe

      @stdout_writer.sync = true
      @stderr_writer.sync = true

      $stdout = @stdout_writer
      $stderr = @stderr_writer
      @stdio_captured = true

      @stdout_monitor = start_monitor_thread(@stdout_reader, 'stdout')
      @stderr_monitor = start_monitor_thread(@stderr_reader, 'stderr')
    end

    def restore_debuggee_stdio
      return unless @stdio_captured

      $stdout = @original_stdout if @original_stdout
      $stderr = @original_stderr if @original_stderr

      [@stdout_writer, @stderr_writer]
        .filter { |writer| !writer&.closed? }
        .each(&:close)

      [@stdout_monitor, @stderr_monitor].each { |monitor| monitor&.join }
      [@stdout_reader, @stderr_reader].each { |reader| reader&.close unless reader&.closed? }

      @stdio_captured = false
    end

    private

    def start_monitor_thread(reader, category)
      Thread.new do
        reader.each_line do |line|
          send_event 'output', category: category, output: line
        end
      rescue IOError, Errno::EBADF
        # Pipe closed, exit gracefully
      end
    end

    public

    def ignore_output_on_suspend?
      true
    end

    def dap_references
      @dap_references ||= DAPReferences.new
    end

    private def clear_dap_breakpoints
      SESSION.synchronize_line_breakpoints do
        SESSION.clear_breakpoints(@sock)
        @dap_line_breakpoint_ids.clear
        @dap_function_breakpoint_ids.clear
      end
    end

    private def set_dap_line_breakpoints(req, args)
      source = args['source'] if Hash === args
      requested_path = source['path'] if Hash === source
      breakpoints = args['breakpoints'] if Hash === args
      unless Array === breakpoints && breakpoints.all? { |bp|
        Hash === bp && Integer === bp['line'] && bp['line'] >= dap_line_base && dap_conditions_valid?(bp) &&
          (bp['logMessage'].nil? || String === bp['logMessage'])
      }
        return send_response req, success: false, message: 'Invalid line breakpoint arguments'
      end

      path = UI_DAP.local_to_remote_path(requested_path) if String === requested_path
      unless path
        message = "#{requested_path} could not be located; specify source location in launch.json with \"localfsMap\" or \"localfs\""
        return send_response req, breakpoints: breakpoints.map { {verified: false, message: message} }
      end

      # Send the response before a load can publish a change for its IDs.
      SESSION.synchronize_line_breakpoints do
        SESSION.clear_line_breakpoints path, owner: @sock
        @dap_line_breakpoint_ids.delete_if { |bp, _| bp.deleted? }

        results = breakpoints.map do |spec|
          line = spec['line'] - dap_line_base + 1
          hit_condition, error = dap_hit_condition(spec)
          next error if error

          log_message = spec['logMessage'] unless spec['logMessage']&.empty?
          bp = SESSION.add_line_breakpoint(path, line, cond: spec['condition'], hit_condition: hit_condition, log_message: log_message, owner: @sock)
          if LineBreakpoint === bp
            id = @next_dap_breakpoint_id += 1
            @dap_line_breakpoint_ids[bp] = id
            dap_line_breakpoint(bp, id)
          else
            {verified: false, message: 'Could not set a breakpoint at this location'}
          end
        end
        send_response req, breakpoints: results
      end
    end

    private def dap_breakpoint_locations(req, args)
      source = args['source'] if Hash === args
      requested_path = source['path'] if Hash === source
      first = args['line'] if Hash === args
      last = args.fetch('endLine', first) if Hash === args
      unless String === requested_path && Integer === first && first >= dap_line_base && Integer === last && last >= first
        return send_response req, success: false, message: 'Invalid breakpoint location arguments'
      end

      lines =
        begin
          path = UI_DAP.local_to_remote_path(requested_path)
          path ? LineBreakpoint.stop_lines(SESSION.resolve_path(path), first - dap_line_base + 1, last - dap_line_base + 1) : []
        rescue SyntaxError, SystemCallError, ArgumentError # an unknown encoding in the magic comment
          []
        end
      send_response req, breakpoints: lines.map { |line| {line: line - 1 + dap_line_base} }
    end

    private def dap_conditions_valid?(spec)
      (spec['condition'].nil? || String === spec['condition']) &&
        (spec['hitCondition'].nil? || String === spec['hitCondition'])
    end

    # Returns [hit_condition, nil], or [nil, an unverified result] if it cannot be parsed.
    private def dap_hit_condition(spec)
      str = spec['hitCondition']
      return [nil, nil] if str.nil? || str.strip.empty?

      if hit_condition = Breakpoint.parse_hit_condition(str)
        [hit_condition, nil]
      else
        [nil, {verified: false, message: "#{str.inspect} is not a hit condition like 3 (the 3rd hit), >= 3 or % 3 (every 3rd hit)"}]
      end
    end

    DAP_CONSTANT_PATH = /(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*/
    # Foo#bar, Foo.bar, or Foo::bar (a singleton method, as Ruby calls it).
    DAP_FUNCTION_NAME = /\A\s*(#{DAP_CONSTANT_PATH})(?:([.#])(\S+)|::([a-z_]\w*[?!=]?))\s*\z/

    private def set_dap_function_breakpoints(req, args)
      breakpoints = args['breakpoints'] if Hash === args
      unless Array === breakpoints && breakpoints.all? { |bp|
        Hash === bp && String === bp['name'] && dap_conditions_valid?(bp)
      }
        return send_response req, success: false, message: 'Invalid function breakpoint arguments'
      end

      SESSION.synchronize_line_breakpoints do
        SESSION.clear_breakpoints(@sock) { |bp| MethodBreakpoint === bp }
        @dap_function_breakpoint_ids.clear

        results = breakpoints.map do |spec|
          unless m = DAP_FUNCTION_NAME.match(spec['name'])
            next {verified: false, message: "#{spec['name'].inspect} is not a method name like Foo#bar (instance method) or Foo.bar (singleton method)"}
          end
          op, method_name = m[4] ? ['.', m[4]] : [m[2], m[3]]
          hit_condition, error = dap_hit_condition(spec)
          next error if error

          bp = if dap_constant_loaded?(m[1])
                 SESSION.add_method_breakpoint(m[1], op, method_name, cond: spec['condition'], hit_condition: hit_condition, owner: @sock)
               else
                 # Pending: enabled by the method_added tracker once the class is loaded.
                 Session.activate_method_added_trackers
                 SESSION.add_bp MethodBreakpoint.new(nil, m[1], op, method_name, cond: spec['condition'], hit_condition: hit_condition, owner: @sock)
               end
          if bp
            id = @next_dap_breakpoint_id += 1
            @dap_function_breakpoint_ids[bp] = id
            dap_function_breakpoint(bp, id)
          else
            {verified: false, message: "Could not set a breakpoint on #{spec['name']}"}
          end
        end
        send_response req, breakpoints: results
      end
    end

    # Without running the program's code: loading an autoload here can deadlock
    # with a stopped thread that is loading it, and const_missing is user code too.
    private def dap_constant_loaded? path
      path.sub(/\A::/, '').split('::').inject(Object) do |mod, name|
        return false unless Module === mod && MODULE_CONST_DEFINED.bind_call(mod, name) && !MODULE_AUTOLOAD_P.bind_call(mod, name)
        MODULE_CONST_GET.bind_call(mod, name)
      end
      true
    end

    # The program can override these on its classes; the reader thread must not run its code.
    MODULE_CONST_DEFINED = Module.instance_method(:const_defined?)
    MODULE_AUTOLOAD_P = Module.instance_method(:autoload?)
    MODULE_CONST_GET = Module.instance_method(:const_get)

    private def dap_function_breakpoint(bp, id)
      if bp.enabled?
        res = {id: id, verified: true}
        path, line = bp.source_location
        if line && (local_path = UI_DAP.remote_to_local_path(path))
          res[:source] = {name: File.basename(local_path), path: local_path}
          res[:line] = line - 1 + dap_line_base
        end
        res
      else
        {id: id, verified: false, message: "#{bp.sig} is not defined yet (the class name is resolved at the top level)"}
      end
    end

    private def dap_line_breakpoint(bp, id)
      if bp&.iseq && bp.enabled?
        {id: id, verified: true, line: bp.line - 1 + dap_line_base}
      else
        {id: id, verified: false}
      end
    end

    def event type, *args
      case type
      when :subsession_entered, :subsession_leaving, :replay_position_changed
        @dap_references&.invalidate_stop
      when :load
        file_path, reloaded = *args

        if file_path
          send_event 'loadedSource',
                     reason: (reloaded ? :changed : :new),
                     source: {
                       path: file_path,
                     }
        end
      when :method_breakpoint_enabled
        bp, = args
        if id = @dap_function_breakpoint_ids&.[](bp)
          send_event 'breakpoint', reason: 'changed', breakpoint: dap_function_breakpoint(bp, id)
        end
      when :logpoint_output
        bp, text = args
        body = {category: 'console', output: "#{text}\n"}
        path, line = bp.is_a?(LineBreakpoint) ? [bp.path, bp.line] : bp.source_location
        if path && (local_path = UI_DAP.remote_to_local_path(path))
          body[:source] = {name: File.basename(local_path), path: local_path}
          body[:line] = line - 1 + dap_line_base
        end
        send_event 'output', **body
        # A logpoint in a busy loop sends again at once: let the reader take the lock to answer a request.
        Thread.pass
      when :line_breakpoint_changed
        previous, bp = args
        if id = @dap_line_breakpoint_ids&.delete(previous)
          @dap_line_breakpoint_ids[bp] = id if bp
          send_event 'breakpoint', reason: 'changed', breakpoint: dap_line_breakpoint(bp, id)
        end
      when :suspend_bp
        _i, bp, tid, breakpoints = *args
        if bp.kind_of?(CatchBreakpoint)
          reason = 'exception'
          text = bp.description
        else
          reason = 'breakpoint'
          text = bp ? bp.description : 'temporary bp'
        end

        body = {reason: reason, description: text, text: text, threadId: tid, allThreadsStopped: true}
        ids = breakpoints&.filter_map { |hit|
          @dap_line_breakpoint_ids&.[](hit) || @dap_function_breakpoint_ids&.[](hit)
        }
        body[:hitBreakpointIds] = ids if ids && !ids.empty?
        send_stopped(**body)
      when :suspend_trap
        _sig, tid = *args
        send_stopped reason: 'pause', threadId: tid, allThreadsStopped: true
      when :suspended
        tid, = *args
        send_stopped reason: 'step', threadId: tid, allThreadsStopped: true
      when :stop_resumed
        tid, = *args
        send_stopped reason: 'pause', threadId: tid, allThreadsStopped: true
      when :auto_continued
        tid, = *args
        send_event 'continued', threadId: tid, allThreadsContinued: true
      end
    end
  end

  class DAPReferences
    def initialize
      @frame_ids = {}
      @frames = {}
      @stop_variables = {1 => [:globals]}
      @evaluation_variables = {}
      @next_frame_id = 0
      @next_variable_id = 1
    end

    # At each enter and leave of a stop, nested ones too: a frame named by depth is another frame there.
    def invalidate_stop
      @frame_ids.clear
      @frames.clear
      @stop_variables.replace(1 => [:globals])
    end

    def frame(id)
      @frames[id]
    end

    def frame_id(thread_id, depth)
      frame = [thread_id, depth]
      @frame_ids[frame] ||= begin
        id = @next_frame_id += 1
        @frames[id] = frame
        id
      end
    end

    def variable(id)
      @stop_variables[id] || @evaluation_variables[id]
    end

    def register_scope(frame_id)
      register(@stop_variables, [:scope, frame_id])
    end

    def register_variables(variables, thread_id, parent_id: nil)
      raise thread_id.inspect unless thread_id.kind_of?(Integer)

      references = @evaluation_variables.key?(parent_id) ? @evaluation_variables : @stop_variables
      variables.each { |variable| register_object(variable, thread_id, references) }
    end

    def register_evaluation(result, thread_id)
      register_object(result, thread_id, @evaluation_variables)
    end

    private

    def register_object(variable, thread_id, references)
      return unless variable.key?(:dap_object)

      object = variable.delete(:dap_object)
      variable[:variablesReference] = register(references, [:variable, thread_id, object])
    end

    def register(references, reference)
      id = @next_variable_id += 1
      references[id] = reference
      id
    end
  end

  class Session
    include GlobalVariablesHelper

    private def dap_references
      @ui.dap_references
    end

    def find_waiting_tc id
      @th_clients.each{|th, tc|
        return tc if tc.id == id && stopped_thread_client?(tc)
      }
      return nil
    end

    def fail_response req, **kw
      @ui.respond req, success: false, **kw
      return :retry
    end

    def process_protocol_request req
      case req['command']
      when 'continue'
        return fail_response req, message: 'notStopped' unless req[:dap_stop_id] == current_stop_id

        cancel_auto_continue
        @ui.respond req, allThreadsContinued: true
        leave_subsession :continue
      when 'next', 'stepIn', 'stepOut', 'stepBack'
        process_dap_step req

      when 'stackTrace'
        tid = req.dig('arguments', 'threadId')

        if tc = find_waiting_tc(tid)
          request_tc [:dap, :backtrace, req], tc
        else
          fail_response req
        end
      when 'exceptionInfo'
        tid = req.dig('arguments', 'threadId')

        if tc = find_waiting_tc(tid)
          request_tc [:dap, :exception_info, req], tc
        else
          fail_response req
        end
      when 'scopes'
        frame_id = req.dig('arguments', 'frameId')
        if frame = dap_references.frame(frame_id)
          tid, fid = frame
          if tc = find_waiting_tc(tid)
            request_tc [:dap, :scopes, req, fid], tc
          else
            fail_response req
          end
        else
          fail_response req
        end
      when 'variables'
        arguments = req['arguments'] || {}
        valid_page = %w[start count].all? do |key|
          value = arguments.fetch(key, 0)
          Integer === value && value.between?(0, 0xffff_ffff)
        end
        unless valid_page
          return fail_response req, message: 'start and count must be unsigned 32-bit integers'
        end

        varid = req.dig('arguments', 'variablesReference')
        if ref = dap_references.variable(varid)
          case ref[0]
          when :globals
            vars = UI_DAP.map_named_page(safe_global_variables.sort, arguments) do |name|
              begin
                gv = eval(name.to_s)
              rescue Exception => e
                gv = e.inspect
              end
              {
                name: name,
                value: gv.inspect,
                type: (gv.class.name || gv.class.to_s),
                variablesReference: 0,
              }
            end

            @ui.respond req, {
              variables: vars,
            }
            return :retry

          when :scope
            frame_id = ref[1]
            tid, fid = dap_references.frame(frame_id)

            if tc = find_waiting_tc(tid)
              request_tc [:dap, :scope, req, fid], tc
            else
              fail_response req
            end

          when :variable
            tid, object = ref[1], ref[2]

            if tc = find_waiting_tc(tid)
              request_tc [:dap, :variable, req, object], tc
            else
              fail_response req
            end
          else
            raise "Unknown type: #{ref.inspect}"
          end
        else
          fail_response req
        end
      when 'evaluate'
        arguments = req.fetch('arguments')
        if arguments.key?('frameId')
          tid, fid = dap_references.frame(arguments['frameId'])
          unless tc = find_waiting_tc(tid)
            return fail_response req, message: 'Invalid or unavailable frameId'
          end
          @tc = tc
        end
        request_evaluation [:dap, :evaluate, req, fid, arguments['expression'], arguments['context']]
      when 'source'
        ref = req.dig('arguments', 'sourceReference')
        if src = @src_map[ref]
          @ui.respond req, content: src.join("\n")
        else
          fail_response req, message: 'not found...'
        end
        return :retry

      when 'completions'
        arguments = req['arguments']
        unless Hash === arguments
          return fail_response req, message: 'Invalid completion arguments'
        end

        if arguments.key?('frameId')
          tid, fid = dap_references.frame(arguments['frameId'])
          unless tc = find_waiting_tc(tid)
            return fail_response req, message: 'Invalid or unavailable frameId'
          end
        else
          tc = @tc
        end

        text = arguments['text']
        line_base = @ui.dap_line_base
        column_base = @ui.dap_column_base
        line = arguments.fetch('line', line_base)
        column = arguments['column']
        unless String === text && Integer === line && line >= line_base && Integer === column && column >= column_base
          return fail_response req, message: 'Expected text and valid line and column numbers'
        end

        line_index = line - line_base
        lines = text.empty? ? [''] : text.split("\n", -1)
        return fail_response req, message: 'Completion line is outside text' if line_index >= lines.size

        line_text = lines[line_index].encode(Encoding::UTF_16LE)
        column_offset = [column - column_base, line_text.bytesize / 2].min
        prefix = line_text.byteslice(0, column_offset * 2)
        return fail_response req, message: 'Completion column splits a UTF-16 character' unless prefix.valid_encoding?

        line_offset = lines.take(line_index).sum { |previous| previous.encode(Encoding::UTF_16LE).bytesize / 2 + 1 }
        # With the lines before the cursor: the type completor reads them, as `y = list\ny.fi`.
        before = (lines.take(line_index) << prefix.encode(Encoding::UTF_8)).join("\n")
        # The stopped thread computes the candidates (see RubyCompletion).
        RubyCompletion.prepare
        request_tc [:dap, :completions, req, fid, before, line_offset + column_offset], tc
      else
        if respond_to? mid = "custom_dap_request_#{req['command']}"
          __send__ mid, req
        else
          raise "Unknown request: #{req.inspect}"
        end
      end
    end

    def process_dap_step(req)
      return fail_response req, message: 'notStopped' unless req[:dap_stop_id] == current_stop_id
      command = req['command']
      arguments = req['arguments']
      # Without thread events the client's id may name a thread that is not stopped (v1.11.2 ignored it).
      tc = (find_waiting_tc(arguments['threadId']) if Hash === arguments) || @tc
      return fail_response req, message: 'notStopped' unless tc

      if command == 'stepBack'
        return fail_response req, message: 'cancelled' unless tc.recorder&.can_step_back?

        @tc = tc
        @ui.respond req, {}
        request_tc [:step, :back]
      else
        check_postmortem
        type = { 'next' => :next, 'stepIn' => :in, 'stepOut' => :finish }.fetch(command)
        @tc = tc
        cancel_auto_continue
        @ui.respond req, {}
        step_command type, nil
      end
    rescue PostmortemError
      label = command == 'next' ? 'Next' : command
      fail_response req, message: 'postmortem mode', result: "'#{label}' is not supported while postmortem mode"
    end

    def process_protocol_result args
      # puts({dap_event: args}.inspect)
      type, req, result = args

      case type
      when :backtrace
        tid = req.dig('arguments', 'threadId')
        result[:stackFrames].each{|fi|
          fi[:id] = dap_references.frame_id(tid, fi[:id])
          if fi[:source]
            if src = fi[:source][:sourceReference]
              src_id = @src_map.size + 1
              @src_map[src_id] = src
              fi[:source][:sourceReference] = src_id
            else
              fi[:source][:sourceReference] = 0
            end
          end
        }
        @ui.respond req, result
      when :exception_info
        if message = result[:error]
          fail_response req, message: message
        else
          @ui.respond req, result
        end
      when :scopes
        frame_id = req.dig('arguments', 'frameId')
        local_scope = result[:scopes].first
        local_scope[:variablesReference] = dap_references.register_scope(frame_id)
        @ui.respond req, result
      when :scope
        tid = result.delete :tid
        dap_references.register_variables(result[:variables], tid)
        @ui.respond req, result
      when :variable
        tid = result.delete :tid
        if message = result.delete(:message)
          @ui.respond req, success: false, message: message
        else
          parent_id = req.dig('arguments', 'variablesReference')
          dap_references.register_variables(result[:variables], tid, parent_id: parent_id)
          @ui.respond req, result
        end
      when :evaluate
        message = result.delete :message
        if message
          @ui.respond req, success: false, message: message
        else
          tid = result.delete :tid
          dap_references.register_evaluation(result, tid)
          @ui.respond req, result
        end
      when :completions
        @ui.respond req, result
      else
        if respond_to? mid = "custom_dap_request_event_#{type}"
          __send__ mid, req, result
        else
          raise "unsupported: #{args.inspect}"
        end
      end
    end
  end

  class NaiveString
    attr_reader :str
    def initialize str
      @str = str
    end
  end

  class ThreadClient
    MAX_LENGTH = 180

    def value_inspect obj, short: true
      # TODO: max length should be configuarable?
      str = DEBUGGER__.safe_inspect obj, short: short, max_length: MAX_LENGTH

      if str.encoding == Encoding::UTF_8
        str.scrub
      else
        str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    end

    def dap_eval b, expr, _context, prompt: '(repl_eval)'
      begin
        tp_allow_reentry do
          b.eval(expr.to_s, prompt)
        end
      rescue Exception => e
        e
      end
    end

    MODULE_TO_S = Module.instance_method(:to_s)

    # Subclasses can override these; the Variables view must not call user code.
    HASH_EACH_PAIR = Hash.instance_method(:each_pair)
    HASH_SIZE = Hash.instance_method(:size)
    STRUCT_EACH_PAIR = Struct.instance_method(:each_pair)
    STRUCT_SIZE = Struct.instance_method(:size)
    STRING_LENGTH = String.instance_method(:length)
    STRING_ENCODING = String.instance_method(:encoding)
    MODULE_ANCESTORS = Module.instance_method(:ancestors)
    RANGE_BEGIN = Range.instance_method(:begin)
    RANGE_END = Range.instance_method(:end)
    ARRAY_SIZE = Array.instance_method(:size)
    ARRAY_AT = Array.instance_method(:at)

    # The class's own name and to_s can be overridden to return anything.
    private def dap_exception_class_name exc
      klass = M_CLASS.bind_call(exc)
      M_NAME.bind_call(klass) || MODULE_TO_S.bind_call(klass)
    end

    # Exception#message can be overridden, and it can raise.
    private def dap_exception_message exc
      exc.message.to_s
    rescue Exception => e
      "(#{e.class} raised by #message)"
    end

    # Exception#backtrace and #cause can be overridden too.
    private def dap_exception_backtrace exc
      Array(exc.backtrace).join("\n")
    rescue Exception => e
      "(#{e.class} raised by #backtrace)"
    end

    private def dap_exception_cause exc
      cause = exc.cause
      Exception === cause ? cause : nil
    rescue Exception
      nil
    end

    MAX_EXCEPTION_CAUSES = 10

    # The cause chain is nested as innerException. The depth limit covers a #cause that makes a new one each call.
    private def dap_exception_details exc, seen = {}.compare_by_identity
      seen[exc] = true
      name = dap_exception_class_name(exc)
      details = {
        message: dap_exception_message(exc),
        typeName: name.split('::').last,
        fullTypeName: name,
        stackTrace: dap_exception_backtrace(exc),
      }
      if seen.size <= MAX_EXCEPTION_CAUSES && (cause = dap_exception_cause(exc)) && !seen[cause]
        details[:innerException] = [dap_exception_details(cause, seen)]
      end
      details
    end

    def process_dap args
      # pp tc: self, args: args
      type = args.shift
      req = args.shift

      case type
      when :backtrace
        start_frame = req.dig('arguments', 'startFrame') || 0
        levels = req.dig('arguments', 'levels') || 0
        total_frames = 0
        frames = []
        @target_frames.each_with_index do |frame, i|
          path = frame.realpath || frame.path
          next if skip_path?(path) && !SESSION.stop_stepping?(path, frame.location.lineno)

          visible_index = total_frames
          total_frames += 1
          next if visible_index < start_frame || (levels > 0 && frames.size == levels)

          source_name = path ? File.basename(path) : frame.location.to_s

          local_path = UI_DAP.remote_to_local_path(path) if path && File.exist?(path)
          ref = frame.file_lines unless local_path

          frames << {
            id: i, # id is refilled by SESSION
            name: frame.name,
            line: frame.location.lineno,
            column: 1,
            source: {
              name: source_name,
              path: (local_path || path),
              sourceReference: ref,
            },
          }
        end

        event! :protocol_result, :backtrace, req, {
          stackFrames: frames,
          totalFrames: total_frames,
        }
      when :exception_info
        frame = @target_frames&.first
        if frame&.has_raised_exception
          exc = frame.raised_exception
          event! :protocol_result, :exception_info, req, {
            exceptionId: dap_exception_class_name(exc),
            description: dap_exception_message(exc),
            breakMode: @postmortem ? 'unhandled' : 'always',
            details: dap_exception_details(exc),
          }
        else
          event! :protocol_result, :exception_info, req, error: 'The thread did not stop at an exception'
        end
      when :scopes
        fid = args.shift
        frame = get_frame(fid)

        event! :protocol_result, :scopes, req, scopes: [{
          name: 'Local variables',
          presentationHint: 'locals',
          # variablesReference: N, # filled by SESSION
          namedVariables: collect_locals(frame).size,
          indexedVariables: 0,
          expensive: false,
        }, {
          name: 'Global variables',
          presentationHint: 'globals',
          variablesReference: 1, # GLOBAL
          namedVariables: safe_global_variables.size,
          indexedVariables: 0,
          expensive: false,
        }]
      when :scope
        fid = args.shift
        frame = get_frame(fid)
        vars = UI_DAP.map_named_page(collect_locals(frame), req.fetch('arguments')) do |var, val|
          variable(var, val)
        end

        event! :protocol_result, :scope, req, variables: vars, tid: self.id
      when :variable
        obj = args.shift
        arguments = req.fetch('arguments')
        begin
          if Array === obj
            vars = array_variables(obj, arguments)
          else
            vars = UI_DAP.map_named_page(enum_for(:each_named_child, obj), arguments) do |name, value|
              variable(name, value)
            end
          end
        rescue Exception => e
          message = "#{dap_exception_class_name(e)}: #{e.message}" rescue 'Error'
          event! :protocol_result, :variable, req, message: message, tid: self.id
        else
          event! :protocol_result, :variable, req, variables: vars, tid: self.id
        end

      when :evaluate
        fid, expr, context = args
        frame = get_frame(fid) unless fid.nil?
        b = fid.nil? ? TOPLEVEL_BINDING : frame&.eval_binding
        message = nil

        if b
          special_local_variables frame do |name, var|
            b.local_variable_set(name, var) if /\%/ !~ name
          end

          case context
          when nil, 'repl', 'watch', 'variables'
            result = dap_eval b, expr, context, prompt: '(DEBUG CONSOLE)'
          when 'hover'
            case expr
            when /\A\@\S/
              begin
                result = M_INSTANCE_VARIABLE_GET.bind_call(b.receiver, expr)
              rescue NameError
                message = "Error: Not defined instance variable: #{expr.inspect}"
              end
            when /\A\$\S/
              safe_global_variables.each{|gvar|
                if gvar.to_s == expr
                  result = eval(gvar.to_s)
                  break false
                end
              } and (message = "Error: Not defined global variable: #{expr.inspect}")
            when /\Aself$/
              result = b.receiver
            when /(\A((::[A-Z]|[A-Z])\w*)+)/
              unless result = search_const(b, $1)
                message = "Error: Not defined constants: #{expr.inspect}"
              end
            else
              begin
                result = b.local_variable_get(expr)
              rescue NameError
                # try to check method
                if M_RESPOND_TO_P.bind_call(b.receiver, expr, include_all: true)
                  result = M_METHOD.bind_call(b.receiver, expr)
                else
                  message = "Error: Can not evaluate: #{expr.inspect}"
                end
              end
            end
          else
            message = "Error: unknown context: #{context}"
          end
        else
          message = 'Error: Can not evaluate on this frame'
        end

        evaluated = evaluate_result(result)
        event! :protocol_result, :evaluate, req, message: message, tid: self.id, **evaluated

      when :completions
        fid, text, cursor_offset = args
        b = fid.nil? ? TOPLEVEL_BINDING : get_frame(fid)&.binding
        word = text[/[^\s{]+\z/]
        words = b && word ? debugger_internal { RubyCompletion.candidates(text.delete_suffix(word), word, b) } : []

        targets = debugger_internal { words.map{|phrase|
          detail = nil

          if /\b([_a-zA-Z]\w*[!\?]?)\z/ =~ phrase
            w = $1
          else
            w = phrase
          end

          begin
            v = b.local_variable_get(w)
            detail ="(variable: #{value_inspect(v)})"
          rescue NameError
          end

          receiver_prefix = phrase.delete_suffix(w)
          replacement = word.delete_prefix(receiver_prefix)
          length = replacement.encode(Encoding::UTF_16LE).bytesize / 2
          {
            label: phrase,
            text: word.start_with?(receiver_prefix) ? w : phrase,
            detail: detail,
            start: cursor_offset - length + 1,
            length: length,
          }.compact
        } }
        event! :protocol_result, :completions, req, targets: targets

      else
        if respond_to? mid = "custom_dap_request_#{type}"
          __send__ mid, req
        else
          raise "Unknown request: #{args.inspect}"
        end
      end
    end

    def search_const b, expr
      cs = expr.delete_prefix('::').split('::')
      [Object, *b.eval('::Module.nesting')].reverse_each{|mod|
        if cs.all?{|c|
             if mod.const_defined?(c)
               begin
                 mod = mod.const_get(c)
               rescue Exception
                 false
               end
             else
               false
             end
           }
          # if-body
          return mod
        end
      }
      false
    end

    def evaluate_result r
      variable nil, r
    end

    def each_named_child(obj)
      return if NaiveString === obj

      yield '#class', M_CLASS.bind_call(obj)

      case obj
      when Hash
        HASH_EACH_PAIR.bind_call(obj) { |key, value| yield value_inspect(key), value }
      when Struct
        STRUCT_EACH_PAIR.bind_call(obj) { |name, value| yield name, value }
      when String
        yield '#length', STRING_LENGTH.bind_call(obj)
        yield '#encoding', STRING_ENCODING.bind_call(obj)
        yield '#dump', NaiveString.new(obj) if value_inspect(obj).end_with?('...')
      when Class, Module
        yield '%ancestors', MODULE_ANCESTORS.bind_call(obj)[1..]
      when Range
        yield '#begin', RANGE_BEGIN.bind_call(obj)
        yield '#end', RANGE_END.bind_call(obj)
      end

      M_INSTANCE_VARIABLES.bind_call(obj).sort.each do |name|
        yield name, M_INSTANCE_VARIABLE_GET.bind_call(obj, name)
      end
    end

    def array_variables(array, arguments)
      filter = arguments['filter']
      names = filter == 'indexed' ? [] : ['#class', *M_INSTANCE_VARIABLES.bind_call(array).sort]
      start = arguments.fetch('start', 0)
      count = arguments.fetch('count', 0)
      finish = names.size + (filter == 'named' ? 0 : ARRAY_SIZE.bind_call(array))
      finish = [finish, start + count].min if count > 0

      (start...finish).map do |index|
        if name = names[index]
          value = name == '#class' ? M_CLASS.bind_call(array) : M_INSTANCE_VARIABLE_GET.bind_call(array, name)
          variable(name, value)
        else
          offset = index - names.size
          variable(offset.to_s, ARRAY_AT.bind_call(array, offset))
        end
      end
    end

    def type_name obj
      klass = M_CLASS.bind_call(obj)

      begin
        M_NAME.bind_call(klass) || klass.to_s
      rescue Exception => e
        "<Error: #{e.message} (#{e.backtrace.first}>"
      end
    end

    def variable name, obj
      synthetic = NaiveString === obj
      if synthetic
        str = obj.str.dump
        indexedVariables = namedVariables = 0
      else
        str = value_inspect(obj)
        indexedVariables = Array === obj ? ARRAY_SIZE.bind_call(obj) : 0
        type_specific_children = case obj
                                 when Hash then HASH_SIZE.bind_call(obj)
                                 when Struct then STRUCT_SIZE.bind_call(obj)
                                 when String then str.end_with?('...') ? 3 : 2
                                 when Class, Module then 1
                                 when Range then 2
                                 else 0
                                 end
        namedVariables = 1 + type_specific_children + M_INSTANCE_VARIABLES.bind_call(obj).size # #class
      end

      result = name ? {name: name, value: str} : {result: str}
      result[:type] = type_name(obj)
      result[:variablesReference] = 0
      result[:indexedVariables] = indexedVariables
      result[:namedVariables] = namedVariables
      result[:dap_object] = obj unless synthetic
      result
    end
  end
end
