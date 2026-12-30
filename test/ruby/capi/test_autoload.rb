# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCAPIAutoload < ZRuby::TestCase
  include ZRuby::ExtHelper

  # An extension that a file being autoloaded requires sees what the file has defined.
  def test_reopening_and_finding_what_an_autoloaded_file_defined
    res = run_with_extension("reopens", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE reopens_call(VALUE self) {
        VALUE mod = rb_define_module("CAuto");
        rb_define_const(rb_define_class_under(mod, "Klass", rb_cObject), "FROM_C", INT2FIX(2));
        rb_define_const(mod, "FOUND", rb_path2class("CAuto::Error"));
        return Qnil;
      }
      void Init_reopens(void) {
        rb_define_singleton_method(rb_define_module("Reopens"), "call", reopens_call, 0);
      }
    C
      require "tmpdir"
      Dir.mktmpdir do |dir|
        File.write File.join(dir, "c_auto.rb"), <<~FILE
          module CAuto
            VERSION = 1
            class Error < StandardError; end
            class Klass; FROM_RUBY = 1; end
          end
          Reopens.call
        FILE
        autoload :CAuto, File.join(dir, "c_auto.rb")
        print [CAuto::VERSION, CAuto::Klass::FROM_RUBY, CAuto::Klass::FROM_C, CAuto::FOUND].inspect
      end
    RUBY
    assert_equal "[1, 1, 2, CAuto::Error]", res
  end

  def test_a_path_through_something_that_is_not_a_class
    res = run_with_extension("finds", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE finds_call(VALUE self, VALUE path) { return rb_path2class(StringValueCStr(path)); }
      void Init_finds(void) { rb_define_singleton_method(rb_define_module("Finds"), "call", finds_call, 1); }
    C
      NUMBER = 1
      %w[NUMBER NUMBER::Klass Process::Status].each do |path|
        puts Finds.call(path)
      rescue TypeError => e
        puts e.message
      end
    RUBY
    assert_equal "NUMBER does not refer to class/module\nNUMBER::Klass does not refer to class/module\nProcess::Status", res.chomp
  end
end
