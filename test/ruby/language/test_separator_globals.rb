# frozen_string_literal: true

require_relative "../helper"

class TestSeparatorGlobals < ZRuby::TestCase
  def test_assigning_non_nil_separator_raises
    e = assert_raise(NotImplementedError) { $, = "," }
    assert_equal "$, can only be nil", e.message
    assert_raise(NotImplementedError) { $\ = "!" }
    assert_raise(NotImplementedError) { $; = /,/ }
    assert_raise(NotImplementedError) { $= = true }
    e = assert_raise(NotImplementedError) { $-0 = "x" }
    assert_equal "$-0 can only be nil or \"\\n\"", e.message
    assert_equal "\n", $/
    assert_nil $,
  end

  def test_assigning_nil_separator_is_allowed
    $, = nil
    $\ = nil
    $; = nil
    $= = nil
    $/ = nil
    assert_nil $/
    assert_nil $-0
  ensure
    $/ = "\n"
  end

  def test_record_separator_accepts_newline
    $/ = +"\n"
    assert_equal "\n", $/
    assert_predicate $/, :frozen?
  end

  def test_wrong_type_still_raises_type_error
    assert_raise(TypeError) { $/ = 1 }
    assert_raise(TypeError) { $, = 1 }
    assert_raise(TypeError) { $; = 1 }
  end
end
