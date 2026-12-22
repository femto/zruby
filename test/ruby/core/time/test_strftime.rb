require_relative "../../helper"

class TestTimeStrftime < ZRuby::TestCase
  class Zone
    def initialize abbr
      @abbr = abbr
    end

    def utc_to_local t
      t
    end

    def local_to_utc t
      t
    end

    def abbr _
      @abbr
    end
  end

  def zoned abbr
    Time.new(2000, 1, 1, 0, 0, 0, Zone.new(abbr))
  end

  def test_zone_takes_a_compatible_encoding
    assert_equal ["東京", Encoding::UTF_8], [zoned("東京").strftime("%Z"), zoned("東京").strftime("%Z").encoding]
    s = zoned("東京").strftime("%Z x".b)
    assert_equal ["東京 x", Encoding::UTF_8], [s, s.encoding]
    s = zoned("\xff".b).strftime("%Z")
    assert_equal Encoding::BINARY, s.encoding
    assert_equal "\xff".b, s
  end

  def test_incompatible_zone_is_replaced_in_the_format_encoding
    s = zoned("\xff".b).strftime("あ %Z")
    assert_equal ["あ \u{fffd}", Encoding::UTF_8], [s, s.encoding]
    assert s.valid_encoding?
  end
end
