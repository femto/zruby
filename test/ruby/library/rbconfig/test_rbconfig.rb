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

  # Without an -O, `zig cc` builds extensions in Debug mode, with UBSan.
  def test_extensions_are_optimized
    assert_match(/-O\d/, RbConfig::CONFIG["CFLAGS"])
    assert_equal "$(cflags)", RbConfig::MAKEFILE_CONFIG["CFLAGS"]
    refute RbConfig::CONFIG["INSTALL_PROG"].include?("$(")
  end
end
