# frozen_string_literal: true

require_relative "../../helper"

class TestBasicObject < ZRuby::TestCase
  class BOSub < BasicObject
    def self.has_kernel? = defined?(Kernel)
    def self.get_kernel = Kernel
    def self.get_basic_object = BasicObject
  end

  module OuterWithConst
    OUTER_VAL = :from_outer

    class NestedBO < BasicObject
      def self.outer_val = OUTER_VAL
      def self.has_kernel? = defined?(Kernel)
    end
  end

  class RecvParent
    C = :recv_parent
    @@cv = :recv_parent_cv
  end

  class Recv < RecvParent
    C = :recv
    @@cv = :recv_cv
  end

  module CallerOuter
    C = :caller_outer

    class Caller
      C = :caller
      @@cv = :caller_cv

      def self.eval_str obj, code
        obj.instance_eval code
      end

      def self.cvar_val
        @@cv
      end
    end

    class CallerNoCVar
      def self.eval_str obj, code
        obj.instance_eval code
      end
    end
  end

  module CVarMod
    @@m_var = 1
  end

  class CVarBase
    include CVarMod

    @@b_var = 2
  end

  class CVarChild < CVarBase
    @@c_var = 3
  end

  def test_constants_isolation_and_self_reference
    assert_same BasicObject, BasicObject::BasicObject
    assert BasicObject.constants(false).include?(:BasicObject)
    assert_nil BOSub.has_kernel?
    assert_raise(NameError) { BOSub.get_kernel }
    assert_same BasicObject, BOSub.get_basic_object
    assert_equal :from_outer, OuterWithConst::NestedBO.outer_val
    assert_nil OuterWithConst::NestedBO.has_kernel?

    # Modules fall back to Object's ancestor chain (Kernel, BasicObject)
    mod_check = Module.new do
      def self.has_basic_object? = defined?(BasicObject)
      def self.has_kernel? = defined?(Kernel)
    end
    assert_equal "constant", mod_check.has_basic_object?
    assert_equal "constant", mod_check.has_kernel?
  end

  def test_not_and_equal_alias
    assert BasicObject.public_instance_methods(false).include?(:!)
    assert_equal false, BasicObject.new.!
    assert_equal true, nil.!
    assert_equal true, false.!
    assert_equal false, true.!
    assert_equal BasicObject.instance_method(:==), BasicObject.instance_method(:equal?)
  end

  def test_name_error_and_no_method_error_receiver
    bo = BasicObject.new
    err = assert_raise(NoMethodError) { bo.no_such_method_here }
    assert_same bo, err.receiver
    assert_equal :no_such_method_here, err.name
    assert_equal false, err.private_call?

    obj = Object.new
    def obj.secret = :shh
    obj.singleton_class.send :private, :secret
    err2 = assert_raise(NoMethodError) { obj.secret }
    assert_same obj, err2.receiver
    assert_equal :secret, err2.name
    assert_equal false, err2.private_call?
    assert err2.message.include?("#<Object:0x")

    ne = NameError.new("bad", :foo, receiver: obj)
    assert_equal :foo, ne.name
    assert_same obj, ne.receiver
    assert_raise(ArgumentError) { NameError.new("bad").receiver }

    nme = NoMethodError.new("bad", :bar, [1, 2], true, receiver: obj)
    assert_equal :bar, nme.name
    assert_equal [1, 2], nme.args
    assert_equal true, nme.private_call?
    assert_same obj, nme.receiver

    # super outside a method sets private_call? to false (never nil)
    err_super = assert_raise(NoMethodError) { eval "super()", TOPLEVEL_BINDING }
    assert_equal false, err_super.private_call?

    # Calling a private method on main/nil/true/false formats receiver properly
    main_obj = TOPLEVEL_BINDING.receiver
    err_main = assert_raise(NoMethodError) { main_obj.puts }
    assert_equal "private method 'puts' called for main", err_main.message
    err_nil = assert_raise(NoMethodError) { nil.public_send :puts }
    assert_equal "private method 'puts' called for nil", err_nil.message
    err_true = assert_raise(NoMethodError) { true.public_send :puts }
    assert_equal "private method 'puts' called for true", err_true.message
    err_false = assert_raise(NoMethodError) { false.public_send :puts }
    assert_equal "private method 'puts' called for false", err_false.message
  end

  def test_module_class_variables
    assert_equal [:@@c_var], CVarChild.class_variables(false)
    inherited = CVarChild.class_variables
    assert inherited.include?(:@@c_var)
    assert inherited.include?(:@@b_var)
    assert inherited.include?(:@@m_var)
    assert_raise(ArgumentError) { CVarChild.class_variables true, false }

    # Class singleton class walks through attached class and its ancestors
    sclass_cvars = CVarChild.singleton_class.class_variables
    assert sclass_cvars.include?(:@@c_var)
    assert sclass_cvars.include?(:@@b_var)
    assert sclass_cvars.include?(:@@m_var)
  end

  def test_singleton_method_hooks
    privs = BasicObject.private_instance_methods(false)
    assert privs.include?(:singleton_method_added)
    assert privs.include?(:singleton_method_removed)
    assert privs.include?(:singleton_method_undefined)

    events = []
    obj = Object.new
    obj.define_singleton_method(:singleton_method_added) { |name| events << [:added, name] }
    obj.define_singleton_method(:singleton_method_removed) { |name| events << [:removed, name] }
    obj.define_singleton_method(:singleton_method_undefined) { |name| events << [:undefined, name] }

    def obj.foo = 1
    obj.singleton_class.alias_method :bar, :foo
    obj.singleton_class.define_method(:baz) { 2 }
    obj.singleton_class.send :remove_method, :bar
    obj.singleton_class.undef_method :baz

    assert_equal [
      [:added, :singleton_method_added],
      [:added, :singleton_method_removed],
      [:added, :singleton_method_undefined],
      [:added, :foo],
      [:added, :bar],
      [:added, :baz],
      [:removed, :bar],
      [:undefined, :baz]
    ], events

    # Undefining singleton_method_added dispatches to method_missing or raises NoMethodError
    missing = []
    obj2 = Object.new
    class << obj2
      undef_method :singleton_method_added
    end
    err = assert_raise(NoMethodError) { obj2.define_singleton_method(:x) {} }
    assert err.message.include?("undefined method 'singleton_method_added' for #<Object:0x")

    obj3 = Object.new
    obj3.define_singleton_method(:method_missing) { |*args| missing << args }
    class << obj3
      undef_method :singleton_method_added
      def y = 1
    end
    assert_equal [[:singleton_method_added, :y]], missing

    # Hooks accept arbitrary objects (not restricted to Symbol in strict mode)
    plain = Object.new
    assert_nil plain.send(:singleton_method_added, "not_a_symbol")
    assert_nil plain.send(:singleton_method_removed, 123)
    assert_nil plain.send(:singleton_method_undefined, nil)
  end

  def test_instance_eval_coercions_and_negative_lineno
    code_obj = Object.new
    def code_obj.to_str = "40 + 2"
    file_obj = Object.new
    def file_obj.to_str = "custom.rb"
    line_obj = Object.new
    def line_obj.to_int = 15

    assert_equal 42, BasicObject.new.instance_eval(code_obj)

    err = assert_raise(RuntimeError) { Object.new.instance_eval "raise", file_obj, line_obj }
    assert_equal ["custom.rb", "15"], err.backtrace.first.split(":")[0..1]

    err_neg = assert_raise(RuntimeError) { Object.new.instance_eval "\n\nraise\n", "neg.rb", -100 }
    assert_equal ["neg.rb", "-98"], err_neg.backtrace.first.split(":")[0..1]

    bad_str = Object.new
    def bad_str.to_str = :nope
    bad_int = Object.new
    def bad_int.to_int = :nope

    assert_raise(TypeError) { Object.new.instance_eval bad_str }
    assert_raise(TypeError) { Object.new.instance_eval "1", bad_str }
    assert_raise(TypeError) { Object.new.instance_eval "1", "f", bad_int }
    assert_raise(TypeError) { Object.new.instance_eval "1", "f", nil }
    assert_raise(TypeError) { Object.new.instance_eval BasicObject.new }
    assert_raise(TypeError) { Object.new.instance_eval "1", BasicObject.new }
    assert_raise(TypeError) { Object.new.instance_eval "1", "f", BasicObject.new }
    assert_equal 1, Object.new.instance_eval("1", nil)
  end

  def test_instance_eval_constants_cvars_and_singleton_restrictions
    # Lazy singleton class: receiver class beats caller before singleton exists,
    # while materialized singleton class is searched before caller.
    r1 = Recv.new
    assert_equal :recv, CallerOuter::Caller.eval_str(r1, "C")

    r2 = Recv.new
    r2.singleton_class.const_set :C, :sclass
    assert_equal :sclass, CallerOuter::Caller.eval_str(r2, "C")

    # Class/constant definition under string instance_eval lands on receiver's singleton class
    o = Object.new
    o.instance_eval "X = 99; class Inner; end"
    assert o.singleton_class.const_defined?(:X, false)
    assert o.singleton_class.const_defined?(:Inner, false)
    refute Object.const_defined?(:X, false)

    # Module instance_eval keeps lazy singleton until definition
    m = Module.new
    assert_equal [Module, TestBasicObject], m.instance_eval("Module.nesting")
    m.instance_eval "M_CONST = 7"
    assert m.singleton_class.const_defined?(:M_CONST, false)
    refute m.const_defined?(:M_CONST, false)
    refute Module.const_defined?(:M_CONST, false)

    # Class variables in string instance_eval use caller scope, not receiver scope
    assert_equal :caller_cv, CallerOuter::Caller.eval_str(Recv.new, "@@cv")
    assert_raise(NameError) { CallerOuter::CallerNoCVar.eval_str Recv.new, "@@cv" }

    # Boxed numerics (bignum, float) and immediates raise TypeError on singleton definition
    assert_raise(TypeError) { (1 << 64).instance_eval { def foo = 1 } }
    assert_raise(TypeError) { (1 << 64).instance_exec { def foo = 1 } }
    assert_raise(TypeError) { 1.0.instance_eval { def foo = 1 } }
    assert_raise(TypeError) { 1.instance_eval "class Nope; end" }

    # FrozenError includes value for Integer and Symbol
    err_int = assert_raise(FrozenError) { 1.instance_eval { @a = 1 } }
    assert_equal "can't modify frozen Integer: 1", err_int.message
    err_sym = assert_raise(FrozenError) { :sym.instance_eval { @a = 1 } }
    assert_equal "can't modify frozen Symbol: :sym", err_sym.message
  end
end
