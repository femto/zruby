# frozen_string_literal: true

require_relative "../../helper"
require "ripper"
require "stringio"

class TestRipper < ZRuby::TestCase
  class Comments < Ripper
    attr_reader :found

    def on_comment(text) = (@found ||= []) << [lineno, column, text]
  end

  class Calls < Ripper::SexpBuilder
    def self.in(source) = new(source).tap(&:parse).names

    def names = @names ||= []

    def on_vcall(name)
      names << name[1]
      super
    end
  end

  class Upcase < Ripper::Filter
    def on_ident(text, out) = out << text.upcase
    def on_default(_event, text, out) = out << text
  end

  def test_sexp
    assert_equal(
      [:program, [[:def, [:@ident, "a", [1, 4]], [:params, nil, nil, nil, nil, nil, nil, nil], [:bodystmt, [[:@int, "1", [1, 7]]], nil, nil, nil]]]],
      Ripper.sexp("def a; 1; end")
    )
    assert_equal [:program, [:stmts_add, [:stmts_new], [:vcall, [:@ident, "a", [1, 0]]]]], Ripper.sexp_raw("a")
    assert_equal [:program, [[:vcall, [:@ident, "a", [5, 0]]]]], Ripper.sexp("a", "file.rb", 5)
    assert_equal [:program, [[:vcall, [:@ident, "a", [1, 0]]]]], Ripper.sexp(StringIO.new("a"))
    assert_nil Ripper.sexp("def")
    assert_raise(SyntaxError) { Ripper.sexp("def", raise_errors: true) }
  end

  def test_lex
    assert_equal(
      [[[1, 0], :on_ident, "a", "CMDARG"], [[1, 1], :on_sp, " ", "CMDARG"], [[1, 2], :on_op, "=", "BEG"], [[1, 3], :on_sp, " ", "BEG"], [[1, 4], :on_int, "1", "END"]],
      Ripper.lex("a = 1").map { |*token, state| [*token, state.to_s] }
    )
    assert_equal ["x", " ", "=", " ", "<<~A", "\n", "  ", "b\n", "A\n"], Ripper.tokenize("x = <<~A\n  b\nA\n")
    assert_equal [[5, 0], :on_ident, "a"], Ripper.lex("a", "file.rb", 5)[0][0, 3]
  end

  def test_subclasses_get_events
    comments = Comments.new("a # one\n# two\n")
    comments.parse
    assert_equal [[1, 2, "# one\n"], [2, 0, "# two\n"]], comments.found
    assert_equal ["foo", "bar"], Calls.in("foo; x = bar")
  end

  def test_filter
    assert_equal "A = B(1) # c", Upcase.new("a = b(1) # c").parse(+"")
  end

  def test_lexer
    lexer = Ripper::Lexer.new("a = 1", "file.rb", 3)
    assert_equal ["a", " ", "=", " ", "1"], lexer.tokenize
    assert_equal [], lexer.errors
    assert_equal [[3, 0], :on_ident, "a"], Ripper::Lexer.new("a", "file.rb", 3).parse.first.to_a[0, 3]

    broken = Ripper::Lexer.new("def (", "file.rb", 3)
    broken.parse
    assert_equal false, broken.errors.empty?
    assert_equal 3, broken.errors.first.pos[0]
  end

  def test_error_and_end
    broken = Ripper.new("def")
    broken.parse
    assert_equal true, broken.error?

    ended = Ripper.new("1\n__END__\n2")
    ended.parse
    assert_equal false, ended.error?
    assert_equal true, ended.end_seen?
  end

  def test_slice
    assert_equal "'b'", Ripper.slice("a = 'b'", "tstring_beg tstring_content tstring_end")
    assert_equal "b", Ripper.slice("a = 'b'", "tstring_beg $(tstring_content) tstring_end", 1)
    assert_equal " = ", Ripper.slice("a = 1", "[sp op]+")
    assert_nil Ripper.slice("a = 1", "comment")
    assert_equal "a", Ripper.token_match("a = 1", "ident").string
  end

  def test_slice_with_a_bad_pattern
    {
      "foo" => "unknown token: foo",
      "a|b" => 'invalid char in pattern: "|"',
      "(ident" => /unmatched parenthesis/
    }.each do |pattern, message|
      error = assert_raise(Ripper::TokenPattern::CompileError) { Ripper.slice("a", pattern) }
      assert message === error.message, error.message
    end
  end

  def test_dedent_string
    [["  a", 1, 1, " a"], ["  a", 8, 2, "a"], ["\t  a", 9, 2, " a"], ["a", 2, 0, "a"]].each do |text, width, removed, left|
      input = text.dup
      assert_equal removed, Ripper.dedent_string(input, width)
      assert_equal left, input
    end
  end

  def test_debugging_does_nothing
    ripper = Ripper.new("1")
    assert_equal false, ripper.yydebug
    ripper.yydebug = 1
    assert_equal true, ripper.yydebug
    assert_equal $stdout, ripper.debug_output
    ripper.debug_output = nil
    assert_nil ripper.debug_output
  end

  def test_constants
    assert_equal "0.1.0", Ripper::Version
    assert_equal Ripper::PARSER_EVENTS + Ripper::SCANNER_EVENTS, Ripper::EVENTS
  end
end
