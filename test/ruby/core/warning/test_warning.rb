# frozen_string_literal: true

require_relative "../../helper"

class TestWarning < ZRuby::TestCase
  def kw_helper a: 1, b: 2
    [a, b]
  end

  def test_categories
    assert_equal %i[deprecated experimental performance strict_unused_block], Warning.categories
    assert_raise(ArgumentError) { Warning[:noop] }
    assert_raise(ArgumentError) { Warning[:noop] = true }
    assert_raise(ArgumentError) { Warning.warn "foo", category: :noop }
  end

  def test_inline_eval_keyword_arguments
    assert_equal [10, 20], eval("kw_helper(a: 10, b: 20)")
    assert_equal [1, 99], eval("kw_helper(b: 99)")
  end

  def test_parser_warnings_and_categories
    captured = []
    capturing = true
    mod = Module.new do
      define_method :warn do |msg, category: nil|
        if capturing
          captured << [msg, category]
          :non_nil_from_override
        else
          super msg, category: category
        end
      end
    end
    Warning.singleton_class.prepend mod

    orig_verbose = $VERBOSE
    orig_dep = Warning[:deprecated]
    orig_exp = Warning[:experimental]
    begin
      $VERBOSE = false
      eval "{ key: :a, key: :b }"
      assert_equal 1, captured.size
      assert captured[0][0].include?("duplicated")
      assert_nil captured[0][1]

      # Duplicate parser warnings on the same line are not deduplicated.
      captured.clear
      eval "{ a: 1, a: 2, a: 3 }"
      assert_equal 2, captured.size

      # Verbose-only parser warnings (e.g. unused local) only fire when $VERBOSE == true.
      captured.clear
      $VERBOSE = false
      eval "def _zruby_warn_unused_test; unused_var = 1; end"
      assert_equal [], captured
      $VERBOSE = true
      eval "def _zruby_warn_unused_test2; unused_var = 1; end"
      assert_equal 1, captured.size

      # Parser warnings are emitted even when the same source has a SyntaxError.
      captured.clear
      $VERBOSE = true
      assert_raise(SyntaxError) { eval "a = 1\n1 +" }
      assert_equal 1, captured.size
      assert captured[0][0].include?("interpreted as binary operator")

      captured.clear
      $VERBOSE = nil
      eval "{ key: :a, key: :b }"
      assert_equal [], captured

      $VERBOSE = false
      Warning[:deprecated] = false
      assert_nil Kernel.warn("suppressed", category: :deprecated)
      assert_equal [], captured

      Warning[:deprecated] = true
      assert_nil Kernel.warn("dep msg", category: :deprecated)
      assert_equal 1, captured.size
      assert_equal "dep msg\n", captured[0][0]
      assert_equal :deprecated, captured[0][1]

      captured.clear
      Warning[:experimental] = true
      assert_nil eval('warn "exp msg", category: :experimental')
      assert_equal 1, captured.size
      assert_equal "exp msg\n", captured[0][0]
      assert_equal :experimental, captured[0][1]

      captured.clear
      assert_nil Kernel.warn("str cat", category: "deprecated")
      assert_equal 1, captured.size
      assert_equal :deprecated, captured[0][1]
    ensure
      capturing = false
      Warning[:deprecated] = orig_dep
      Warning[:experimental] = orig_exp
      $VERBOSE = orig_verbose
    end
  end
end
