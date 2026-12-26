require_relative "../../helper"

class TestArrayReplace < ZRuby::TestCase
  def test_replace_with_itself_keeps_the_elements
    a = [1, 2, 3]
    assert_same a, a.replace(a)
    assert_equal [1, 2, 3], a
  end

  def test_replace_with_itself_still_checks_frozen
    a = [1].freeze
    assert_raise(FrozenError) { a.replace(a) }
  end
end
