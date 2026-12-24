# frozen_string_literal: true

require_relative "../helper"
require "rbconfig"

class TestEndBlock < ZRuby::TestCase
  def test_end_block_reached_from_its_own_handler_runs_once
    out = IO.popen([RbConfig.ruby, "-W0", "-e", <<~'RUBY'], err: [:child, :out], &:read)
      def go n
        END { puts "run #{n}"; go n + 1 if n < 3 }
      end
      go 1
      go 2
    RUBY
    assert_equal "run 1\n", out
  end
end
