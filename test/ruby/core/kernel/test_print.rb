require_relative "../../helper"
require "erb"

class TestKernelPrint < ZRuby::TestCase
  def with_stdout(io)
    orig = $stdout
    $stdout = io
    yield
  ensure
    $stdout = orig
  end

  def test_kernel_print_calls_write_directly_on_stdout
    # String inherits private Kernel#print; Kernel#print must call $stdout.write, not $stdout.print.
    s = +""
    def s.write(arg)
      self << arg.to_s
    end
    with_stdout(s) do
      assert_nil print("hello ", "world")
      assert_nil Kernel.print("!")
      ERB.new("val=<%= 1 + 2 %>").run
    end
    assert_equal "hello world!val=3", s

    # Even when $stdout defines a public #print, Kernel#print dispatches to #write.
    seen = []
    out = Object.new
    out.define_singleton_method(:print) { |*a| seen << [:print, a] }
    out.define_singleton_method(:write) { |a| seen << [:write, a.class, a] }
    with_stdout(out) do
      print 123, nil, :sym
    end
    assert_equal [[:write, Integer, 123], [:write, NilClass, nil], [:write, Symbol, :sym]], seen
  end

  def test_kernel_print_captures_stdout_once
    # Private #write is still invoked.
    first_seen = []
    second_seen = []
    second = Object.new
    second.define_singleton_method(:write) { |a| second_seen << a }
    first = Object.new
    first.define_singleton_method(:write) do |a|
      first_seen << a
      $stdout = second
    end
    with_stdout(first) do
      first.singleton_class.send(:private, :write)
      print "one", "two"
    end
    assert_equal ["one", "two"], first_seen
    assert_equal [], second_seen
  end

  def test_io_print_passes_raw_args_to_write
    r, w = IO.pipe
    begin
      seen = []
      w.define_singleton_method(:write) do |arg|
        seen << [arg.class, arg]
        arg.to_s.bytesize
      end
      assert_nil w.print
      assert_nil w.print(123, nil, :sym)
      assert_equal [[Integer, 123], [NilClass, nil], [Symbol, :sym]], seen
    ensure
      r.close
      w.close
    end

    # IO#write / IO#print fall back to #<Class:0x...> when obj#to_s returns a non-String.
    r2, w2 = IO.pipe
    begin
      o = Object.new
      def o.to_s
        123
      end
      b = Class.new(BasicObject) do
        def to_s
          123
        end
      end.new
      w2.print o, "\n", b
      w2.close
      lines = r2.read.split("\n")
      assert_match(/\A#<Object:0x[0-9a-f]+>\z/, lines[0])
      assert_match(/\A#<#<Class:0x[0-9a-f]+>:0x[0-9a-f]+>\z/, lines[1])
    ensure
      w2.close unless w2.closed?
      r2.close
    end
  end
end
