require_relative "../../helper"
require "tmpdir"

class TestKernelRequire < ZRuby::TestCase
  LOADED = []

  def test_kernel_singleton_require_load_and_require_relative
    LOADED.clear
    Dir.mktmpdir do |dir|
      file = File.join(dir, "loaded.rb")
      File.write file, "TestKernelRequire::LOADED << :file\n"

      assert_equal true, Kernel.require(file)
      assert_equal false, Kernel.require(file)
      assert_equal [:file], LOADED

      assert_equal true, Kernel.load(file)
      assert_equal [:file, :file], LOADED

      sibling = File.join(dir, "sibling.rb")
      caller_file = File.join(dir, "caller.rb")
      File.write sibling, "TestKernelRequire::LOADED << :sibling\n"
      File.write caller_file, "TestKernelRequire::LOADED << Kernel.require_relative('sibling') << Kernel.require_relative('sibling')\n"

      assert_equal true, Kernel.load(caller_file)
      assert_equal [:file, :file, :sibling, true, false], LOADED
    end
  end

  def test_require_relative_ignores_a_require_defined_on_self
    Dir.mktmpdir do |dir|
      File.write File.join(dir, "own_sibling.rb"), "TestKernelRequire::LOADED << :own_sibling\n"
      caller_file = File.join(dir, "own_caller.rb")
      File.write caller_file, <<~RUBY
        mod = Module.new do
          def self.require(*) = raise("called")
          def self.go = require_relative("own_sibling")
        end
        TestKernelRequire::LOADED.replace [mod.go]
      RUBY

      LOADED.clear
      load caller_file
      assert_equal [true], LOADED
      assert $LOADED_FEATURES.any? { |f| f.end_with?("/own_sibling.rb") }
    end
  end

  def test_require_relative_ignores_a_patched_kernel_require
    Dir.mktmpdir do |dir|
      File.write File.join(dir, "sibling.rb"), "puts :sibling\n"
      main = File.join(dir, "main.rb")
      File.write main, <<~RUBY
        module Kernel
          def self.require(*) = puts("singleton")
          def require(*) = puts("instance")
        end
        p require_relative("sibling"), require_relative("sibling")
        p Ractor.new { require_relative("sibling") }.value
        begin
          require_relative "missing"
        rescue LoadError => e
          puts e.message == "cannot load such file -- \#{__dir__}/missing", e.path == "\#{__dir__}/missing"
        end
      RUBY

      out = IO.popen([RbConfig.ruby, "run", main], err: [:child, :out], &:read)
      assert_equal "sibling\ntrue\nfalse\nfalse\ntrue\ntrue\n", out
    end
  end

  def test_require_load_and_require_relative_are_module_functions
    assert_equal "constant", defined?(Gem)
    obj = Object.new

    [:require, :require_relative, :load].each do |name|
      assert Kernel.public_methods(false).include?(name), name.to_s
      assert Kernel.private_method_defined?(name, false), name.to_s
      assert Kernel.respond_to?(name), name.to_s
      assert_equal Kernel.singleton_class, Kernel.method(name).owner
      refute obj.respond_to?(name), name.to_s
      assert obj.respond_to?(name, true), name.to_s
    end

    assert_raise(NoMethodError) { obj.require "set" }
    assert_raise(NoMethodError) { obj.require_relative "helper" }
    assert_raise(NoMethodError) { obj.load __FILE__ }
  end

  def test_disable_gems_skips_rubygems_at_boot
    out = IO.popen([RbConfig.ruby, "run", "--disable-gems", "-e", "p [defined?(Gem), defined?(RbConfig), Kernel.private_method_defined?(:gem), Kernel.public_methods(false).include?(:require)]"], &:read)
    assert_equal "[nil, nil, false, true]\n", out
  end

  def test_lazy_rubygems_defers_loading_until_used
    out = IO.popen([RbConfig.ruby, "run", "-e", "p [defined?(Gem), defined?(RbConfig), Kernel.private_method_defined?(:gem), $LOADED_FEATURES.any? { |f| f.end_with?('/rubygems.rb') }]"], &:read)
    assert_equal "[\"constant\", \"constant\", true, false]\n", out

    via_gem = IO.popen([RbConfig.ruby, "run", "-e", "gem 'ostruct'; require 'ostruct'; p [OpenStruct.new(x: 7).x, $LOADED_FEATURES.any? { |f| f.end_with?('/rubygems.rb') }]"], &:read)
    assert_equal "[7, true]\n", via_gem

    via_const = IO.popen([RbConfig.ruby, "run", "-e", "p [Gem::VERSION.is_a?(String), $LOADED_FEATURES.any? { |f| f.end_with?('/rubygems.rb') }]"], &:read)
    assert_equal "[true, true]\n", via_const
  end

  def test_unicode_normalize_after_requiring_rubygems
    require "rubygems"
    refute defined?(::UnicodeNormalize::REGEXP_C)

    assert Kernel.public_methods(false).include?(:require)
    assert Kernel.respond_to?(:require)
    assert_equal "é", "e\u0301".unicode_normalize(:nfc)
    refute "e\u0301".unicode_normalized?(:nfc)
    assert "é".unicode_normalized?(:nfc)
  end

  # Keep in-process RubyGems loading isolated in subprocesses so tests that assume
  # pre-RubyGems boot state remain independent of alphabetical test order.
  def test_embedded_bundled_gems_specs_and_overrides
    in_proc = IO.popen(
      [RbConfig.ruby, "run", "-e", <<~RUBY],
        stub = Gem::Specification.stubs_for("ostruct").first
        spec = stub.spec
        raise "default" if spec.default_gem?
        raise "file" unless spec.contains_requirable_file?("ostruct")
        raise "exists" if File.exist?(spec.loaded_from)

        gem "ostruct", ">= 0.6"
        require "ostruct"
        raise "version" unless spec.version == Gem.loaded_specs["ostruct"].version
        raise "loaded_spec" unless stub.spec.equal?(Gem.loaded_specs["ostruct"])
        raise "val" unless OpenStruct.new(a: 1).a == 1

        require "tmpdir"
        Dir.mktmpdir do |dir|
          raise "isolated" unless Gem::SpecificationRecord.from_path(dir).stubs.reject(&:default_gem?).empty?
        end
        puts "ok"
      RUBY
      err: [:child, :out],
      &:read
    )
    assert $?.success?, "embedded bundled gems check failed: #{in_proc}"
    assert_equal "ok\n", in_proc

    Dir.mktmpdir do |dir|
      # A newer gem installed on disk overrides the embedded bundled gem.
      Dir.mkdir(File.join(dir, "specifications"))
      Dir.mkdir(File.join(dir, "gems"))
      Dir.mkdir(File.join(dir, "gems", "ostruct-9.9.9"))
      Dir.mkdir(File.join(dir, "gems", "ostruct-9.9.9", "lib"))
      File.write(File.join(dir, "gems", "ostruct-9.9.9", "lib", "ostruct.rb"), "OSTRUCT_OVERRIDE = :disk\n")
      File.write(File.join(dir, "specifications", "ostruct-9.9.9.gemspec"), <<~RUBY)
        # -*- encoding: utf-8 -*-
        # stub: ostruct 9.9.9 ruby lib
        Gem::Specification.new do |s|
          s.name = "ostruct"
          s.version = "9.9.9"
          s.summary = "override"
          s.require_paths = ["lib"]
        end
      RUBY

      default_dir = IO.popen([RbConfig.ruby, "run", "-e", "print Gem.default_dir"], &:read)
      out = IO.popen(
        { "GEM_HOME" => dir, "GEM_PATH" => "#{dir}:#{default_dir}" },
        [RbConfig.ruby, "run", "-e", 'require "ostruct"; p [Gem.loaded_specs["ostruct"].version.to_s, OSTRUCT_OVERRIDE]'],
        &:read
      )
      assert_equal "[\"9.9.9\", :disk]\n", out
    end

    disabled = IO.popen(
      [RbConfig.ruby, "run", "--disable-gems", "-e", 'begin; require "ostruct"; rescue LoadError => e; p e.path; end'],
      &:read
    )
    assert_equal "\"ostruct\"\n", disabled
  end

  def test_load_error_from_load_names_the_path
    err = assert_raise(LoadError) { load "no/such/file_for_load_path.rb" }
    assert_equal "no/such/file_for_load_path.rb", err.path
  end
end
