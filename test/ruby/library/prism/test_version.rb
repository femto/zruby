require_relative "../../helper"
require "prism"

class TestPrismVersion < ZRuby::TestCase
  # prism may not know RUBY_VERSION yet, but it is the parser that ZRuby runs on.
  def test_current
    assert_equal true, Prism.parse("a => {b:}", version: "current").success?
    assert_equal [:IDENTIFIER, :EOF], Prism.lex("a", version: "current").value.map { |token,| token.type }
    assert_equal true, Prism::StringQuery.local?("a", version: "current")
    assert_equal false, Prism::StringQuery.local?("A", version: "current")
  end

  def test_unknown
    assert_raise(ArgumentError) { Prism.parse("a", version: "9.9") }
    assert_raise(ArgumentError) { Prism::StringQuery.local?("a", version: "9.9") }
  end
end
