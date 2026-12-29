# frozen_string_literal: true

require_relative "../../helper"

class TestFinalizer < ZRuby::TestCase
  # The finalizer proc is made before the object exists, so its captured
  # environment cannot keep the object alive.
  def test_gc_start_runs_finalizer_for_dead_object
    log = []
    fin = proc { |id| log << id }
    obj = Object.new
    id = obj.object_id
    ObjectSpace.define_finalizer(obj, fin)
    obj = nil
    GC.start
    assert_equal [id], log
  end

  # Regression: allocation-triggered collections cleared the weak slot but
  # nobody drained the proc until GC.start or shutdown, so resources held
  # by dead objects leaked for the life of the process.
  def test_allocation_pressure_runs_finalizer_without_gc_start
    log = []
    fin = proc { |id| log << id }
    obj = Object.new
    id = obj.object_id
    ObjectSpace.define_finalizer(obj, fin)
    obj = nil
    50_000.times do
      Array.new(256)
      break unless log.empty?
    end
    assert_equal [id], log
  end

  def test_undefine_finalizer
    log = []
    fin = proc { |id| log << id }
    obj = Object.new
    ObjectSpace.define_finalizer(obj, fin)
    ObjectSpace.undefine_finalizer(obj)
    obj = nil
    GC.start
    assert_equal [], log
  end

  def test_exception_in_finalizer_warns_and_drain_continues
    log = []
    bad = proc { |_id| raise "boom" }
    good = proc { |id| log << id }
    id_b = nil
    # Any allocation can collect, so the objects have to die inside the capture.
    assert_warning(/Exception in finalizer/) do
      a = Object.new
      ObjectSpace.define_finalizer(a, bad)
      b = Object.new
      id_b = b.object_id
      ObjectSpace.define_finalizer(b, good)
      a = nil
      b = nil
      GC.start
    end
    assert_equal [id_b], log
  end

  # A finalizer that registers another finalizer on a fresh object and drops
  # it: the new entry is drained by the same pass, not left for shutdown.
  def test_finalizer_defined_during_finalization
    log = []
    inner = proc { |id| log << [:inner, id] }
    outer = proc do |_id|
      log << [:outer]
      fresh = Object.new
      ObjectSpace.define_finalizer(fresh, inner)
      fresh = nil
      GC.start
    end
    obj = Object.new
    ObjectSpace.define_finalizer(obj, outer)
    obj = nil
    GC.start
    assert_equal :outer, log[0][0]
    assert_equal :inner, log[1][0]
    assert_equal 2, log.size
  end

  # Each Ractor drains its own table on its own main thread.
  def test_finalizer_in_non_main_ractor
    r = Ractor.new do
      log = []
      fin = proc { |i| log << i }
      obj = Object.new
      id = obj.object_id
      ObjectSpace.define_finalizer(obj, fin)
      obj = nil
      50_000.times do
        Array.new(256)
        break unless log.empty?
      end
      log.include?(id)
    end
    assert_equal true, r.value
  end

  # A finalizer that allocates enough to trigger collections of its own must
  # not recurse into the drain or lose the entries behind it.
  def test_allocating_finalizer
    log = []
    hungry = proc do |id|
      100.times { Array.new(65_536) }
      log << id
    end
    good = proc { |id| log << id }
    a = Object.new
    id_a = a.object_id
    ObjectSpace.define_finalizer(a, hungry)
    b = Object.new
    id_b = b.object_id
    ObjectSpace.define_finalizer(b, good)
    a = nil
    b = nil
    GC.start
    assert_equal [id_a, id_b].sort, log.sort
  end

  def test_blocking_in_finalizer_with_pending_dead_finalizer
    log = []
    inner = proc { |id| log << [:inner, id] }
    outer = proc do |_id|
      fresh = Object.new
      ObjectSpace.define_finalizer(fresh, inner)
      fresh = nil
      GC.start
      t = Thread.new do
        sleep 0.02
        :done
      end
      log << [:outer, t.value]
    end
    obj = Object.new
    ObjectSpace.define_finalizer(obj, outer)
    obj = nil
    GC.start
    assert_equal [:outer, :done], log[0]
    assert_equal :inner, log[1][0]
    assert_equal 2, log.size
  end
end
