# A small test runner for zruby's own Ruby-level tests.
#
# Each test file is a separate `zig build rtest` step, so files run in parallel and
# a passing file is cached until zruby or the file changes. A file requires this
# helper, defines ZRuby::TestCase subclasses, and the tests run at exit:
#
#   require_relative "../helper"
#
#   class TestThing < ZRuby::TestCase
#     def test_it = assert_equal 2, 1 + 1
#   end
#
# A passing file prints nothing. A failing one reports each failure on stderr and
# exits 1. `-n NAME` or `-n /PATTERN/` runs only the matching tests, and fails when
# none match.
#
# Under `-Dgc-stress`, only the tests run stressed. Loading a file and the libraries
# it requires takes minutes when every allocation collects.
stress = GC.stress
GC.stress = false

module ZRuby
  # Not a StandardError, so a test's own `rescue => e` doesn't swallow a failure.
  class AssertionFailed < Exception; end

  # A default failure message is a block, so a passing assertion never builds it:
  # `inspect` on a large or broken object only runs when there is something to say.
  module Assertions
    def flunk(msg = "Failed") = raise(AssertionFailed, msg)

    def assert(test, msg = nil)
      flunk(msg || (block_given? ? yield : "Expected #{test.inspect} to be truthy")) unless test
      true
    end

    def refute(test, msg = nil)
      flunk(msg || (block_given? ? yield : "Expected #{test.inspect} to be falsy")) if test
      true
    end

    def assert_equal(exp, act, msg = nil)
      assert(exp == act, msg) { "Expected #{exp.inspect}, got #{act.inspect}" }
    end

    def refute_equal(exp, act, msg = nil)
      refute(exp == act, msg) { "Expected #{act.inspect} not to equal #{exp.inspect}" }
    end

    def assert_same(exp, act, msg = nil)
      assert(exp.equal?(act), msg) { "Expected #{act.inspect} to be the same object as #{exp.inspect}" }
    end

    def refute_same(exp, act, msg = nil)
      refute(exp.equal?(act), msg) { "Expected #{act.inspect} not to be the same object as #{exp.inspect}" }
    end

    def assert_nil(obj, msg = nil)
      assert(nil.equal?(obj), msg) { "Expected #{obj.inspect} to be nil" }
    end

    def refute_nil(obj, msg = nil)
      refute(nil.equal?(obj), msg) { "Expected #{obj.inspect} not to be nil" }
    end

    def assert_predicate(obj, pred, msg = nil)
      assert(obj.__send__(pred), msg) { "Expected #{obj.inspect} to be #{pred}" }
    end

    def refute_predicate(obj, pred, msg = nil)
      refute(obj.__send__(pred), msg) { "Expected #{obj.inspect} not to be #{pred}" }
    end

    def assert_kind_of(klass, obj, msg = nil)
      assert(obj.kind_of?(klass), msg) { "Expected #{obj.inspect} to be a kind of #{klass}, not #{obj.class}" }
    end

    def assert_instance_of(klass, obj, msg = nil)
      assert(obj.instance_of?(klass), msg) { "Expected #{obj.inspect} to be an instance of #{klass}, not #{obj.class}" }
    end

    def assert_match(pattern, str, msg = nil)
      pattern = Regexp.new(Regexp.escape(pattern)) if pattern.is_a?(String)
      assert(pattern.match?(str), msg) { "Expected #{pattern.inspect} to match #{str.inspect}" }
    end

    # Returns the exception, so its message can be checked too.
    def assert_raise(*classes, msg: nil)
      classes = [StandardError] if classes.empty?
      begin
        yield
      rescue AssertionFailed
        raise
      rescue Exception => e
        return e if classes.any? { |c| e.is_a?(c) }
        flunk(msg || "Expected #{classes.join(" or ")}, got #{e.class}: #{e.message}")
      end
      flunk(msg || "Expected #{classes.join(" or ")}, nothing was raised")
    end

    # Each warning the block emits must match one of the patterns, in order, and
    # none reaches stderr.
    def assert_warning(*patterns)
      warnings = Warnings.capture { yield }
      matched = warnings.size == patterns.size &&
        patterns.zip(warnings).all? { |pat, w| pat.is_a?(Regexp) ? pat.match?(w) : pat == w }
      assert(matched) { "Expected warnings #{patterns.inspect}, got #{warnings.inspect}" }
    end
  end

  # Routes Warning.warn to the innermost assert_warning while one is running.
  module Warnings
    def self.capture
      saved = Thread.current[:zruby_warnings]
      Thread.current[:zruby_warnings] = captured = []
      yield
      captured
    ensure
      Thread.current[:zruby_warnings] = saved
    end

    def warn(msg, category: nil)
      if (captured = Thread.current[:zruby_warnings])
        captured << msg
        nil
      else
        super
      end
    end
  end
  Warning.singleton_class.prepend Warnings

  class TestCase
    include Assertions

    @cases = []

    class << self
      def inherited(klass)
        super
        TestCase.cases << klass
      end

      def cases = TestCase.instance_variable_get(:@cases)

      def tests = public_instance_methods(true).grep(/\Atest_/).sort
    end

    def setup; end
    def teardown; end
  end

  module Runner
    Failure = Struct.new(:name, :error)

    def self.run(argv)
      filter = parse(argv)
      failures = []
      ran = 0
      TestCase.cases.each do |klass|
        klass.tests.each do |test|
          name = "#{klass}##{test}"
          next if filter && !filter.match?(test.to_s) && !filter.match?(name)
          ran += 1
          error = run_one(klass, test)
          failures << Failure.new(name, error) if error
        end
      end
      failures.each_with_index { |f, i| report(i + 1, f) }
      # A typo in `-n` shouldn't pass. `zig build rtest` hands every file the same
      # `-n` and asks for `--count=FILE`, then checks the total across files.
      if (count_file = argv.find { |a| a.start_with?("--count=") })
        File.write(count_file.delete_prefix("--count="), ran.to_s)
      elsif filter && ran.zero?
        $stderr.puts "No tests match -n #{argv[argv.index("-n") + 1]}"
        return false
      end
      failures.empty?
    end

    def self.parse(argv)
      i = argv.index("-n") or return nil
      pat = argv[i + 1] or abort "-n needs a test name or /pattern/"
      pat.start_with?("/") && pat.end_with?("/") ? Regexp.new(pat[1...-1]) : /\A#{Regexp.escape(pat)}\z/
    end

    def self.run_one(klass, test)
      obj = klass.new
      error = nil
      begin
        obj.setup
        obj.__send__(test)
      rescue Exception => e
        raise if e.is_a?(SystemExit) || e.is_a?(Interrupt)
        error = e
      end
      begin
        obj.teardown
      rescue Exception => e
        raise if e.is_a?(SystemExit) || e.is_a?(Interrupt)
        error ||= e
      end
      error
    end

    def self.report(n, failure)
      e = failure.error
      kind = e.is_a?(AssertionFailed) ? "Failure" : "Error"
      # Skip the assertion that raised, and stop at the runner that called the test.
      trace = (e.backtrace || []).drop_while { |l| l.start_with?(__FILE__) }
        .take_while { |l| !l.start_with?(__FILE__) }
      trace.pop while trace.last&.start_with?("<internal:")
      where = trace.find { |l| l.start_with?($0) } || trace.first
      $stderr.puts "#{n}) #{kind}: #{failure.name} [#{where}]"
      if e.is_a?(AssertionFailed)
        $stderr.puts "   #{e.message}"
      else
        $stderr.puts "   #{e.class}: #{e.message}"
        trace.first(10).each { |l| $stderr.puts "     #{l}" }
      end
      $stderr.puts
    end
  end
end

at_exit do
  if $!.nil?
    GC.stress = stress
    exit(ZRuby::Runner.run(ARGV))
  end
end
