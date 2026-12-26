require_relative "../helper"
require "coverage"
require "tempfile"

class TestCoverage < ZRuby::TestCase
  def setup
    @file = Tempfile.create(["coverage", ".rb"])
    @file.close
    @path = File.realpath(@file.path)
  end

  def teardown
    Coverage.result(stop: true, clear: true) unless Coverage.state == :idle
    File.unlink(@path)
  end

  def run_source(source)
    File.write(@path, source)
    load @path
  end

  def lines(source, **options)
    Coverage.start(lines: true, **options)
    run_source(source)
    Coverage.result.fetch(@path).fetch(:lines)
  end

  def test_counts_each_time_a_line_runs
    assert_equal [1, 1, 3, nil, 1, 0, nil, 1], lines(<<~RUBY)
      i = 0
      while i < 3
        i += 1
      end
      if i > 5
        i = 5
      end
      p i if i > 5
    RUBY
  end

  def test_methods_and_blocks
    assert_equal [1, 2, nil, 3, 3, nil, 1, 3, nil], lines(<<~RUBY)
      def self.twice(x)
        yield(x) + yield(x)
      end
      twice(1) do |n| n; end
      twice(1) { |n| n }

      3.times do
        String.new
      end
    RUBY
  end

  def test_code_after_a_jump_never_ran
    assert_equal [1, 1, 0, 0, nil, 1, 1, 1, 0, nil], lines(<<~RUBY)
      def self.leaves
        return 1
        String.new
        String.new
      end
      leaves
      loop do
        break
        String.new
      end
    RUBY
  end

  def test_rescue_and_ensure
    assert_equal [nil, 1, 0, nil, 0, nil, 1, nil, 1, nil], lines(<<~RUBY)
      begin
        raise "x"
        String.new
      rescue ArgumentError
        String.new
      rescue
        String.new
      ensure
        String.new
      end
    RUBY
  end

  def test_a_line_counts_where_its_first_value_is_made
    assert_equal [nil, 1, 1, nil, 1, nil, nil, nil, nil], lines(<<~'RUBY')
      x =
        Object.new
      x
        .to_s
      y = {
        a: 1,
        "b" => <<~TEXT }
          #{x}
        TEXT
    RUBY
  end

  def test_unused_values_and_code_that_cannot_run_are_not_counted
    assert_equal [nil, 1, nil, nil, nil, nil, nil, 1], lines(<<~RUBY)
      :symbol
      x = 1
      x
      x = x
      if false
        String.new
      end
      String.new
    RUBY
  end

  def test_constant_predicates_are_not_counted
    ["1", "1r", "1i", ":a", "'a'", "__LINE__", "__ENCODING__", "-> { x }", "(1r)", "1 && 1r", "nil || 1", "1 || x"].each do |predicate|
      assert_equal [nil, 1, nil, nil, nil], lines(<<~RUBY), predicate
        if #{predicate}
          String.new
        else
          String.new
        end
      RUBY
      assert_equal [nil, nil, nil, 1, nil], lines(<<~RUBY), predicate
        unless #{predicate}
          String.new
        else
          String.new
        end
      RUBY
    end
    assert_equal [nil, nil, nil, 1, nil], lines("if nil && x\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 0, nil, 1, nil], lines("if (nil)\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 1, nil], lines("while (1r)\n  break\nend\n")
    assert_equal [1, nil, 1, 1, nil], lines("x = 1\nif 1r &&\n    x\n  String.new\nend\n")
    assert_equal [nil, 1], lines("x = nil ||\n  String.new\n")
  end

  # CRuby leaves out the body of a lambda that is tested directly.
  def test_a_lambda_tested_directly_is_left_out
    ["if", "unless"].each do |keyword|
      assert_equal [nil, nil, nil, nil, 1], lines("#{keyword} -> {\n  foo\n}\nend\nString.new\n"), keyword
    end
    assert_equal [1, 1, nil, nil, 1, nil], lines("x = 1\nif x && -> {\n  foo\n}\n  String.new\nend\n")
    assert_equal [1, nil, nil, 1, 1, nil], lines("x = 1\nif -> {\n  foo\n} && x\n  String.new\nend\n")
  end

  def test_other_lambdas_in_a_predicate_are_counted
    assert_equal [1, 0, nil, 1, nil, 0, nil], lines("if (-> {\n  foo\n})\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [1, 1, 0, nil, 1, nil], lines("x = 1\nif x && (-> {\n  foo\n})\n  String.new\nend\n")
    assert_equal [nil, 0, nil, 1, nil, nil, nil], lines("if 1 || (-> {\n  foo\n})\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [nil, 0, nil, 1, nil, nil, nil], lines("if 1 || foo {\n  bar\n}\n  String.new\nelse\n  String.new\nend\n")
  end

  # CRuby compiles the right side anyway, then removes what it can tell is unreachable.
  def test_the_side_of_a_condition_that_never_runs
    ["x && nil &&", "x && false &&", "x && nil && y &&", "x || 1 ||"].each do |left|
      assert_equal [1, 1, nil, nil, nil], lines("x = y = nil\nif #{left}\n  (foo;\n  bar)\nend\n"), left
    end
    assert_equal [1, 1, 0, 0, nil], lines("x = nil\nif (x && nil) &&\n  (foo;\n  bar)\nend\n")
    assert_equal [1, nil, nil, nil, 0, nil, 1, nil], lines("x = 1\nif false &&\n  (foo;\n  bar) && foo {\n    bar\n  }\n  x.foo\nend\n")
  end

  # In a loop, it can only tell where to stop if what comes before can leave the loop.
  def test_the_side_of_a_loop_condition_that_never_runs
    source = "def self.foo(x)\n  %s\n    (foo;\n    bar)\n    baz\n  end\nend\n"
    ["while x && nil &&", "until x || 1 ||", "while x || nil &&", "until x || nil &&"].each do |left|
      assert_equal [1, 0, nil, nil, 0, nil, nil], lines(source % left), left
    end
    ["until x && nil &&", "while x || 1 ||", "while nil &&", "until nil &&", "while 1 ||", "until 1 ||", "while nil && x &&"].each do |left|
      assert_equal [1, 0, 0, 0, 0, nil, nil], lines(source % left), left
    end
  end

  # An `if` that makes a nil counts the line that CRuby compiled last.
  def test_a_missing_branch
    assert_equal [1, nil, nil, 1, nil], lines("x = 1\nif nil &&\n  foo(1)\n  bar\nend\n")
    assert_equal [1, nil, nil, 1, nil], lines("x = 1\nif false && (foo;\n  foo\n  bar)\nend\n")
    assert_equal [1, nil, 1, nil, nil], lines("x = 1\nunless 1 || (foo;\n  bar)\n  baz\nend\n")
    assert_equal [1, nil, nil, nil, 1], lines("x = 1\nif false\n  bar\nend\nx.to_s\n")
  end

  # In parentheses, only what CRuby makes ahead of time is constant.
  def test_constants_in_parentheses
    ["('a')", "(-> { x })", "(1 && 1)", "(nil || 1)"].each do |predicate|
      assert_equal [1, 1, nil, 0, nil], lines("if #{predicate}\n  String.new\nelse\n  String.new\nend\n"), predicate
    end
    ["(:a)", "((1))", "(begin; 1; end)"].each do |predicate|
      assert_equal [nil, 1, nil, nil, nil], lines("if #{predicate}\n  String.new\nelse\n  String.new\nend\n"), predicate
    end
    assert_equal [nil, nil, nil, 1, nil], lines("if (false)\n  String.new\nelse\n  String.new\nend\n")
    assert_equal [nil, nil, 1, nil, nil, nil], lines("# frozen_string_literal: true\nif ('a')\n  String.new\nelse\n  String.new\nend\n")
  end

  def test_a_call_without_a_receiver_counts_where_it_starts
    assert_equal [1, 1, nil, nil], lines("def self.foo(x) = x\nfoo(\n  String.new\n)\n")
  end

  # CRuby counts line endings, not lines.
  def test_a_last_line_without_a_newline_is_left_out
    assert_equal [], lines("x = 1")
    assert_equal [1], lines("x = 1\ny = 2")
  end

  def test_an_exception_keeps_what_ran
    Coverage.start
    assert_raise(RuntimeError) { run_source("x = 1\nraise 'x'\nx = 2\nx = 3\n") }
    assert_equal [1, 1, 0, 0], Coverage.result[@path]
  end

  def test_only_files_loaded_after_setup
    run_source("def self.before\n  1\nend\n")
    Coverage.start
    assert_equal({}, Coverage.result)
  end

  def test_loading_again_starts_over
    Coverage.start
    run_source("String.new\n")
    2.times { load @path }
    assert_equal [1], Coverage.result[@path]
  end

  def test_code_that_outlives_its_result
    Coverage.start
    run_source("$coverage_proc = -> {\n  String.new }\n")
    assert_equal [1, 0], Coverage.result[@path]
    $coverage_proc.call
    Coverage.start
    $coverage_proc.call
    assert_equal({}, Coverage.result)
  ensure
    $coverage_proc = nil
  end

  def test_threads
    Coverage.start
    run_source("4.times.map do\n  Thread.new do\n    1000.times do\n      String.new\n    end\n  end\nend.each(&:join)\n")
    assert_equal [1, 4, 4, 4000, nil, nil, nil], Coverage.result[@path]
  end

  def test_result_shape
    Coverage.start
    run_source("String.new\n")
    result = Coverage.peek_result
    assert_equal({ @path => [1] }, result)
    assert result.frozen?
    assert result[@path].frozen?
    Coverage.result

    Coverage.start(lines: true)
    run_source("String.new\n")
    assert_equal({ @path => { lines: [1] } }, Coverage.result)

    Coverage.start(lines: false)
    run_source("String.new\n")
    assert_equal({ @path => [1] }, Coverage.result)
  end

  def test_clear_and_stop
    Coverage.start
    run_source("$coverage_proc = -> {\n  String.new }\n")
    2.times { $coverage_proc.call }
    assert_equal [1, 2], Coverage.result(stop: false, clear: true)[@path]
    $coverage_proc.call
    assert_equal [0, 1], Coverage.result(stop: false, clear: false)[@path]
    assert_equal [0, 1], Coverage.result[@path]
    assert_equal :idle, Coverage.state
  ensure
    $coverage_proc = nil
  end

  def test_suspend_and_resume
    Coverage.setup
    assert_equal :suspended, Coverage.state
    run_source("$coverage_proc = -> {\n  String.new }\n")
    $coverage_proc.call
    Coverage.resume
    assert Coverage.running?
    3.times { $coverage_proc.call }
    Coverage.suspend
    refute Coverage.running?
    $coverage_proc.call
    assert_equal [0, 3], Coverage.result[@path]
  ensure
    $coverage_proc = nil
  end

  def test_errors
    assert_error("coverage measurement is not set up yet") { Coverage.resume }
    assert_error("coverage measurement is not running") { Coverage.suspend }
    assert_error("coverage measurement is not enabled") { Coverage.result }
    assert_error("coverage measurement is not enabled") { Coverage.peek_result }
    assert_error("cannot enable lines and oneshot_lines simultaneously") do
      Coverage.start(lines: true, oneshot_lines: true)
    end
    Coverage.start
    assert_error("coverage measurement is already setup") { Coverage.setup }
    assert_error("coverage measurement is already running") { Coverage.resume }
  end

  def assert_error(message, &)
    assert_equal message, assert_raise(RuntimeError, &).message
  end

  def test_eval
    source = "eval <<~R, nil, __FILE__, 2\n  String.new\n  String.new\nR\neval 'String.new\n'\n"
    assert_equal [1, nil, nil, nil, 1, nil], lines(source)

    Coverage.start(lines: true, eval: true)
    run_source(source)
    result = Coverage.result
    assert_equal [1, 1, 1, nil, 1, nil], result[@path][:lines]
    # Listed, but not counted without a file of its own.
    assert_equal [nil], result["(eval at #{@path}:5)"][:lines]
  end

  def test_eval_on_an_object
    Coverage.start(lines: true, eval: true)
    instance_eval("String.new\nString.new\n", "coverage_instance.rb")
    Class.new.class_eval("def a\n  1\nend\n", "coverage_class.rb")
    result = Coverage.result
    assert_equal [1, 1], result["coverage_instance.rb"][:lines]
    assert_equal [1, 0, nil], result["coverage_class.rb"][:lines]
  end

  def test_eval_line_numbers
    Coverage.start(lines: true, eval: true)
    eval("String.new\nString.new\n", binding, "coverage_later.rb", 3)
    eval("String.new\nString.new\nString.new\n", binding, "coverage_negative.rb", -1)
    eval("String.new\n", binding, "coverage_before.rb", -5)
    result = Coverage.result
    assert_equal [nil, nil, 1, 1], result["coverage_later.rb"][:lines]
    assert_equal [1], result["coverage_negative.rb"][:lines]
    refute result.key?("coverage_before.rb")
  end

  def test_line_stub
    File.write(@path, "x = 1\nif x\n  String.new\nend\n")
    assert_equal [0, 0, 0, nil], Coverage.line_stub(@path)
    assert_equal :idle, Coverage.state
    File.write(@path, "x = (")
    assert_raise(SyntaxError) { Coverage.line_stub(@path) }
  end

  def test_supported
    assert Coverage.supported?(:lines)
    assert Coverage.supported?(:eval)
    refute Coverage.supported?(:nonsense)
    assert_raise(TypeError) { Coverage.supported?("lines") }
  end
end
