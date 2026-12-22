# frozen_string_literal: true

# Since Ruby 4.0, \CGI is a small holder for various escaping methods, included from CGI::Escape
#
#    require 'cgi/escape'
#
#    CGI.escape("Ruby programming language")
#    #=> "Ruby+programming+language"
#    CGI.escapeURIComponent("Ruby programming language")
#    #=> "Ruby%20programming%20language"
#
# See CGI::Escape module for methods list and their description.
class CGI
  module Escape; end
  include Escape
  extend Escape
  module EscapeExt; end # :nodoc:
end

# Web-related escape/unescape functionality.
module CGI::Escape
  @@accept_charset = ::Encoding::UTF_8 unless defined?(@@accept_charset)

  # The set of special characters and their escaped values
  TABLE_FOR_ESCAPE_HTML__ = { # :nodoc:
    "'" => '&#39;',
    '&' => '&amp;',
    '"' => '&quot;',
    '<' => '&lt;',
    '>' => '&gt;',
  }

  ESCAPE_HTML_TABLE = TABLE_FOR_ESCAPE_HTML__.each_with_object({}) do |(k, v), h|
    h[k.b.freeze] = v.b.freeze
  end.freeze
  private_constant :ESCAPE_HTML_TABLE

  UNESCAPE_HTML_TABLE = {
    'apos'.b => "'".b.freeze,
    'amp'.b  => '&'.b.freeze,
    'quot'.b => '"'.b.freeze,
    'gt'.b   => '>'.b.freeze,
    'lt'.b   => '<'.b.freeze,
  }.freeze
  private_constant :UNESCAPE_HTML_TABLE

  ESCAPE_URI_TABLE = (0..255).each_with_object({}) do |b, h|
    c = b.chr(::Encoding::BINARY)
    h[c.freeze] = ("%%%02X" % b).b.freeze unless c.match?(/\A[a-zA-Z0-9_.\-~]\z/n)
  end.freeze
  private_constant :ESCAPE_URI_TABLE

  ESCAPE_FORM_TABLE = ESCAPE_URI_TABLE.merge(" ".b => "+".b.freeze).freeze
  private_constant :ESCAPE_FORM_TABLE

  UNESCAPE_URI_TABLE = begin
    hex = "0123456789abcdefABCDEF"
    table = {}
    hex.each_byte do |hi|
      hex.each_byte do |lo|
        key = ("%c%c%c" % [37, hi, lo]).b.freeze
        table[key] = key[1, 2].to_i(16).chr(::Encoding::BINARY).freeze
      end
    end
    table.freeze
  end
  private_constant :UNESCAPE_URI_TABLE

  # URL-encode a string into application/x-www-form-urlencoded.
  # Space characters (<tt>" "</tt>) are encoded with plus signs (<tt>"+"</tt>)
  #   url_encoded_string = CGI.escape("'Stop!' said Fred")
  #      # => "%27Stop%21%27+said+Fred"
  def escape(string)
    buffer = ::String.new(string)
    encoding = buffer.encoding
    buffer.force_encoding(::Encoding::BINARY)
    buffer.gsub!(/[^a-zA-Z0-9_.\-~]/n, ESCAPE_FORM_TABLE)
    buffer.force_encoding(encoding)
  end

  # URL-decode an application/x-www-form-urlencoded string with encoding(optional).
  #   string = CGI.unescape("%27Stop%21%27+said+Fred")
  #      # => "'Stop!' said Fred"
  def unescape(string, encoding = @@accept_charset)
    str = ::String.new(string)
    orig_encoding = str.encoding
    str.force_encoding(encoding)
    target_encoding = str.encoding
    str.force_encoding(::Encoding::BINARY)
    str.tr!("+", " ")
    str.gsub!(/%[0-9a-fA-F]{2}/n, UNESCAPE_URI_TABLE) if str.include?("%".b)
    str.force_encoding(target_encoding)
    str.force_encoding(orig_encoding) if target_encoding != orig_encoding && !str.valid_encoding?
    str
  end

  # URL-encode a string following RFC 3986
  # Space characters (<tt>" "</tt>) are encoded with (<tt>"%20"</tt>)
  #   url_encoded_string = CGI.escapeURIComponent("'Stop!' said Fred")
  #      # => "%27Stop%21%27%20said%20Fred"
  def escapeURIComponent(string)
    buffer = ::String.new(string)
    encoding = buffer.encoding
    buffer.force_encoding(::Encoding::BINARY)
    buffer.gsub!(/[^a-zA-Z0-9_.\-~]/n, ESCAPE_URI_TABLE)
    buffer.force_encoding(encoding)
  end
  alias escape_uri_component escapeURIComponent

  # URL-decode a string following RFC 3986 with encoding(optional).
  #   string = CGI.unescapeURIComponent("%27Stop%21%27+said%20Fred")
  #      # => "'Stop!'+said Fred"
  def unescapeURIComponent(string, encoding = @@accept_charset)
    str = ::String.new(string)
    orig_encoding = str.encoding
    str.force_encoding(encoding)
    target_encoding = str.encoding
    str.force_encoding(::Encoding::BINARY)
    str.gsub!(/%[0-9a-fA-F]{2}/n, UNESCAPE_URI_TABLE) if str.include?("%".b)
    str.force_encoding(target_encoding)
    str.force_encoding(orig_encoding) if target_encoding != orig_encoding && !str.valid_encoding?
    str
  end
  alias unescape_uri_component unescapeURIComponent

  # \Escape special characters in HTML, namely <tt>'&\"<></tt>
  #   CGI.escapeHTML('Usage: foo "bar" <baz>')
  #      # => "Usage: foo &quot;bar&quot; &lt;baz&gt;"
  def escapeHTML(string)
    string = ::String.new(string)
    enc = string.encoding
    string.force_encoding(::Encoding::BINARY)
    string.gsub!(/['&"<>]/n, ESCAPE_HTML_TABLE)
    string.force_encoding(enc)
  end
  alias escape_html escapeHTML
  alias h escapeHTML

  # Unescape a string that has been HTML-escaped
  #   CGI.unescapeHTML("Usage: foo &quot;bar&quot; &lt;baz&gt;")
  #      # => "Usage: foo \"bar\" <baz>"
  def unescapeHTML(string)
    string = ::String.new(string)
    enc = string.encoding
    string.force_encoding(::Encoding::BINARY)
    return string.force_encoding(enc) unless string.include?("&".b)

    charlimit = enc == ::Encoding::UTF_8 ? 0x10ffff : 128
    string.gsub!(/&(apos|amp|quot|gt|lt|\#[0-9]+|\#[xX][0-9A-Fa-f]+);/n) do
      match = $1
      if (named = UNESCAPE_HTML_TABLE[match])
        named
      else
        n = match.start_with?("#x".b, "#X".b) ? match[2..].hex : match[1..].to_i
        if n >= charlimit
          "&".b + match + ";".b
        elsif n < 128
          n.chr(::Encoding::BINARY)
        else
          [n].pack("U").force_encoding(::Encoding::BINARY)
        end
      end
    end
    string.force_encoding(enc)
  end
  alias unescape_html unescapeHTML

  # \Escape only the tags of certain HTML elements in +string+.
  #
  # Takes an element or elements or array of elements.  Each element
  # is specified by the name of the element, without angle brackets.
  # This matches both the start and the end tag of that element.
  # The attribute list of the open tag will also be escaped (for
  # instance, the double-quotes surrounding attribute values).
  #
  #   print CGI.escapeElement('<BR><A HREF="url"></A>', "A", "IMG")
  #     # "<BR>&lt;A HREF=&quot;url&quot;&gt;&lt;/A&gt"
  #
  #   print CGI.escapeElement('<BR><A HREF="url"></A>', ["A", "IMG"])
  #     # "<BR>&lt;A HREF=&quot;url&quot;&gt;&lt;/A&gt"
  def escapeElement(string, *elements)
    elements = elements[0] if elements[0].kind_of?(::Array)
    return string if elements.empty?

    string.gsub(/<\/?(?:#{elements.join("|")})\b[^<>]*+>?/im) { ::CGI.escapeHTML($&) }
  end
  alias escape_element escapeElement

  # Undo escaping such as that done by CGI.escapeElement
  #
  #   print CGI.unescapeElement(
  #           CGI.escapeHTML('<BR><A HREF="url"></A>'), "A", "IMG")
  #     # "&lt;BR&gt;<A HREF="url"></A>"
  #
  #   print CGI.unescapeElement(
  #           CGI.escapeHTML('<BR><A HREF="url"></A>'), ["A", "IMG"])
  #     # "&lt;BR&gt;<A HREF="url"></A>"
  def unescapeElement(string, *elements)
    elements = elements[0] if elements[0].kind_of?(::Array)
    return string if elements.empty?

    string.gsub(/&lt;\/?(?:#{elements.join("|")})\b(?>[^&]+|&(?![gl]t;)\w+;)*(?:&gt;)?/im) { unescapeHTML($&) }
  end
  alias unescape_element unescapeElement
end
