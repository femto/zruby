# frozen_string_literal: true

require_relative "../../helper"

class TestProcInspect < ZRuby::TestCase
  def shown(pr) = pr.inspect.sub(/0x\h+/, "0x")

  def test_location
    assert_equal "#<Proc:0x #{__FILE__}:#{__LINE__}>", shown(proc {})
    assert_equal "#<Proc:0x #{__FILE__}:#{__LINE__} (lambda)>", shown(-> {})
    pr = proc {}
    assert_equal pr.inspect, pr.to_s
  end

  def test_symbols
    assert_equal "#<Proc:0x(&:upcase) (lambda)>", shown(:upcase.to_proc)
    assert_equal '#<Proc:0x(&:"a b") (lambda)>', shown(:"a b".to_proc)
    assert_equal "#<Proc:0x(&:upcase) (lambda)>", shown(block_to_proc(&:upcase))
  end

  def block_to_proc(&block) = block

  def test_procs_from_native_methods_have_no_location
    assert_equal "#<Proc:0x (lambda)>", shown("a".method(:upcase).to_proc)
  end

  def test_subclass
    klass = Class.new(Proc)
    assert klass.new {}.inspect.start_with?("#<#{klass}:0x")
  end

  def test_encoding
    assert_equal Encoding::BINARY, proc {}.inspect.encoding
  end
end
