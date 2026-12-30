require_relative "../../helper"

# `private` and `protected` with no arguments reach attr methods defined after them,
# as they do a `def`. Active Support's Object#with relies on the private ones
# refusing public_send.
class TestAttrVisibility < ZRuby::TestCase
  class Record
    attr_accessor :pub
    attr_reader :mixed

    protected

    attr_writer :prot

    private

    attr_accessor :priv
    attr_writer :mixed

    public

    attr_reader :again
  end

  class Opened
    private
  end

  def test_scope_visibility_applies
    assert_equal [:mixed=, :priv, :priv=], Record.private_instance_methods(false).sort
    assert_equal [:prot=], Record.protected_instance_methods(false)
    assert_equal [:again, :mixed, :pub, :pub=], Record.public_instance_methods(false).sort
    assert_raise(NoMethodError) { Record.new.public_send(:priv) }
  end

  # Called from outside the class body, the class's own scope doesn't apply.
  def test_called_from_outside_is_public
    Opened.attr_reader :outside
    Opened.send(:attr_writer, :sent)
    assert_equal [:outside, :sent=], Opened.public_instance_methods(false).sort
  end

  class ThroughAttr
    private

    attr :hidden
    attr :hidden_rw, true
  end

  # `attr` is written in Ruby, so it passes its caller's scope along.
  def test_attr_takes_the_scope_visibility
    assert_equal [:hidden, :hidden_rw, :hidden_rw=], ThroughAttr.private_instance_methods(false).sort
  end
end
