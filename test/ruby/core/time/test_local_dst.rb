require_relative "../../helper"

class TestTimeLocalDST < ZRuby::TestCase
  def with_tz tz
    old = ENV["TZ"]
    ENV["TZ"] = tz
    yield
  ensure
    ENV["TZ"] = old
  end

  # A wall time the clocks pass twice is the later instant, in standard time.
  def test_an_ambiguous_wall_time_is_the_later_instant
    with_tz("America/New_York") do
      t = Time.local(2005, 10, 30, 1, 30, 0)
      assert_equal(-18000, t.utc_offset)
      refute t.dst?
    end
    with_tz("Europe/London") do
      assert_equal 0, Time.local(2005, 10, 30, 1, 30, 0).utc_offset
      assert_equal 3600, Time.local(0, 30, 1, 30, 10, 2005, 0, 0, true, "Europe/London").utc_offset
    end
  end

  # New Zealand is 12 or 13 hours ahead, so a transition has to be looked for further away
  # than half a day.
  def test_isdst_picks_the_instant_in_a_far_east_zone
    with_tz("Pacific/Auckland") do
      dst = Time.local(0, 30, 2, 19, 3, 2006, 0, 0, true, "Pacific/Auckland")
      std = Time.local(0, 30, 2, 19, 3, 2006, 0, 0, false, "Pacific/Auckland")
      assert_equal [46800, true], [dst.utc_offset, dst.dst?]
      assert_equal [43200, false], [std.utc_offset, std.dst?]
      assert_equal 3600, std - dst
    end
  end

  def test_a_skipped_wall_time_moves_forward
    with_tz("America/New_York") do
      t = Time.local(2005, 4, 3, 2, 30, 0)
      assert_equal [3, 30, -14400], [t.hour, t.min, t.utc_offset]
    end
  end

  # The month is read into 4 bits: 13 to 15 are out of the month's range, and wider
  # values out of the argument's.
  def test_month_range_messages
    assert_equal "mon out of range", assert_raise(ArgumentError) { Time.new(2026, 15, 1) }.message
    assert_equal "argument out of range", assert_raise(ArgumentError) { Time.new(2026, 16, 1) }.message
    assert_equal "argument out of range", assert_raise(ArgumentError) { Time.new(2026, 90, 0) }.message
  end
end
