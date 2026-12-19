# frozen_string_literal: true

module DEBUGGER__
  # Candidates to complete a Ruby expression with, at a frame of the debuggee.
  # repl_type_completor if it loads, else irb's RegexpCompletor.
  # RBS signatures take about half a second and some tens of MB to load: at the first completion, not before,
  # and only once (repl_type_completor would try again at each, if they fail to load).
  module RubyCompletion
    class << self
      # Why a completion gave no candidate, and why repl_type_completor did not load: for debugging this.
      attr_reader :last_error, :type_completor_error
    end

    # Each candidate is the whole word: target with its rest.
    def self.candidates preposing, target, binding
      case c = completor
      when :type
        ReplTypeCompletor.load_rbs if CONFIG[:rbs_completion] && !ReplTypeCompletor.rbs_load_started?
        result = ReplTypeCompletor.analyze(preposing + target, binding: binding)
        result ? result.completion_candidates.map{|s| target + s} : []
      when nil
        []
      else
        c.retrieve_completion_data(target, bind: binding, doc_namespace: false).compact
      end
    rescue StandardError, ScriptError => e
      @last_error = e
      []
    end

    def self.completor
      return @completor if defined?(@completor)
      @completor = begin
        require 'repl_type_completor'
        :type
      rescue LoadError => e
        @type_completor_error = e
        begin
          require 'irb/completion'
          IRB::RegexpCompletor.new
        rescue LoadError
          nil
        end
      end
    end
  end
end
