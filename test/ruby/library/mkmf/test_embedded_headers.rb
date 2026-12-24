# frozen_string_literal: true

require_relative "../../helper"
require "tmpdir"
require "rbconfig"

class TestMkmfEmbeddedHeaders < ZRuby::TestCase
  def test_mkmf_extracts_headers_and_builds_c_extension
    Dir.mktmpdir("zruby-mkmf-headers") do |dir|
      cache = File.join(dir, "cache")
      ext_dir = File.join(dir, "ext")
      Dir.mkdir(ext_dir)

      File.write(File.join(ext_dir, "hello.c"), <<~C)
        #include <ruby.h>
        static VALUE hello_answer(VALUE self) {
          return INT2FIX(42);
        }
        void Init_hello(void) {
          VALUE mod = rb_define_module("EmbeddedHeaderHello");
          rb_define_singleton_method(mod, "answer", hello_answer, 0);
        }
      C

      File.write(File.join(ext_dir, "extconf.rb"), <<~RUBY)
        require "mkmf"
        create_makefile("hello")
      RUBY

      env = { "XDG_CACHE_HOME" => cache }
      out = IO.popen(env, [RbConfig.ruby, "run", "extconf.rb"], chdir: ext_dir, err: [:child, :out], &:read)
      assert $?.success?, "extconf.rb failed: #{out}"

      hdrdir = Dir.glob(File.join(cache, "zruby", "headers-#{RUBY_REVISION}-*")).first
      assert File.exist?(File.join(hdrdir, "ruby.h"))
      assert File.exist?(File.join(hdrdir, "ruby/ruby.h"))
      assert File.exist?(File.join(ext_dir, "Makefile"))

      make = RbConfig::CONFIG["MAKE"] || "make"
      make_out = IO.popen(env, [make], chdir: ext_dir, err: [:child, :out], &:read)
      assert $?.success?, "make failed: #{make_out}"

      res = IO.popen(
        env,
        [RbConfig.ruby, "run", "-I#{ext_dir}", "-rhello", "-e", "puts EmbeddedHeaderHello.answer"],
        err: [:child, :out],
        &:read
      )
      assert $?.success?, "loading C ext failed: #{res}"
      assert_equal "42\n", res
    end
  end
end
