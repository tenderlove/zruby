require_relative "../helper"

class TestSuperThroughAlias < ZRuby::TestCase
  module Base
    def esc(s) = "base(#{s})"
  end

  module Util
    include Base
    module_function :esc
  end

  # ActiveSupport's ERB::Util patch: alias a method that calls super, then redefine
  # the original name, in a module prepended to a singleton class.
  module Ext
    def esc(s) = "ext(" + super(s) + ")"
    alias_method :unwrapped_esc, :esc
    def esc(s) = "safe:" + unwrapped_esc(s)
  end
  Util.singleton_class.prepend(Ext)

  def test_super_from_an_alias_whose_original_was_redefined
    assert_equal "safe:ext(base(x))", Util.esc("x")
  end
end
