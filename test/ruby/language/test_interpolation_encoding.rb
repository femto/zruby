# frozen_string_literal: true

require_relative "../helper"

class TestInterpolationEncoding < ZRuby::TestCase
  def test_ascii_result_has_the_source_encoding
    b = "abc".b
    assert_equal Encoding::UTF_8, "#{b}".encoding
    assert_equal Encoding::UTF_8, "#{b}x".encoding
    assert_equal Encoding::UTF_8, "#{b}#{b}".encoding
    assert_equal Encoding::UTF_8, "#{"".b}".encoding
  end

  def test_non_ascii_result_has_the_encoding_of_its_part
    assert_equal Encoding::BINARY, "#{"\xff".b}".encoding
    assert_equal Encoding::BINARY, "#{"abc".b}#{"\xff".b}".encoding
  end

  def test_plus_keeps_the_receivers_encoding
    assert_equal Encoding::BINARY, ("abc".b + "x").encoding
  end
end
