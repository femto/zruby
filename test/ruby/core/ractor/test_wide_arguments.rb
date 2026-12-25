# frozen_string_literal: true

require_relative "../../helper"

# A Ractor's body is called natively, so arguments past the registers are spilled there.
class TestRactorWideArguments < ZRuby::TestCase
  COUNTS = [3, 7, 8, 9, 12, 14]

  def args(n) = (1..n).to_a

  def test_rest
    COUNTS.each { |n| assert_equal args(n), Ractor.new(*args(n)) { |*r| r }.value }
    assert_equal 300, Ractor.new(*args(300)) { |*r| r.size }.value
  end

  def test_required
    COUNTS.each do |n|
      a = args(n)
      assert_equal a.values_at(0, 1), Ractor.new(*a) { |x, y| [x, y] }.value
      assert_equal a.values_at(0, 6, 7), Ractor.new(*a) { |x, b, c, d, e, f, y, z| [x, y, z] }.value
      assert_equal a.values_at(0, 6, 7, 8, 11), Ractor.new(*a) { |q, b, c, d, e, f, g, h, i, j, k, l| [q, g, h, i, l] }.value
    end
  end

  def test_rest_with_leading_and_trailing
    COUNTS.each do |n|
      a = args(n)
      assert_equal [1, a[1..]], Ractor.new(*a) { |x, *r| [x, r] }.value
      assert_equal [1, a[1..-2], n], Ractor.new(*a) { |x, *r, z| [x, r, z] }.value
      assert_equal [1, 2, a[2..-2], n], Ractor.new(*a) { |x, y = 0, *r, z| [x, y, r, z] }.value
    end
  end

  def test_optionals
    COUNTS.each do |n|
      a = args(n)
      assert_equal [1, 2], Ractor.new(*a) { |x, y = 0| [x, y] }.value
      assert_equal (a + [:j, :k]).values_at(0, 1, 2), Ractor.new(*a) { |x, y = 0, z = 0| [x, y, z] }.value
    end
    assert_equal [8, 9, :j], Ractor.new(*args(9)) { |a, b, c, d, e, f, g, h, i = :i, j = :j| [h, i, j] }.value
    assert_equal [8, 9, 10], Ractor.new(*args(12)) { |a, b, c, d, e, f, g, h, i = :i, j = :j| [h, i, j] }.value
  end

  def test_keywords
    COUNTS.each do |n|
      a = args(n)
      assert_equal [a[6], a[7], :k], Ractor.new(*a) { |x, b, c, d, e, f, y, z, k: :k| [y, z, k] }.value
      assert_equal [1, a[1..], {}], Ractor.new(*a) { |x, *r, **o| [x, r, o] }.value
      assert_equal [1, a[1..], *1..8], Ractor.new(*a) { |x, *r, k: 1, l: 2, m: 3, n: 4, o: 5, p: 6, q: 7, s: 8|
        [x, r, k, l, m, n, o, p, q, s]
      }.value
    end
  end

  def test_an_array_argument_is_splatted
    assert_equal [1, 8, 9], Ractor.new(args(9)) { |a, b, c, d, e, f, g, h, i| [a, h, i] }.value
    assert_equal [1, args(12)[1..]], Ractor.new(args(12)) { |a, *r| [a, r] }.value
  end

  def test_arguments_survive_a_collection
    strings = args(12).map { |i| "s#{i}" }
    assert_equal %w[s1 s8 s12], Ractor.new(*strings) { |a, b, c, d, e, f, g, h, i, j, k, l|
      GC.start
      [a, h, l]
    }.value
  end
end
