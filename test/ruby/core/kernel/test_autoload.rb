# frozen_string_literal: true

require_relative "../../helper"
require "fileutils"
require "pathname"
require "stringio"
require "tmpdir"

# Loading files, by `autoload`, `require` and `load`. This passes on Ruby 4.1 too.
class TestAutoload < ZRuby::TestCase
  LOG = []

  def setup
    LOG.clear
    @features = $LOADED_FEATURES.dup
    @load_path = $LOAD_PATH.dup
    @dir = File.realpath(Dir.mktmpdir)
    @names = []
    $LOAD_PATH.unshift @dir
  end

  def teardown
    @names.each { |name| Object.send(:remove_const, name) if Object.const_defined?(name) }
    $LOADED_FEATURES.replace @features
    $LOAD_PATH.replace @load_path
    FileUtils.rm_rf @dir
  end

  def write(name, source)
    path = File.join(@dir, name)
    FileUtils.mkdir_p File.dirname(path)
    File.write path, source
    path
  end

  def autoload_top(feature, *names)
    @names.concat names
    names.each { |name| Object.autoload(name, feature) }
  end

  def test_a_constant_named_at_run_time
    name = ["Named", "At", "Run", "Time"].join.to_sym
    path = write("named_at_run_time.rb", "Object.const_set([\"Named\", \"At\", \"Run\", \"Time\"].join, 1)\n")
    autoload_top("named_at_run_time", name)
    assert_equal ["named_at_run_time", true], [Object.autoload?(name), Object.const_defined?(name)]
    assert_equal [1, path], [Object.const_get(name), Object.const_source_location(name)[0]]
    assert_nil Object.autoload?(name)
  end

  # Runs `source` as Ruby, stopping in the middle where it says `pause`.
  def start(feature, source, name)
    reached, go = Thread::Queue.new, Thread::Queue.new
    LOG.replace [reached, go]
    write "#{feature}.rb", source.gsub("pause", "TestAutoload::LOG[0] << 1; TestAutoload::LOG[1].pop")
    thread = Thread.new { Object.const_get(name) }
    reached.pop
    [thread, go]
  end

  def warnings
    verbose, $VERBOSE = $VERBOSE, true
    stderr, $stderr = $stderr, StringIO.new
    yield
    $stderr.string
  ensure
    $VERBOSE = verbose
    $stderr = stderr
  end

  def test_constants_are_seen_by_other_threads_when_the_file_is_done
    autoload_top "al_partial", :AlPartial, :AlLater
    thread, go = start("al_partial", "class AlPartial; end\npause\nclass AlPartial; def full = true; end\nAlLater = 2\n", :AlPartial)
    assert_equal "al_partial", Object.autoload?(:AlPartial)
    assert_equal "constant", defined?(AlPartial)
    assert Object.const_defined?(:AlLater)
    assert_equal [__FILE__, method(:autoload_top).source_location[1] + 2], Object.const_source_location(:AlPartial)
    waiting = Thread.new { [AlPartial.new.full, AlLater] }
    Thread.pass until waiting.stop?
    go << 1
    assert_equal [true, 2], waiting.value
    assert_equal AlPartial, thread.value
    assert_nil Object.autoload?(:AlPartial)
    assert_equal [File.join(@dir, "al_partial.rb"), 1], Object.const_source_location(:AlPartial)
  end

  def test_a_feature_relative_to_the_working_directory
    write "sub/empty.rb", ""
    Dir.chdir(@dir) do
      autoload_top "./sub/../al_relative", :AlRelative
      thread, go = start("al_relative", "module AlRelative; end\npause\nmodule AlRelative; FULL = 1; end\n", :AlRelative)
      waiting = Thread.new { AlRelative::FULL }
      Thread.pass until waiting.stop?
      go << 1
      assert_equal 1, waiting.value
      thread.join
    end
  end

  def test_a_load_path_entry_that_is_not_a_string
    $LOAD_PATH[0] = Pathname(@dir)
    autoload_top "al_pathname", :AlPathname
    thread, go = start("al_pathname", "module AlPathname; end\npause\nmodule AlPathname; FULL = 1; end\n", :AlPathname)
    waiting = Thread.new { AlPathname::FULL }
    Thread.pass until waiting.stop?
    go << 1
    assert_equal 1, waiting.value
    thread.join
  end

  # The thread that waited for the first load does the second one.
  def test_a_second_attempt_that_raises_leaves_nothing_either
    autoload_top "al_retry", :AlRetry
    first, go = start("al_retry", "AlRetry = 1\npause\nraise 'again'\n", :AlRetry)
    second = Thread.new { AlRetry }
    [first, second].each { |thread| thread.report_on_exception = false }
    Thread.pass until second.stop?
    go << 1
    LOG[0].pop
    assert_equal "al_retry", Object.autoload?(:AlRetry)
    go << 1
    [first, second].each { |thread| assert_equal "again", assert_raise(RuntimeError) { thread.value }.message }
    assert_equal "al_retry", Object.autoload?(:AlRetry)
  end

  def test_the_loading_thread_sees_what_it_has_assigned
    write "al_own.rb", <<~RUBY
      log = TestAutoload::LOG
      log << defined?(AlOwn) << Object.const_defined?(:AlOwn) << Object.autoload?(:AlOwn)
      AlOwn = 1
      log << defined?(AlOwn) << AlOwn << Object.const_get(:AlOwn) << Object.autoload?(:AlOwn)
      log << Object.const_source_location(:AlOwn)
    RUBY
    autoload_top "al_own", :AlOwn
    assert_equal 1, AlOwn
    assert_equal [nil, false, nil, "constant", 1, 1, nil, [File.join(@dir, "al_own.rb"), 3]], LOG
  end

  def test_a_file_that_raises_leaves_nothing_and_can_be_loaded_again
    write "al_raise.rb", "AlRaise = TestAutoload::LOG.size\nTestAutoload::LOG << 1\nraise 'once' if TestAutoload::LOG.size == 1\n"
    autoload_top "al_raise", :AlRaise
    assert_equal "once", assert_raise(RuntimeError) { AlRaise }.message
    assert_equal "al_raise", Object.autoload?(:AlRaise)
    assert_equal 1, AlRaise
  end

  def test_constants_removed_and_assigned_again_during_the_load
    write "al_again.rb", "AlAgain = 1\nObject.send(:remove_const, :AlAgain)\nAlAgain = 2\nAlAgain2 ||= AlAgain + 1\n"
    autoload_top "al_again", :AlAgain, :AlAgain2
    assert_equal 2, AlAgain
    assert_equal 3, AlAgain2
  end

  def test_a_waiting_thread_that_is_killed_loses_nothing
    autoload_top "al_killed", :AlKilled, :AlKilled2
    loading, go = start("al_killed", "AlKilled = 1\npause\nAlKilled2 = 2\n", :AlKilled)
    waiting = Array.new(2) { Thread.new { AlKilled2 } }
    waiting.each { |thread| Thread.pass until thread.stop? }
    waiting[0].kill.join
    go << 1
    assert_equal [1, 2], [loading.value, waiting[1].value]
    assert_equal 1, AlKilled
  end

  def test_nested_autoloads
    write "al_outer.rb", "module AlOuter\n  autoload :Inner, 'al_inner'\n  VALUE = Inner::VALUE\nend\n"
    write "al_inner.rb", "module AlOuter\n  class Inner\n    VALUE = 7\n  end\nend\n"
    autoload_top "al_outer", :AlOuter
    assert_equal 7, AlOuter::VALUE
    assert_equal "AlOuter::Inner", AlOuter::Inner.name
  end

  def test_a_file_that_removes_itself_from_the_load_path
    write "al_path.rb", "module AlPath; end\n$LOAD_PATH.delete #{@dir.dump}\nAlPath::FULL = AlPath.name\n"
    autoload_top "al_path", :AlPath
    assert_equal "AlPath", AlPath::FULL
  end

  def test_a_relative_load_path_entry_and_a_file_that_changes_directory
    write "rel/al_chdir.rb", "module AlChdir; end\nDir.chdir '/'\nAlChdir::FULL = AlChdir.name\n"
    Dir.chdir(@dir) do
      $LOAD_PATH[0] = "rel"
      autoload_top "al_chdir", :AlChdir
      assert_equal "AlChdir", AlChdir::FULL
    end
  end

  def test_a_file_that_does_not_define_the_constant
    write "al_none.rb", "nil\n"
    autoload_top "al_none", :AlNone
    line = __LINE__ + 1
    err = warnings { assert_raise(NameError) { AlNone } }
    assert err.include?("#{__FILE__}:#{line}: warning: Expected al_none to define AlNone but it didn't"), err
    refute Object.const_defined?(:AlNone)
  end

  def test_defined_is_nil_when_loading_the_parent_raises
    write "al_parent.rb", "raise 'no'\n"
    autoload_top "al_parent", :AlParent
    assert_nil defined?(AlParent::Child)
  end

  def test_threads_sleep_until_another_thread_has_loaded_the_file
    write "rq_shared.rb", "TestAutoload::LOG[0] << 1\nTestAutoload::LOG[1].pop\n"
    LOG.replace [Thread::Queue.new, Thread::Queue.new]
    first = Thread.new { require "rq_shared" }
    LOG[0].pop
    others = Array.new(3) { Thread.new { require "rq_shared" } }
    others.each { |thread| Thread.pass until thread.stop? }
    LOG[1] << 1
    assert_equal [true, false, false, false], [first, *others].map(&:value)
  end

  def test_a_waiting_thread_loads_the_file_when_the_first_one_raises
    write "rq_retry.rb", "log = TestAutoload::LOG\nlog[2] << 1\nif log[2].size == 1\n  log[0] << 1\n  log[1].pop\n  raise 'first'\nend\n"
    LOG.replace [Thread::Queue.new, Thread::Queue.new, Thread::Queue.new]
    first = Thread.new { require "rq_retry" rescue $!.message }
    LOG[0].pop
    second = Thread.new { require "rq_retry" }
    Thread.pass until second.stop?
    LOG[1] << 1
    assert_equal ["first", true], [first.value, second.value]
  end

  def test_a_circular_require_warns
    path = write("rq_circular.rb", "require 'rq_circular'\n")
    err = warnings { assert require("rq_circular") }
    assert err.include?("loading in progress, circular require considered harmful - #{path}"), err
  end

  def test_load_path_entries_and_features_that_are_paths
    write "sub/rq_path.rb", "TestAutoload::LOG << :loaded\n"
    $LOAD_PATH.unshift Pathname(@dir).join("sub")
    assert require("rq_path")
    refute require("rq_path")
    refute require(Pathname(@dir).join("sub/rq_path.rb"))
    assert_equal [:loaded], LOG
  end

  def test_a_loaded_feature_stays_loaded_when_the_load_path_changes
    write "one/rq_twice.rb", ""
    write "two/rq_twice.rb", ""
    $LOAD_PATH.unshift "#{@dir}/one"
    assert require("rq_twice")
    $LOAD_PATH.unshift "#{@dir}/two"
    refute require("rq_twice")
    refute require("rq_twice.rb")
    assert require("#{@dir}/two/rq_twice")
  end

  def test_a_symlinked_file_keeps_its_name_and_loads_once
    real = write("rq_real.rb", "TestAutoload::LOG << __FILE__\n")
    link = File.join(@dir, "rq_link.rb")
    File.symlink real, link
    assert require("rq_link")
    assert_equal [link], LOG
    assert $LOADED_FEATURES.include?(link)
    refute require("rq_real")
  end

  def test_dot_dot_after_a_symlink_is_removed_by_name
    write "releases/3/empty.rb", ""
    write "releases/rq_physical.rb", ""
    path = write("rq_lexical.rb", "TestAutoload::LOG << __FILE__\n")
    File.symlink "releases/3", "#{@dir}/current"
    assert require("#{@dir}/current/../rq_lexical")
    assert_equal [path], LOG
    assert_raise(LoadError) { require "#{@dir}/current/../rq_physical" }
  end

  def test_home_is_expanded
    path = write("rq_home.rb", "TestAutoload::LOG << __FILE__\n")
    home, ENV["HOME"] = ENV["HOME"], @dir
    assert load("~/rq_home.rb")
    assert require("~/rq_home")
    assert_equal [path, path], LOG
  ensure
    ENV["HOME"] = home
  end

  def test_require_relative_names_the_normalized_path
    main = write("a/b/main.rb", "require_relative '../../nowhere/../missing'\n")
    error = assert_raise(LoadError) { load main }
    assert_equal "#{@dir}/missing", error.path
  end

  def test_require_relative_in_an_eval
    write "ev/rq_eval.rb", ""
    Dir.chdir(@dir) do
      assert eval("require_relative 'rq_eval'", nil, "ev/made_up.rb")
      assert_equal "cannot infer basepath", assert_raise(LoadError) { eval("require_relative 'rq_eval'") }.message
    end
  end
end
