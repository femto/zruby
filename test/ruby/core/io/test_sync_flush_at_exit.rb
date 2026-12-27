require_relative "../../helper"
require "rbconfig"

class TestIOSyncFlushAtExit < ZRuby::TestCase
  # minitest's reporter turns `sync` on while tests run and puts the old value
  # back before printing the summary.
  def test_output_after_sync_is_turned_off_is_written_at_exit
    code = 'old, $stdout.sync = $stdout.sync, true; puts 1; $stdout.sync = old; puts 2; $stderr.sync = false; $stderr.puts 3'
    out = IO.popen([RbConfig.ruby, "-e", code], err: [:child, :out], &:read)
    assert_equal "1\n2\n3\n", out
  end
end
