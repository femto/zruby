require_relative "../../helper"
require "rbconfig"

class TestIOSyncFlushAtExit < ZRuby::TestCase
  # minitest's reporter turns `sync` on while tests run and puts the old value
  # back before printing the summary.
  def test_output_after_sync_is_turned_off_is_written_at_exit
    code = 'old, $stdout.sync = $stdout.sync, true; puts 1; $stdout.sync = old; puts 2; $stderr.sync = false; $stderr.puts 3'
    out = IO.popen([RbConfig.ruby, "-e", code], err: [:child, :out], &:read)
    # CRuby writes out $stderr before $stdout.
    assert_equal "1\n3\n2\n", out
  end

  def test_an_uncaught_exception_reaches_a_buffered_stderr
    out = IO.popen([RbConfig.ruby, "-e", '$stderr.sync = false; raise "boom"'], err: [:child, :out], &:read)
    assert_match(/boom \(RuntimeError\)/, out)
  end
end
