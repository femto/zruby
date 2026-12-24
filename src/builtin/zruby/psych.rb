# frozen_string_literal: true

# What psych's C extension defines, loaded when psych requires `psych.so`. The
# private methods of Parser and Emitter are in `src/psych.zig`.
module Psych
  # @rbs!
  #   def self.libyaml_version: () -> Array

  BACKEND = "libyaml"

  class Handler
  end

  class Emitter < Handler
    # @rbs!
    #   def _set_output: (untyped) -> nil
    #   def _start_stream: (Integer) -> untyped
    #   def _end_stream: () -> untyped
    #   def _start_document: (Array, Array, boolish) -> untyped
    #   def _end_document: (boolish) -> untyped
    #   def _scalar: (untyped, untyped, untyped, boolish, boolish, Integer) -> untyped
    #   def _start_sequence: (untyped, untyped, boolish, Integer) -> untyped
    #   def _end_sequence: () -> untyped
    #   def _start_mapping: (untyped, untyped, boolish, Integer) -> untyped
    #   def _end_mapping: () -> untyped
    #   def _alias: (untyped) -> untyped
    #   def _canonical: () -> bool
    #   def _set_canonical: (boolish) -> nil
    #   def _indentation: () -> Integer
    #   def _set_indentation: (Integer) -> nil
    #   def _line_width: () -> Integer
    #   def _set_line_width: (Integer) -> nil
  end

  # The numbers in `psych_parser.h`.
  class Parser
    # @rbs!
    #   def _set_string: (String, Integer) -> Integer
    #   def _set_io: (untyped, Integer) -> Integer
    #   def _next_event: () -> untyped
    #   def _scalar_value: () -> String
    #   def _start_line: () -> Integer
    #   def _start_column: () -> Integer
    #   def _end_line: () -> Integer
    #   def _end_column: () -> Integer
    #   def _mark_index: () -> Integer
    #   def _mark_line: () -> Integer
    #   def _mark_column: () -> Integer
    #   def _error_line: () -> Integer
    #   def _error_column: () -> Integer
    #   def _error_offset: () -> Integer
    #   def _document_tag_directive_count: () -> Integer
    #   def _stream_encoding: () -> Integer
    #   def _document_version_major: () -> Integer
    #   def _document_version_minor: () -> Integer
    #   def _scalar_style: () -> Integer
    #   def _sequence_style: () -> Integer
    #   def _mapping_style: () -> Integer
    #   def _document_has_version: () -> bool
    #   def _document_start_implicit: () -> bool
    #   def _document_end_implicit: () -> bool
    #   def _scalar_plain_implicit: () -> bool
    #   def _scalar_quoted_implicit: () -> bool
    #   def _sequence_implicit: () -> bool
    #   def _mapping_implicit: () -> bool
    #   def _error_problem: () -> String?
    #   def _error_context: () -> String?
    #   def _alias_anchor: () -> String?
    #   def _scalar_anchor: () -> String?
    #   def _scalar_tag: () -> String?
    #   def _sequence_anchor: () -> String?
    #   def _sequence_tag: () -> String?
    #   def _mapping_anchor: () -> String?
    #   def _mapping_tag: () -> String?
    #   def _document_tag_directive_handle: (Integer) -> String?
    #   def _document_tag_directive_prefix: (Integer) -> String?

    ANY = 0
    UTF8 = 1
    UTF16LE = 2
    UTF16BE = 3

    INPUT_UNSUPPORTED = 0
    INPUT_ACCEPTED = 1

    EVENT_SYNTAX_ERROR = -1
    EVENT_STREAM_START = 1
    EVENT_STREAM_END = 2
    EVENT_DOCUMENT_START = 3
    EVENT_DOCUMENT_END = 4
    EVENT_ALIAS = 5
    EVENT_SCALAR = 6
    EVENT_SEQUENCE_START = 7
    EVENT_SEQUENCE_END = 8
    EVENT_MAPPING_START = 9
    EVENT_MAPPING_END = 10
  end

  class ClassLoader
    private

    # Raises ArgumentError for a name that is not defined, as `rb_path_to_class`
    # does.
    #: (String) -> Module
    def path2class path
      mod = Object
      seen = 0
      path.split("::", -1).each do |name|
        seen += name.length
        seen += 2 if seen < path.length
        defined = begin
          mod.const_defined?(name, false)
        rescue NameError
          false
        end
        ::Kernel.raise ArgumentError, "undefined class/module #{path[0, seen]}" unless defined
        mod = mod.const_get(name, false)
        ::Kernel.raise TypeError, "#{path} does not refer to class/module" unless Module === mod
      end
      mod
    end
  end

  module Visitors
    class Visitor
    end

    class ToRuby < Visitor
      private

      # An exception of class `klass` carrying `message`, without running
      # `klass`'s own initialize.
      #: (Class, untyped) -> Exception
      def build_exception klass, message
        exception = klass.allocate
        Exception.instance_method(:initialize).bind_call(exception, message)
        exception
      end
    end

    class YAMLTree < Visitor
    end
  end

  Primitive.rb_psych_init(self, Parser, Emitter)
end
