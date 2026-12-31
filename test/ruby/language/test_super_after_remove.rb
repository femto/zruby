require_relative "../helper"

# A method that removes itself and then calls super, as Active Model's lazily
# defined attribute methods do, still reaches the method above it.
class TestSuperAfterRemove < ZRuby::TestCase
  class Base
    def hi(x) = [:base, x]
  end

  module FromModule
    def hi(x)
      FromModule.send(:remove_method, :hi)
      [:module, *super(x)]
    end
  end

  module FromBlock
    define_method(:hi) do |x|
      FromBlock.send(:remove_method, :hi)
      [:block, *super(x)]
    end
  end

  class InModule < Base; include FromModule; end
  class InBlock < Base; include FromBlock; end

  class InClass < Base
    def hi(x)
      InClass.send(:remove_method, :hi)
      [:class, *super(x)]
    end
  end

  def test_from_a_module
    assert_equal [:module, :base, 1], InModule.new.hi(1)
  end

  def test_from_a_define_method_block
    assert_equal [:block, :base, 2], InBlock.new.hi(2)
  end

  def test_from_a_class
    assert_equal [:class, :base, 3], InClass.new.hi(3)
  end
end
