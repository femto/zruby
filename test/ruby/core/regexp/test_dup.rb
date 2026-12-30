require_relative "../../helper"

class TestRegexpDup < ZRuby::TestCase
  class MyRegexp < Regexp; end

  # A plain Regexp is always frozen, so it is its own copy.
  def test_a_plain_regexp_is_its_own_copy
    re = /a(b)/i
    assert_same re, re.dup
    assert_same re, re.clone
    assert_raise(ArgumentError) { re.clone(freeze: false) }
  end

  def test_a_subclass_instance_is_copied
    re = MyRegexp.new("q", Regexp::IGNORECASE, timeout: 1.5)
    copy = re.dup
    refute_same re, copy
    assert_instance_of MyRegexp, copy
    assert_equal re, copy
    assert_equal 1.5, copy.timeout
  end
end
