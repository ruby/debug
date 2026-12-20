# frozen_string_literal: true

require 'irb'

module DEBUGGER__
  module IrbPatch
    def evaluate(line, line_no)
      # IRB as the debug console runs on the session thread. An IRB of the program (IRB.start after
      # the irb console was set up) gets this patch too: it evaluates as without the debugger.
      return super unless SESSION.session_thread?

      begin
        # The session takes no event while IRB evaluates: it resumes the threads that paused before.
        SESSION.send(:take_quiet_events)
        SESSION.send(:restart_all_threads)
        super
        # This is to communicate with the test framework so it can feed the next input
        puts "INTERNAL_INFO: {}" if ENV['RUBY_DEBUG_TEST_UI'] == 'terminal'
      ensure
        SESSION.send(:stop_all_threads)
      end
    end
  end

  class ThreadClient
    def activate_irb_integration
      IRB.setup(location, argv: [])
      workspace = IRB::WorkSpace.new(current_frame&.binding || TOPLEVEL_BINDING)
      irb = IRB::Irb.new(workspace)
      IRB.conf[:MAIN_CONTEXT] = irb.context
      IRB::Debug.setup(irb)
      IRB::Context.prepend(IrbPatch)
    end
  end

  class Session
    def deactivate_irb_integration
      Reline.completion_proc = nil
      Reline.output_modifier_proc = nil
      Reline.autocompletion = false
      Reline.dig_perfect_match_proc = nil
      reset_ui UI_LocalConsole.new
    end
  end
end
