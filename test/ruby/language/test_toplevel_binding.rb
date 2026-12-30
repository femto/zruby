# frozen_string_literal: true

require_relative "../helper"

class TestToplevelBinding < ZRuby::TestCase
  def run_main script
    out = IO.popen([RbConfig.ruby, "-e", script], &:read)
    assert $?.success?, "subprocess failed with status #{$?.exitstatus}: #{out.inspect}"
    out
  end

  def test_shares_locals_with_the_main_script_and_its_closures
    assert_equal "2\n10\n11\n12\n", run_main(<<~RUBY)
      a = 1
      add = -> { a += 1 }
      add.call
      p TOPLEVEL_BINDING.eval("a")
      TOPLEVEL_BINDING.local_variable_set :a, 10
      p a, add.call, TOPLEVEL_BINDING.eval("a + 1")
    RUBY
  end

  def test_locals_assigned_in_a_loop
    assert_equal "[1, 2]\n3\n[2, 4]\n5\n", run_main(<<~RUBY)
      i = 0
      while i < 2
        i += 1
        q = i * 2
        p TOPLEVEL_BINDING.eval("[i, q]")
        -> { q += 1 }.call
        p TOPLEVEL_BINDING.eval("q")
      end
    RUBY
  end
end
