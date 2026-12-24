# frozen_string_literal: true

require "tempfile"
require_relative "../../helper"

class TestConstSourceLocation < ZRuby::TestCase
  module Outer
    PLAIN = 1; PLAIN_LINE = __LINE__
    MULTI =
      [
        1
      ]
    MULTI_LINE = __LINE__ - 4
    class Inner; DEEP = 1; end
    INNER_LINE = __LINE__ - 1
  end
  class Sub < Outer::Inner; end

  def test_statements
    assert_equal [__FILE__, Outer::PLAIN_LINE], Outer.const_source_location(:PLAIN)
    assert_equal [__FILE__, Outer::MULTI_LINE], Outer.const_source_location(:MULTI)
    assert_equal [__FILE__, Outer::INNER_LINE], Outer.const_source_location(:Inner)
  end

  def test_only_the_first_name_of_a_path_is_looked_up_in_ancestors
    deep = [__FILE__, Outer::INNER_LINE]
    assert_equal deep, Outer.const_source_location("Inner::DEEP")
    assert_equal deep, Sub.const_source_location("DEEP")
    assert_nil Sub.const_source_location("DEEP", false)
    assert_nil TestConstSourceLocation.const_source_location("Sub::DEEP")
  end

  def test_paths_that_lead_nowhere
    assert_nil Outer.const_source_location("Inner::NOT_THERE_AT_ALL")
    e = assert_raise(TypeError) { Outer.const_source_location("PLAIN::Inner") }
    assert_equal "PLAIN::Inner does not refer to class/module", e.message
    ["", "::", "Inner::", "Inner:::DEEP", "Inner:DEEP", "inner"].each do |name|
      assert_raise(NameError) { Outer.const_source_location(name) }
    end
  end

  def test_builtin_constants_have_no_location
    assert_equal [], Object.const_source_location(:String)
    assert_equal [], Object.const_source_location("File::SEPARATOR")
  end

  def test_builtin_methods_report_their_caller
    m = Module.new
    m.const_set(:A, 1)
    assert_equal [__FILE__, __LINE__ - 1], m.const_source_location(:A)
    m.autoload(:B, "/not/there.rb")
    assert_equal [__FILE__, __LINE__ - 1], m.const_source_location(:B)
    Struct.new("ConstSourceLocation", :a)
    assert_equal [__FILE__, __LINE__ - 1], Struct.const_source_location(:ConstSourceLocation)
  ensure
    Struct.send(:remove_const, :ConstSourceLocation) if Struct.const_defined?(:ConstSourceLocation, false)
  end

  def test_removing_and_setting_again
    m = Module.new
    m.const_set(:A, 1)
    m.send(:remove_const, :A)
    assert_nil m.const_source_location(:A)
    m.const_set(:A, 1)
    assert_equal [__FILE__, __LINE__ - 1], m.const_source_location(:A)
  end

  def test_copies_keep_locations
    expected = [__FILE__, Outer::PLAIN_LINE]
    assert_equal expected, Outer.dup.const_source_location(:PLAIN)
    assert_equal expected, Outer.clone.const_source_location(:PLAIN)
  end

  def test_a_cloned_singleton_class_keeps_locations
    o = Object.new
    class << o; HERE = 1; end
    expected = [__FILE__, __LINE__ - 1]
    assert_equal expected, o.singleton_class.const_source_location(:HERE)
    assert_equal expected, o.clone.singleton_class.const_source_location(:HERE)
  end

  def test_many_constants
    m = Module.new
    m.module_eval((1..100).map { |i| "C#{i} = #{i}" }.join("\n"), "many.rb")
    GC.start
    (1..100).each { |i| assert_equal ["many.rb", i], m.const_source_location("C#{i}") }
  end

  def test_the_location_is_known_in_const_added
    m = Module.new do
      def self.seen = @seen ||= []
      def self.const_added(name) = seen << const_source_location(name)
    end
    m.module_eval("A = 1\nclass B; end\nmodule C; end", "hook.rb", 10)
    assert_equal [["hook.rb", 10], ["hook.rb", 11], ["hook.rb", 12]], m.seen
  end

  def test_a_class_defined_by_its_autoload
    m = Module.new
    file = Tempfile.create(["const_source_location", ".rb"])
    file.write("\n\nclass ($const_source_location_mod)::Auto\n  HERE = 1\nend\n")
    file.close
    path = File.realpath(file.path)
    $const_source_location_mod = m
    m.autoload(:Auto, path)
    assert_equal [__FILE__, __LINE__ - 1], m.const_source_location(:Auto)
    assert_equal [path, 4], m.const_source_location("Auto::HERE")
    assert_equal [path, 3], m.const_source_location(:Auto)
  ensure
    File.unlink(file.path) if file
  end
end
