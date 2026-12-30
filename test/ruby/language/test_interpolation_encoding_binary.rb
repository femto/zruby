# encoding: binary
# frozen_string_literal: true

require_relative "../helper"

class TestInterpolationEncodingBinary < ZRuby::TestCase
  def test_ascii_result_has_the_source_encoding
    a = "abc".encode("utf-8")
    assert_equal Encoding::BINARY, "#{a}".encoding
    assert_equal Encoding::BINARY, "#{a}x".encoding
  end
end
