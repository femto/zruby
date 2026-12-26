# frozen_string_literal: true

require_relative "../../helper"
require "rbconfig"

class TestRbConfig < ZRuby::TestCase
  def test_soext
    expected = case RbConfig::CONFIG["host_os"]
               when /darwin|macos/ then "dylib"
               when /mswin|mingw|windows/ then "dll"
               else "so"
               end
    assert_equal expected, RbConfig::CONFIG["SOEXT"]
  end
end
