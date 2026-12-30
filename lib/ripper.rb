# frozen_string_literal: true

# Ripper on top of prism's translation layer, plus what that leaves out.

begin
  require "prism"
rescue LoadError => error
  # Bundler hides prism from a bundle that doesn't list it, but `ripper` isn't a gem
  # and has to load anyway. prism autoloads its parts, so it needs the path as well.
  raise unless error.path == "prism" && defined?(Gem::ZRubyEmbedded)

  prism = Gem::ZRubyEmbedded.bundled_stubs.find { |stub| stub.name == "prism" }
  $LOAD_PATH.concat prism.full_require_paths
  require "prism"
end

Ripper = Prism::Translation::Ripper

class Ripper
  Version = "0.1.0"

  # Prism's parser has no trace to print, so these only remember what they're given.
  attr_writer :debug_output

  def debug_output
    defined?(@debug_output) ? @debug_output : $stdout
  end

  def yydebug
    @yydebug || false
  end

  def yydebug= flag
    @yydebug = flag ? true : false
  end

  class Lexer
    def tokenize(**)
      parse(**).map(&:tok)
    end

    def errors
      result.errors.map do |error|
        location = error.location
        Elem.new([location.start_line, location.start_column], :on_parse_error, location.slice, 0, error.message)
      end
    end
  end

  # Removes up to `width` columns of leading whitespace from `input` itself, and
  # returns how many characters that was.
  def self.dedent_string input, width
    allocate.send(:dedent_string, input, width)
  end

  # The text of the first tokens in `src` that match `pattern`, or of its `n`th group.
  # A pattern is a regular expression whose characters are token names, and whose
  # groups are written `$(...)`.
  def self.slice src, pattern, n = 0
    token_match(src, pattern)&.string(n)
  end

  def self.token_match src, pattern
    TokenPattern.compile(pattern).match(src)
  end

  # Prism's own version always starts at line 1.
  private def result
    @result ||= Prism.parse(source, line: lineno, partial_script: true, version: "current", freeze: true, encoding: source.encoding)
  end

  class TokenPattern
    class Error < ::StandardError; end
    class CompileError < Error; end
    class MatchError < Error; end

    # A character to stand for each token in a Regexp.
    CODES = SCANNER_EVENTS.zip([*"a".."z", *"A".."Z", *"0".."9"]).to_h.freeze
    raise "too many tokens" if CODES.value?(nil)
    private_constant :CODES

    singleton_class.alias_method :compile, :new

    def initialize pattern
      if (bad = pattern[/[^\w\s$()\[\]{}?*+.]/])
        raise CompileError, "invalid char in pattern: #{bad.inspect}"
      end

      source = pattern.scan(/\w+|\$\(|[()\[\]{}?*+.]/).map do |part|
        case part
        when "$(" then "("
        when "(" then "(?:"
        when /\w/ then code(part)
        else part
        end
      end
      @regexp = Regexp.new(source.join)
    rescue RegexpError => error
      raise CompileError, error.message
    end

    def match src
      match_list(Ripper.lex(src))
    end

    def match_list tokens
      found = @regexp.match(tokens.map { |_, type,| code(type.name.delete_prefix("on_")) }.join)
      found && MatchData.new(tokens, found)
    end

    private

    def code name
      CODES[name.to_sym] or raise CompileError, "unknown token: #{name}"
    end

    class MatchData
      def initialize tokens, match
        @tokens = tokens
        @match = match
      end

      def string n = 0
        @tokens[@match.begin(n)...@match.end(n)].map { |token| token[2] }.join
      end
    end
  end
end
