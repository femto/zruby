# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCapiFilePath < ZRuby::TestCase
  include ZRuby::ExtHelper

  SOURCE = <<~C
    #include "ruby.h"
    #include <errno.h>

    static VALUE get_path(VALUE self, VALUE obj) { return rb_get_path(obj); }

    static VALUE file_path_value(VALUE self, VALUE obj) {
        FilePathValue(obj);
        return obj;
    }

    static VALUE enoent(VALUE self, VALUE mesg) { return rb_syserr_new_str(ENOENT, mesg); }

    void Init_file_path(void) {
        VALUE mod = rb_define_module("FilePath");
        rb_define_singleton_method(mod, "get_path", get_path, 1);
        rb_define_singleton_method(mod, "file_path_value", file_path_value, 1);
        rb_define_singleton_method(mod, "enoent", enoent, 1);
    }
  C

  SCRIPT = <<~'RUBY'
    path = Object.new
    def path.to_path = "/from/to_path"
    string = +"/a/string"

    p FilePath.get_path(path), FilePath.file_path_value(path)
    p FilePath.get_path(string), FilePath.get_path(string).frozen?, string.frozen?
    [1, "a\0b"].each do |bad|
      FilePath.get_path(bad)
    rescue => e
      p e.class
    end

    p FilePath.enoent("/missing"), FilePath.enoent(nil)
  RUBY

  def test_paths_and_errno_exceptions
    assert_equal <<~OUT, run_with_extension("file_path", SOURCE, SCRIPT)
      "/from/to_path"
      "/from/to_path"
      "/a/string"
      true
      false
      TypeError
      ArgumentError
      #<Errno::ENOENT: No such file or directory - /missing>
      #<Errno::ENOENT: No such file or directory>
    OUT
  end
end
