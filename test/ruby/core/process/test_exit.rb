# frozen_string_literal: true

require_relative "../../helper"

require "stringio"

class TestProcessExit < ZRuby::TestCase
  def capture_stderr
    saved = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = saved
  end

  def test_exit
    assert_equal 0, assert_raise(SystemExit) { Process.exit }.status
    assert_equal 1, assert_raise(SystemExit) { Process.exit(false) }.status
    assert_equal 3, assert_raise(SystemExit) { Process.exit(3) }.status
    assert_raise(TypeError) { Process.exit("1") }
  end

  def test_abort_with_a_message
    [Process, Kernel].each do |mod|
      e = nil
      out = capture_stderr { e = assert_raise(SystemExit) { mod.abort("bye") } }
      assert_equal [1, "bye", "bye\n"], [e.status, e.message, out]
      assert_raise(TypeError) { mod.abort(nil) }
    end
  end

  def test_abort_without_a_message
    e = nil
    assert_equal "", capture_stderr { e = assert_raise(SystemExit) { Process.abort } }
    assert_equal [1, "exit"], [e.status, e.message]
  end

  def test_abort_shows_the_error_being_rescued
    out = capture_stderr do
      assert_raise(SystemExit) do
        raise "original"
      rescue RuntimeError
        Process.abort
      end
    end
    assert out.include?("original (RuntimeError)"), out
  end
end
