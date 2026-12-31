# frozen_string_literal: true

require_relative "../../helper"
require "rbconfig"

# `push(x)` runs an `# @overload` body, and `push(*[x])` the main one.
class TestPush < ZRuby::TestCase
  class Reversed < Array
    def push(*items) = [:reversed, items]
  end

  class Super < Array
    def push(item) = super
  end

  class Pushable
    def push(item) = [:pushable, item]
  end

  class PrivatePush < Array
    private :push
  end

  def outcome array
    result = yield array
    [result.equal?(array), array]
  rescue => e
    [e.class, e.message, array, e.backtrace.first[/in .*/]]
  end

  def assert_same_push item, &make
    assert_equal outcome(make.call) { |a| a.push(*[item]) }, outcome(make.call) { |a| a.push(item) }
    assert_equal outcome(make.call) { |a| a.append(*[item]) }, outcome(make.call) { |a| a.append(item) }
  end

  def test_one_item_matches_a_splat
    assert_same_push(1) { [] }
    assert_same_push([2, 3]) { [1] }
    assert_same_push(nil) { [1, 2, 3].tap(&:shift) }
  end

  def test_frozen_receiver_matches_a_splat
    assert_same_push(1) { [0].freeze }
  end

  def test_block_and_keywords
    assert_equal [1, 2, { k: 3 }], [].push(1) { flunk }.push(2).push(k: 3)
  end

  def test_one_site_sees_several_receivers
    receivers = [[], Reversed.new, Pushable.new, Super.new, []]
    expected = [[1], [:reversed, [1]], [:pushable, 1], [1], [1]]
    assert_equal expected, receivers.map { |r| r.push(1) }
  end

  def test_private_push_is_still_private
    assert_raise(NoMethodError) { PrivatePush.new.push(1) }
  end

  def test_reflection_describes_the_main_method
    push = Array.instance_method(:push)
    assert_equal(-1, push.arity)
    assert_equal [[:rest, :items]], push.parameters
    assert_equal push.source_location, [].method(:push).source_location
    assert_equal [1], [].method(:push).call(1)
    assert_equal [[:rest, :items]], ZRuby::Types.of(push).map { |s| s[:params].map { |k, n| [k, n || :items] } }.first
  end

  def test_typed_receiver_checks_the_item
    ["a.push('x')", "a.push(*['x'])"].each do |call|
      out = IO.popen([RbConfig.ruby, "-e", "a = [] #: Array[Integer]\na.push(1)\np a\n#{call}\np :unreached"], err: [:child, :out], &:read)
      refute $?.success?, call
      assert_match(/\A\[1\]\n/, out)
      refute out.include?("unreached"), out
    end
  end

  # Once an element is in, a later one of the same kind is let in without the full check.
  def test_typed_collections_still_reject_after_a_match
    {
      "a = [1] #: Array[Integer]" => ["a << 'x'", "a[0] = 'x'", "a << nil", "a << 1.5", "a.concat(['x'])"],
      "a = ['s'] #: Array[String]" => ["a << 1", "a[0] = :s"],
      "class S < String; end; a = [S.new('s')] #: Array[S]" => ["a << 's'", "a[0] = 's'"],
      "a = {1 => 's'} #: Hash[Integer, String]" => ["a[2] = 2", "a['s'] = 's'", "a[1] = nil"]
    }.each do |setup, bad|
      bad.each do |code|
        out = IO.popen([RbConfig.ruby, "-e", "#{setup}\np a.size\n#{code}\np :unreached"], err: [:child, :out], &:read)
        assert out.start_with?("1\n"), "#{setup}: #{out}"
        assert_match(/expected .+, got /, out)
        refute out.include?("unreached"), "#{setup}; #{code}: #{out}"
      end
    end
  end

  def test_typed_collections_take_every_value_of_their_type
    ints = [1] #: Array[Integer]
    ints << 2**70 << -5
    ints[0] = 2**40
    assert_equal [2**40, 2**70, -5], ints
    floats = [1.5] #: Array[Float]
    floats << 1e300 << 0.0
    assert_equal [1.5, 1e300, 0.0], floats
    maybe = [1] #: Array[Integer?]
    maybe << nil << 2
    assert_equal [1, nil, 2], maybe
  end

  def test_redefining_push_replaces_the_overload
    script = <<~RUBY
      def go(a) = a.push(1)
      p go([])
      class Array
        def push(*items) = [:patched, items]
      end
      p go([])
    RUBY
    out = IO.popen({ "ZRUBY_RELAXED" => "1" }, [RbConfig.ruby, "-e", script], err: [:child, :out], &:read)
    assert_equal "[1]\n[:patched, [1]]\n", out
  end
end
