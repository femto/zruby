require_relative "../../helper"

class TestIncludedModules < ZRuby::TestCase
  module A; end
  module B; include A; end

  class WithModules
    include B
  end

  class Overriding < Module
    def ancestors = [:not, :these]
  end

  def test_included_modules
    assert_equal [B, A, Kernel], WithModules.included_modules
    assert_equal [A], B.included_modules
    assert_equal [], A.included_modules
  end

  # The real chain, not an `ancestors` the module overrides.
  def test_ignores_an_overridden_ancestors
    mod = Overriding.new
    mod.include(A)
    assert_equal [A], mod.included_modules
  end
end
