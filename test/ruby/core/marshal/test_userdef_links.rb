require_relative "../../helper"

class TestMarshalUserdefLinks < ZRuby::TestCase
  # A `_dump` object is numbered after its ivars, so a link back to the Time
  # (rather than to its `zone` string) must find the Time.
  # ActiveSupport::TimeWithZone#marshal_dump is `[utc, zone_name, time]`.
  def test_links_after_a_time_with_ivars
    t = Time.utc(2020, 1, 2, 3, 4, 5)
    assert_equal [t, "UTC", t], Marshal.load(Marshal.dump([t, "UTC", t]))
    assert_equal [t, "x", t], Marshal.load(Marshal.dump([t, "x", t]))
  end

  # The bytes `ruby -e 't = Time.utc(2020, 1, 2, 3, 4, 5); print Marshal.dump([t, "UTC", t])'` writes.
  def test_loads_links_written_by_ruby
    bytes = "\x04\b[\bIu:\tTime\rC\x00\x1E\xC0\x00\x00P\x10\x06:\tzoneI\"\bUTC\x06:\x06EFI\"\bUTC\x06;\aF@\a".b
    t, zone, again = Marshal.load(bytes)
    assert_equal Time.utc(2020, 1, 2, 3, 4, 5), t
    assert_equal "UTC", zone
    assert_same t, again
  end
end
