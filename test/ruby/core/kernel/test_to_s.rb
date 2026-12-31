require_relative "../../helper"

class TestKernelToS < ZRuby::TestCase
  def test_an_anonymous_class
    cls = Class.new
    obj = cls.new
    assert_match(/\A#<#{Regexp.escape(cls.to_s)}:0x\h{16}>\z/, obj.to_s)
  end
end
