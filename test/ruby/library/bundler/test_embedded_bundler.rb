# frozen_string_literal: true

require_relative "../../helper"
require "fileutils"
require "rbconfig"
require "tmpdir"

class TestEmbeddedBundler < ZRuby::TestCase
  BUNDLE = 'load Gem.activate_bin_path("bundler", "bundle")'

  # Yields a directory and a lambda that runs `bundle` in it, away from the
  # user's own gems and configuration.
  def with_bundle
    Dir.mktmpdir "zruby-bundler" do |dir|
      dir = File.realpath(dir)
      env = {
        "HOME" => dir,
        "XDG_CACHE_HOME" => File.join(dir, "cache"),
        "GEM_HOME" => File.join(dir, "gems"),
        "BUNDLE_USER_HOME" => File.join(dir, "bundle"),
        "BUNDLE_APP_CONFIG" => File.join(dir, "app_config")
      }
      app = File.join(dir, "app")
      Dir.mkdir app
      yield app, ->(*args) {
        out = IO.popen(env, [RbConfig.ruby, "run", "-e", BUNDLE, "--", *args], chdir: app, err: [:child, :out], &:read)
        assert $?.success?, "bundle #{args.join(" ")} failed: #{out}"
        out
      }
    end
  end

  def write path, content
    FileUtils.mkdir_p File.dirname(path)
    File.write path, content
  end

  def test_spec_matches_the_embedded_library
    require "bundler"
    spec = Gem::Specification.find_by_name("bundler")
    assert_equal Bundler::VERSION, spec.version.to_s
    assert_equal %w[bundle bundler], spec.executables
  end

  def test_install_and_exec_with_a_path_gem
    with_bundle do |app, bundle|
      write File.join(app, "Gemfile"), "gem \"hello\", path: \"hello\"\n"
      write File.join(app, "hello/lib/hello.rb"), "puts \"hello from the bundle\"\n"
      write File.join(app, "hello/hello.gemspec"), <<~RUBY
        Gem::Specification.new do |s|
          s.name = "hello"
          s.version = "1.0"
          s.summary = "hello"
          s.authors = ["me"]
          s.files = ["lib/hello.rb"]
        end
      RUBY

      bundle.("install", "--local")
      assert File.read(File.join(app, "Gemfile.lock")).include?("hello (1.0)")
      assert_equal "hello from the bundle\n", bundle.("exec", RbConfig.ruby, "-e", "require 'hello'")
    end
  end

  def test_install_uses_embedded_gems
    with_bundle do |app, bundle|
      write File.join(app, "Gemfile"), "source \"https://rubygems.org\"\ngem \"csv\"\ngem \"prism\"\n"

      bundle.("install", "--local")
      assert_equal [], Dir.glob(File.join(File.dirname(app), "gems/gems/*"))
      assert_equal "1\n", bundle.("exec", RbConfig.ruby, "-e", "require 'csv'; require 'prism'; p Prism.parse_comments('a # b').size")
    end
  end

  def test_ripper_loads_without_prism_in_the_bundle
    with_bundle do |app, bundle|
      write File.join(app, "Gemfile"), "source \"https://rubygems.org\"\n"

      bundle.("install", "--local")
      code = "require 'ripper'; p Ripper.sexp('1'), Ripper::Lexer.new('a').tokenize"
      assert_equal "[:program, [[:@int, \"1\", [1, 0]]]]\n[\"a\"]\n", bundle.("exec", RbConfig.ruby, "-e", code)
    end
  end

  def test_templates
    with_bundle do |app, bundle|
      bundle.("init")
      assert File.read(File.join(app, "Gemfile")).include?("https://rubygems.org")

      bundle.("gem", "foo", "--no-git", "--no-ci", "--no-coc", "--no-mit", "--no-changelog", "--no-linter", "--test=minitest")
      assert File.read(File.join(app, "foo/lib/foo.rb")).include?("module Foo")
    end
  end
end
