require_relative "../../helper"

# A throw, or a break out of a block, passes through the ensure in Kernel#catch
# and those in builtin iterators. The exception raised after it still starts at
# the method that raised it (Action View finds a template's line this way, after
# I18n's catch and throw).
class TestBacktraceAfterThrow < ZRuby::TestCase
  def undefined_name = doesnt_exist
  def no_method = nil.foo

  def top_label
    yield
  rescue => e
    e.backtrace_locations.first.label
  end

  def test_after_a_throw
    catch(:done) { throw :done }
    assert_equal "TestBacktraceAfterThrow#undefined_name", top_label { undefined_name }
    catch(:done) { throw :done, 1 }
    assert_equal "TestBacktraceAfterThrow#no_method", top_label { no_method }
  end

  def test_after_a_break
    [1].each { break }
    assert_equal "TestBacktraceAfterThrow#undefined_name", top_label { undefined_name }
  end
end
