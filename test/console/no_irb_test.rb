# frozen_string_literal: true

require_relative '../support/console_test_case'

module DEBUGGER__
  # irb, a bundled gem since Ruby 3.5, does not load with --disable-gems.
  class WithoutIrbTest < ConsoleTestCase
    def test_the_debugger_runs_without_irb_and_says_nothing_of_it
      lib = File.expand_path('../../lib', __dir__)
      # Without gems only -I paths are searched: debug.so can be built apart from lib (ruby/ruby's bundled gems).
      ext = ([lib] + $LOAD_PATH).find{|dir| Dir.exist?(dir) && Dir.glob('debug/debug.{so,bundle,dll}', base: dir).any? }
      omit 'debug.so is not found' unless ext
      # RUBYOPT: no -rbundler/setup from a bundle exec run, which needs gems.
      env = {'RUBY_DEBUG_COMMANDS' => 'p :stopped;; c', 'RUBY_DEBUG_TEST_UI' => nil, 'RUBYOPT' => nil}
      out = IO.popen(env, [RUBY, '--disable-gems', "-I#{lib}", "-I#{ext}", '-rdebug/start', '-e', 'p :ran'], err: [:child, :out], in: File::NULL) do |io|
        Timeout.timeout(TIMEOUT_SEC) { io.read }
      end
      assert_match(/=> :stopped/, out)
      assert_match(/^:ran$/, out)
      assert_not_match(/can not load/, out)
    end
  end
end
