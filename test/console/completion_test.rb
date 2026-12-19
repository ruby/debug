# frozen_string_literal: true

require 'test/unit'

# These tests check what repl_type_completor and irb's completor give, which the gems of ruby/ruby
# may change: do not let them fail ruby/ruby's CI.
return if ENV['GITHUB_REPOSITORY'] == 'ruby/ruby'
require_relative '../../lib/debug/config'
require_relative '../../lib/debug/console'
require_relative '../../lib/debug/ruby_completion'

module DEBUGGER__
  class RubyCompletionTest < Test::Unit::TestCase
    # Neither repl_type_completor nor irb's RegexpCompletor may load, as in a ruby/ruby build.
    def setup
      omit 'no Ruby completor' unless RubyCompletion.completor
    end

    def frame_binding
      foo_list = [1, 2]
      foo_str = 'abc'
      binding if foo_list && foo_str # read, for no unused-variable warning
    end

    def candidates target, preposing = ''
      RubyCompletion.candidates(preposing, target, frame_binding)
    end

    def test_local_variables
      cands = candidates('foo_')
      assert_include cands, 'foo_list'
      assert_include cands, 'foo_str'
    end

    def test_methods_of_a_local_variable
      assert_include candidates('foo_list.fi'), 'foo_list.first'
      assert_include candidates('foo_str.up'), 'foo_str.upcase'
    end

    def test_constants
      assert_include RubyCompletion.candidates('', 'Fil', TOPLEVEL_BINDING), 'File'
    end

    def test_a_target_after_other_code
      assert_include candidates('foo_', '[1, '), 'foo_list'
    end
  end

  class ConsoleCompletionTest < Test::Unit::TestCase
    # Records what the console asks the debuggee for, and answers 'ruby:' + target.
    class RecordingConsole < Console
      attr_reader :asked

      private def ruby_candidates preposing, target
        (@asked ||= []) << [preposing, target]
        ["ruby:#{target}"]
      end
    end

    def complete given, preposing
      c = RecordingConsole.new
      [*c.send(:completion_candidates, given, preposing, DEBUGGER__.commands), c.asked]
    end

    def test_the_first_word_is_a_command_or_ruby
      cands, append, asked = complete('con', '')
      assert_include cands, 'continue'
      assert_include cands, 'ruby:con'
      assert_nil append
      assert_equal [['', 'con']], asked
    end

    def test_the_argument_of_p_is_ruby
      cands, append, asked = complete('foo.fi', 'p ')
      assert_equal ['ruby:foo.fi'], cands
      assert_nil append
      assert_equal [['', 'foo.fi']], asked
    end

    def test_a_ruby_input_after_the_first_word
      _, _, asked = complete('fo', "x = [1,\n")
      assert_equal [["x = [1,\n", 'fo']], asked
    end

    def test_the_argument_of_another_command_is_a_file_name
      cands, _, asked = complete(File.expand_path(__FILE__)[0..-3], "edit ")
      assert_equal [File.expand_path(__FILE__)], cands
      assert_nil asked
    end
  end
end
