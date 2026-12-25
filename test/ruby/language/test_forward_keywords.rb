require_relative "../helper"

class TestForwardKeywords < ZRuby::TestCase
  class Target
    def rest(*a) = a
    def lead_rest(x, *a) = [x, a]
  end

  def fwd_rest(...) = Target.new.rest(...)
  def fwd_lead(...) = Target.new.lead_rest(...)

  # Keywords forwarded with `...` to a method without keyword parameters arrive as
  # one positional Hash, not as their values.
  def test_keywords_reach_a_rest_as_a_hash
    assert_equal [{ p: 1 }], fwd_rest(p: 1)
    assert_equal [1, { p: 1, q: 2 }], fwd_rest(1, p: 1, q: 2)
    assert_equal [1, [{ p: 2 }]], fwd_lead(1, p: 2)
    assert_equal [1, 2], fwd_rest(1, 2)
  end

  def test_a_keyword_splat_reaches_a_rest_as_a_hash
    kw = { p: 3 }
    assert_equal [{ p: 3 }], fwd_rest(**kw)
    assert_equal [1, { p: 3, q: 4 }], fwd_rest(1, **kw, q: 4)
    assert_equal [], fwd_rest(**{})
  end
end
