# frozen_string_literal: true

require_relative '../../lib/debug/config'
require_relative '../../lib/debug/console'
require 'test/unit'

module DEBUGGER__
  class HistoryFileTest < Test::Unit::TestCase
    def round_trip entries
      lines = entries.map{|e| Console.history_lines(e) + "\n"}.join.lines
      Console.history_entries(lines)
    end

    def test_an_input_ending_with_a_backslash_stays_one_entry
      entries = ['p ?\\', 'p 2', 'help b\\', 'p "\\\\"']
      assert_equal entries, round_trip(entries)
    end

    def test_a_multi_line_input_is_one_entry
      entries = ["[1,\n2].map do |x|\nx * 10\nend", 'p 3']
      assert_equal entries, round_trip(entries)
    end

    def test_a_line_of_a_multi_line_input_ending_with_backslashes
      entries = ["s = <<~E\na\\\\\nE", "x = 1 + \\\n2", "a\n\nb"]
      assert_equal entries, round_trip(entries)
    end

    def test_the_written_lines
      assert_equal "p ?\\\\", Console.history_lines('p ?\\')
      assert_equal "a\\\nb", Console.history_lines("a\nb")
      assert_equal "a\\\\\\\nb", Console.history_lines("a\\\nb")
    end
  end
end
