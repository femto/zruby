# frozen_string_literal: true

require_relative "../../helper"

class TestProcessRlimit < ZRuby::TestCase
  # Limits can't always be raised again, so change them in a child.
  def in_child
    r, w = IO.pipe
    pid = fork do
      r.close
      result = begin
        yield
      rescue SystemCallError, ArgumentError => e
        e.message
      end
      w.write result.inspect
      w.close
      exit! 0
    end
    w.close
    r.read
  ensure
    r.close
    Process.wait pid
  end

  def test_resource_names
    limits = Process.getrlimit(Process::RLIMIT_CORE)
    assert_equal 2, limits.size
    assert_equal limits, Process.getrlimit(:CORE)
    assert_equal limits, Process.getrlimit("CORE")
    ["core", "RLIMIT_CORE", ""].each do |name|
      e = assert_raise(ArgumentError) { Process.getrlimit(name) }
      assert_equal "invalid resource name: #{name}", e.message
    end
  end

  def test_bad_resources
    assert_raise(Errno::EINVAL) { Process.getrlimit(-1) }
    assert_raise(RangeError) { Process.getrlimit(2**40) }
    assert_raise(TypeError) { Process.getrlimit(nil) }
  end

  def test_setrlimit
    hard = Process.getrlimit(:NOFILE)[1]
    assert_equal [nil, [64, hard]].inspect, in_child { [Process.setrlimit(:NOFILE, 64, hard), Process.getrlimit(:NOFILE)] }
    assert_equal "[0, 0]", in_child { Process.setrlimit(:CORE, 0); Process.getrlimit(:CORE) }
    assert_equal '"Invalid argument - setrlimit"', in_child { Process.setrlimit(:CORE, 10, 5) }
  end

  def test_limit_values
    max = Process.getrlimit(:CPU)[1]
    if max == Process::RLIM_INFINITY
      assert_equal [max, max].inspect, in_child { Process.setrlimit(:CPU, :INFINITY); Process.getrlimit(:CPU) }
    end
    e = assert_raise(ArgumentError) { Process.setrlimit(:CPU, :NOPE) }
    assert_equal "invalid resource value: NOPE", e.message
    assert_raise(TypeError) { Process.setrlimit(:CPU, nil) }

    limits = Process.getrlimit(:CORE)
    soft, hard = limits.map { |n| Object.new.tap { |o| o.define_singleton_method(:to_int) { n } } }
    assert_equal limits.inspect, in_child { Process.setrlimit(:CORE, soft, hard); Process.getrlimit(:CORE) }
    assert_raise(RangeError) { Process.setrlimit(:CPU, 2**64) }
  end
end
