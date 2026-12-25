# frozen_string_literal: true

require_relative "../../helper"
require "getoptlong"
require "stringio"

class TestGetoptLong < ZRuby::TestCase
  def with_argv args
    saved = ARGV.dup
    ARGV.replace args
    yield
  ensure
    ARGV.replace saved
  end

  def with_env key, value
    had = ENV.key?(key)
    old = ENV[key]
    ENV[key] = value
    yield
  ensure
    if had
      ENV[key] = old
    else
      ENV.delete key
    end
  end

  def test_constants_and_aliases
    assert_equal "0.2.1", GetoptLong::VERSION
    assert_equal [0, 1, 2], GetoptLong::ORDERINGS
    assert_equal [0, 1, 2], GetoptLong::ARGUMENT_FLAGS
    assert_equal 0, GetoptLong::STATUS_YET
    assert_equal 1, GetoptLong::STATUS_STARTED
    assert_equal 2, GetoptLong::STATUS_TERMINATED
    assert_equal GetoptLong.instance_method(:get), GetoptLong.instance_method(:get_option)
    assert_equal GetoptLong.instance_method(:each), GetoptLong.instance_method(:each_option)
    assert_equal GetoptLong.instance_method(:quiet), GetoptLong.instance_method(:quiet?)
    assert_equal GetoptLong.instance_method(:error), GetoptLong.instance_method(:error?)
  end

  def test_long_and_short_options_with_catenation_and_abbreviations
    with_argv %w[-vq -s10k --ch --si=20m --size 30g -- -v rest] do
      opts = GetoptLong.new(
        ["--size", "-s", GetoptLong::REQUIRED_ARGUMENT],
        ["--verbose", "-v", GetoptLong::NO_ARGUMENT],
        ["--query", "-q", GetoptLong::NO_ARGUMENT],
        ["--check", "--valid", "-c", GetoptLong::NO_ARGUMENT]
      )
      opts.quiet = true

      seen = []
      opts.each { |opt, arg| seen << [opt, arg] }
      assert_equal [
        ["--verbose", ""],
        ["--query", ""],
        ["--size", "10k"],
        ["--check", ""],
        ["--size", "20m"],
        ["--size", "30g"]
      ], seen
      assert_equal %w[-v rest], ARGV
      assert_predicate opts, :terminated?
      assert_nil opts.get
    end
  end

  def test_optional_arguments
    with_argv %w[--opt val --opt --next -o -oattached -o nextval --opt=eq --opt=] do
      opts = GetoptLong.new(
        ["--opt", "-o", GetoptLong::OPTIONAL_ARGUMENT],
        ["--next", GetoptLong::NO_ARGUMENT]
      )
      opts.quiet = true

      seen = []
      opts.each { |opt, arg| seen << [opt, arg] }
      assert_equal [
        ["--opt", "val"],
        ["--opt", ""],
        ["--next", ""],
        ["--opt", ""],
        ["--opt", "attached"],
        ["--opt", "nextval"],
        ["--opt", "eq"],
        ["--opt", ""]
      ], seen
    end
  end

  def test_orderings_permute_require_order_and_return_in_order
    with_env "POSIXLY_CORRECT", nil do
      # PERMUTE
      with_argv %w[a --flag b --val x c] do
        opts = GetoptLong.new(["--flag", GetoptLong::NO_ARGUMENT], ["--val", GetoptLong::REQUIRED_ARGUMENT])
        assert_equal GetoptLong::PERMUTE, opts.ordering
        seen = []
        opts.each { |opt, arg| seen << [opt, arg] }
        assert_equal [["--flag", ""], ["--val", "x"]], seen
        assert_equal %w[a b c], ARGV
      end

      # REQUIRE_ORDER
      with_argv %w[--flag a --val x] do
        opts = GetoptLong.new(["--flag", GetoptLong::NO_ARGUMENT], ["--val", GetoptLong::REQUIRED_ARGUMENT])
        opts.ordering = GetoptLong::REQUIRE_ORDER
        seen = []
        opts.each { |opt, arg| seen << [opt, arg] }
        assert_equal [["--flag", ""]], seen
        assert_equal %w[a --val x], ARGV
      end

      # RETURN_IN_ORDER
      with_argv %w[a --flag b --val x] do
        opts = GetoptLong.new(["--flag", GetoptLong::NO_ARGUMENT], ["--val", GetoptLong::REQUIRED_ARGUMENT])
        opts.ordering = GetoptLong::RETURN_IN_ORDER
        seen = []
        opts.each { |opt, arg| seen << [opt, arg] }
        assert_equal [["", "a"], ["--flag", ""], ["", "b"], ["--val", "x"]], seen
        assert_equal [], ARGV
      end
    end
  end

  def test_errors_and_quiet_mode
    # AmbiguousOption
    with_argv %w[--x] do
      opts = GetoptLong.new(["--xxx", GetoptLong::NO_ARGUMENT], ["--xyz", GetoptLong::NO_ARGUMENT])
      opts.quiet = true
      assert_predicate opts, :quiet?
      err = assert_raise(GetoptLong::AmbiguousOption) { opts.get }
      assert_equal "option `--x' is ambiguous between --xxx, --xyz", err.message
      assert_equal GetoptLong::AmbiguousOption, opts.error
      assert_equal err.message, opts.error_message
      assert_nil opts.get
      assert_raise(RuntimeError) { opts.terminate }
    end

    # InvalidOption (long and short)
    with_argv %w[--nope] do
      opts = GetoptLong.new(["--ok", GetoptLong::NO_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::InvalidOption) { opts.get }
      assert_equal "unrecognized option `--nope'", err.message
    end

    with_argv %w[-z] do
      opts = GetoptLong.new(["-a", GetoptLong::NO_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::InvalidOption) { opts.get }
      assert_equal "invalid option -- z", err.message
    end

    # MissingArgument (long and short)
    with_argv %w[--size] do
      opts = GetoptLong.new(["--size", "-s", GetoptLong::REQUIRED_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::MissingArgument) { opts.get }
      assert_equal "option `--size' requires an argument", err.message
    end

    with_argv %w[-s] do
      opts = GetoptLong.new(["--size", "-s", GetoptLong::REQUIRED_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::MissingArgument) { opts.get }
      assert_equal "option requires an argument -- s", err.message
    end

    # NeedlessArgument
    with_argv %w[--flag=123] do
      opts = GetoptLong.new(["--flag", GetoptLong::NO_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::NeedlessArgument) { opts.get }
      assert_equal "option `--flag' doesn't allow an argument", err.message
    end

    # Non-quiet writes to $stderr
    with_argv %w[--bad] do
      opts = GetoptLong.new
      saved_err = $stderr
      buf = StringIO.new
      begin
        $stderr = buf
        assert_raise(GetoptLong::InvalidOption) { opts.get }
      ensure
        $stderr = saved_err
      end
      assert_equal "#{$0}: unrecognized option `--bad'\n", buf.string
    end
  end

  def test_multiline_and_single_dash_non_option
    with_argv ["--size=\n10k\n", "-", "tail"] do
      opts = GetoptLong.new(["--size", GetoptLong::REQUIRED_ARGUMENT])
      opts.quiet = true
      assert_equal ["--size", "\n10k\n"], opts.get
      assert_nil opts.get
      assert_equal ["-", "tail"], ARGV
    end

    with_argv ["-s\nval\n"] do
      opts = GetoptLong.new(["-s", GetoptLong::REQUIRED_ARGUMENT])
      opts.quiet = true
      assert_equal ["-s", "\nval\n"], opts.get
    end
  end

  def test_set_options_validation_clears_on_error
    opts = GetoptLong.new(["--ok", GetoptLong::NO_ARGUMENT])
    opts.quiet = true
    assert_raise(ArgumentError) { opts.set_options [GetoptLong::NO_ARGUMENT] }
    assert_raise(ArgumentError) { opts.set_options ["--a", 123, GetoptLong::NO_ARGUMENT] }
    assert_raise(ArgumentError) { opts.set_options ["--", GetoptLong::NO_ARGUMENT] }
    assert_raise(ArgumentError) { opts.set_options ["-", GetoptLong::NO_ARGUMENT] }
    assert_raise(ArgumentError) { opts.set_options ["-ab", GetoptLong::NO_ARGUMENT] }

    # Partial registration before a later invalid option is cleared
    assert_raise ArgumentError do
      opts.set_options(
        ["--first", GetoptLong::NO_ARGUMENT],
        ["--second", "-bad", GetoptLong::NO_ARGUMENT]
      )
    end
    with_argv %w[--first] do
      assert_raise(GetoptLong::InvalidOption) { opts.get }
      refute_predicate opts, :terminated?
    end

    fresh = GetoptLong.new
    assert_same fresh, fresh.set_options(["--fresh", GetoptLong::NO_ARGUMENT])
  end

  def test_ordering_and_set_options_state_errors
    opts = GetoptLong.new
    err = assert_raise(ArgumentError) { opts.ordering = 99 }
    assert_equal "invalid ordering `99'", err.message

    with_argv %w[--a --b] do
      opts = GetoptLong.new(
        ["--a", GetoptLong::NO_ARGUMENT],
        ["--b", GetoptLong::NO_ARGUMENT]
      )
      opts.quiet = true
      assert_equal ["--a", ""], opts.get
      err = assert_raise(ArgumentError) { opts.ordering = GetoptLong::REQUIRE_ORDER }
      assert_equal "argument error", err.message
      assert_equal ArgumentError, opts.error
      assert_equal "argument error", opts.error_message
    end

    with_argv %w[--a --b] do
      opts = GetoptLong.new(
        ["--a", GetoptLong::NO_ARGUMENT],
        ["--b", GetoptLong::NO_ARGUMENT]
      )
      opts.quiet = true
      assert_equal ["--a", ""], opts.get
      err = assert_raise(RuntimeError) { opts.set_options(["--c", GetoptLong::NO_ARGUMENT]) }
      assert_equal "invoke set_options, but option processing has already started", err.message
    end
  end

  def test_each_return_values_and_blockless
    with_argv %w[--foo --bar] do
      opts = GetoptLong.new(
        ["--foo", GetoptLong::NO_ARGUMENT],
        ["--bar", GetoptLong::NO_ARGUMENT]
      )
      assert_equal :found, opts.each { |opt, _| break :found if opt == "--foo" }
    end

    with_argv %w[--foo] do
      opts = GetoptLong.new(["--foo", GetoptLong::NO_ARGUMENT])
      enum = Enumerator.new { :final_val }
      assert_equal :final_val, opts.each { enum.next }
    end

    with_argv [] do
      opts = GetoptLong.new(["--foo", GetoptLong::NO_ARGUMENT])
      assert_nil opts.each
    end

    with_argv %w[--foo] do
      opts = GetoptLong.new(["--foo", GetoptLong::NO_ARGUMENT])
      assert_raise(LocalJumpError) { opts.each }
    end
  end

  def test_subclass_set_error_non_string_message
    sub = Class.new(GetoptLong) do
      def trigger = set_error GetoptLong::InvalidOption, 123
    end
    opts = sub.new
    opts.quiet = true
    assert_raise(GetoptLong::InvalidOption) { opts.trigger }
    assert_equal 123, opts.error_message
    refute_predicate opts, :terminated?
  end

  def test_early_terminate_restores_permuted_non_options_and_posixly_correct
    with_env "POSIXLY_CORRECT", nil do
      with_argv %w[a b --foo c --bar] do
        opts = GetoptLong.new(
          ["--foo", GetoptLong::NO_ARGUMENT],
          ["--bar", GetoptLong::NO_ARGUMENT]
        )
        assert_equal ["--foo", ""], opts.get
        assert_same opts, opts.terminate
        assert_nil opts.terminate
        assert_equal %w[a b c --bar], ARGV
      end
    end

    with_env "POSIXLY_CORRECT", "" do
      opts = GetoptLong.new
      assert_equal GetoptLong::REQUIRE_ORDER, opts.ordering
      opts.ordering = GetoptLong::PERMUTE
      assert_equal GetoptLong::REQUIRE_ORDER, opts.ordering
    end
  end

  def test_special_token_edge_cases
    # --= is treated as short option '-' with rest '-=' -> invalid option -- -
    with_argv %w[--=] do
      opts = GetoptLong.new(["--foo", GetoptLong::NO_ARGUMENT])
      opts.quiet = true
      err = assert_raise(GetoptLong::InvalidOption) { opts.get }
      assert_equal "invalid option -- -", err.message
    end

    # OPTIONAL_ARGUMENT at EOF, before '-', and before '--'
    with_argv %w[--opt - --opt -- --opt] do
      opts = GetoptLong.new(["--opt", GetoptLong::OPTIONAL_ARGUMENT])
      opts.quiet = true
      assert_equal ["--opt", "-"], opts.get
      assert_equal ["--opt", ""], opts.get
      assert_nil opts.get
      assert_equal %w[--opt], ARGV
    end

    with_argv %w[--opt] do
      opts = GetoptLong.new(["--opt", GetoptLong::OPTIONAL_ARGUMENT])
      assert_equal ["--opt", ""], opts.get
    end
  end

  def test_subclass_non_bool_terminated_and_protected_set_error
    custom_status = Object.new
    def custom_status.==(_other) = 42

    sub = Class.new(GetoptLong) do
      def set_custom_status val
        @status = val
      end
    end
    opts = sub.new
    opts.set_custom_status custom_status
    assert_equal 42, opts.terminated?

    assert_raise(NoMethodError) { opts.set_error GetoptLong::InvalidOption, "boom" }
  end

  def test_large_non_option_argv_terminate_and_match_data_preservation
    with_env "POSIXLY_CORRECT", nil do
      count = GC.stress ? 100 : 50_000
      non_opts = Array.new(count, "x")
      with_argv non_opts + ["--flag", "tail"] do
        opts = GetoptLong.new(["--flag", GetoptLong::NO_ARGUMENT])
        assert_equal ["--flag", ""], opts.get
        assert_nil opts.get
        assert_equal count + 1, ARGV.length
        assert_equal "x", ARGV.first
        assert_equal "tail", ARGV.last
      end
    end

    # Non-capturing checks in set_options and non-option scanning do not clobber $~
    "sentinel" =~ /(sentinel)/
    saved_match = $~
    opts = GetoptLong.new(["--flag", "-f", GetoptLong::NO_ARGUMENT])
    assert_same saved_match, $~

    with_argv %w[plain_arg] do
      opts.ordering = GetoptLong::REQUIRE_ORDER
      assert_nil opts.get
      assert_same saved_match, $~
    end
  end
end
