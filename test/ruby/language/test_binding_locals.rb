require_relative "../helper"

class TestBindingLocals < ZRuby::TestCase
  def test_lambda_write_survives_a_block_call
    x = 1
    b = binding
    set = -> { x = 2 }
    set.call
    [1].each { }
    assert_equal 2, x
    assert_equal 2, b.local_variable_get(:x)
  end

  def test_binding_write_survives_begin
    x = 1
    b = binding
    b.local_variable_set(:x, 2)
    begin
    ensure
    end
    assert_equal 2, x
  end

  def test_binding_write_survives_another_binding
    x = 1
    binding.local_variable_set(:x, 2)
    assert_equal 2, binding.local_variable_get(:x)
  end

  def test_eval_sees_a_lambda_write
    a = 1
    b = binding
    set = -> { a = 21 }
    set.call
    assert_equal 22, b.eval("a + 1")
  end

  def on_one_branch flag
    x = 1
    if flag
      b = binding
      b.local_variable_set(:x, 2)
    end
    [1].each { }
    x
  end

  def test_binding_on_one_branch
    assert_equal 2, on_one_branch(true)
    assert_equal 1, on_one_branch(false)
  end

  def captured_on_one_branch flag
    x = 1
    y = 2
    set = -> { x = 3 } if flag
    set&.call
    b = binding
    [b.local_variable_get(:x), b.local_variable_get(:y)]
  end

  def test_binding_sees_locals_captured_on_one_branch
    assert_equal [3, 2], captured_on_one_branch(true)
    assert_equal [1, 2], captured_on_one_branch(false)
  end

  def nested_after_branch flag
    x = 1
    y = 2
    [1].each { x } if flag
    b = -> { -> { binding } }.call.call
    x += 5
    [b.local_variable_get(:x), b.local_variable_get(:y)]
  end

  def test_binding_in_nested_blocks_sees_outer_locals
    assert_equal [6, 2], nested_after_branch(true)
    assert_equal [6, 2], nested_after_branch(false)
  end

  def test_loop_condition_sees_binding_writes
    i = 0
    n = 0
    while i < 5 && n < 5
      binding.local_variable_set(:i, i + 2)
      n += 1
    end
    assert_equal [6, 3], [i, n]
  end

  def raise_around_binding early
    x = 1
    begin
      x = 2
      raise "early" if early
      binding.local_variable_set(:x, 10)
      raise "late"
    rescue
      [x, binding.local_variable_get(:x)]
    end
  end

  def test_rescue_sees_binding_writes
    assert_equal [2, 2], raise_around_binding(true)
    assert_equal [10, 10], raise_around_binding(false)
  end
end
