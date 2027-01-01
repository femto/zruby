require_relative "../helper"

# A splat call builds the callee's rest up front, with the posts on its end. These have
# more parameters than there are argument registers. Each call gets a new fiber because that
# starts with no registers written, and the VM used to panic when it found one like that.
class TestSplatIntoRestWithPosts < ZRuby::TestCase
  class Parent
    def initialize(*rest, a, b, c, d, e, f, g, h) = @args = [rest, a, b, c, d, e, f, g, h]
    attr_reader :args

    def lead(a, *rest, b, c, d, e, f, g, h) = [a, rest, b, c, d, e, f, g, h]
    def block(*rest, a, b, c, d, e, f, g, h, &blk) = blk.call(rest, a, h)
    def method_missing(name, *rest, a, b, c, d, e, f, g) = [name, rest, a, b, c, d, e, f, g]
    def respond_to_missing?(*) = true

    define_method(:defined) { |*rest, a, b, c, d, e, f, g, h| [rest, a, b, c, d, e, f, g, h] }
  end

  class Child < Parent
    def lead(*args) = super(*args)
  end

  ENOUGH = (1..8).to_a.freeze
  MORE = (1..10).to_a.freeze

  def fresh(&) = Fiber.new(&).resume

  def test_method
    assert_equal [1, [], 2, 3, 4, 5, 6, 7, 8], fresh { Parent.allocate.lead(*ENOUGH) }
    assert_equal [1, [2, 3], 4, 5, 6, 7, 8, 9, 10], fresh { Parent.allocate.lead(*MORE) }
    assert_equal [1, [2, 3], 4, 5, 6, 7, 8, 9, 10], fresh { Parent.allocate.lead(1, 2, *MORE.drop(2)) }
  end

  def test_too_few
    error = assert_raise(ArgumentError) { fresh { Parent.allocate.lead(*ENOUGH.drop(1)) } }
    assert_equal "wrong number of arguments (given 7, expected 8+)", error.message
  end

  def test_new
    assert_equal [[], *ENOUGH], fresh { Parent.new(*ENOUGH).args }
    assert_equal [[1, 2], *MORE.drop(2)], fresh { Parent.new(*MORE).args }
  end

  def test_super
    assert_equal [1, [2, 3], 4, 5, 6, 7, 8, 9, 10], fresh { Child.allocate.lead(*MORE) }
  end

  def test_send
    assert_equal [1, [2, 3], 4, 5, 6, 7, 8, 9, 10], fresh { Parent.allocate.send(:lead, *MORE) }
  end

  def test_define_method
    assert_equal [[1, 2], *MORE.drop(2)], fresh { Parent.allocate.defined(*MORE) }
  end

  def test_method_missing
    assert_equal [:nope, [1, 2, 3], *MORE.drop(3)], fresh { Parent.allocate.nope(*MORE) }
  end

  def test_block
    assert_equal [[1, 2], 3, 10], fresh { Parent.allocate.block(*MORE) { |*args| args } }
  end
end
