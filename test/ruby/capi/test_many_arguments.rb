# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCManyArguments < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_calls_from_c_take_any_number_of_arguments
    res = run_with_extension("many", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/io.h>
      static VALUE many_yield(int argc, VALUE *argv, VALUE self) { return rb_yield_values2(argc, argv); }
      static VALUE many_super(int argc, VALUE *argv, VALUE self) { return rb_call_super(argc, argv); }
      static VALUE many_call(int argc, VALUE *argv, VALUE self) { return rb_funcallv(self, rb_intern("collect"), argc, argv); }
      static VALUE many_new(int argc, VALUE *argv, VALUE self) { return rb_class_new_instance(argc, argv, rb_path2class("Args")); }
      static VALUE many_enum(int argc, VALUE *argv, VALUE self) { return rb_enumeratorize_with_size(self, ID2SYM(rb_intern("collect")), argc, argv, 0); }
      static VALUE many_printf(int argc, VALUE *argv, VALUE self) { return rb_io_printf(argc - 1, argv + 1, argv[0]); }
      static VALUE collect(VALUE yielded, VALUE data, int argc, const VALUE *argv, VALUE blk) { return rb_ary_new_from_values(argc, argv); }
      static VALUE many_block(int argc, VALUE *argv, VALUE self) { return rb_block_call(self, rb_intern("yield_values"), argc, argv, collect, Qnil); }
      void Init_many(void) {
        VALUE klass = rb_define_class("Many", rb_define_class("Base", rb_cObject));
        rb_define_method(klass, "yield_values", many_yield, -1);
        rb_define_method(klass, "over", many_super, -1);
        rb_define_method(klass, "call", many_call, -1);
        rb_define_method(klass, "make", many_new, -1);
        rb_define_method(klass, "enum", many_enum, -1);
        rb_define_method(klass, "print_format", many_printf, -1);
        rb_define_method(klass, "block", many_block, -1);
      }
    C
      class Base
        def over(*args) = args
        def collect(*args) = args
      end

      class Args
        attr_reader :args

        def initialize *args
          @args = args
        end
      end

      many = Many.new
      [0, 1, 7, 8, 15, 16, 17, 40].each do |n|
        args = Array.new(n) { |i| "arg #{i}" }
        got = {
          yield: many.yield_values(*args) { |*rest| rest },
          super: many.over(*args),
          call: many.call(*args),
          new: many.make(*args).args,
          enum: many.enum(*args).each {},
          block: many.block(*args),
        }
        got.each { |name, res| puts "#{name} #{n}: #{res}" unless res == args }
        many.print_format($stdout, "%d" * n + "\n", *Array.new(n) { |i| i % 10 })
      end
      p many.yield_values(*1..20) { |a, b, c, d, e, f, g, h, i, j| [a, g, h, j] }
    RUBY
    digits = [0, 1, 7, 8, 15, 16, 17, 40].map { |n| Array.new(n) { |i| i % 10 }.join + "\n" }.join
    assert_equal digits + "[1, 7, 8, 10]\n", res
  end

  # Only C holds these arguments, and binding them allocates.
  def test_arguments_from_c_survive_a_collection
    res = run_with_extension("fresh", <<~C, <<~'RUBY')
      #include <ruby.h>
      static void fill(VALUE *args, int n) { for (int i = 0; i < n; i++) args[i] = rb_sprintf("arg %d", i); }
      static VALUE fresh_each(VALUE self, VALUE n) {
        VALUE args[40];
        fill(args, NUM2INT(n));
        return rb_yield_values2(NUM2INT(n), args);
      }
      static VALUE fresh_call(VALUE self, VALUE n) {
        VALUE args[40];
        fill(args, NUM2INT(n));
        return rb_funcallv(self, rb_intern("as_array"), NUM2INT(n), args);
      }
      static VALUE fresh_as_array(VALUE self, VALUE args) { return args; }
      void Init_fresh(void) {
        VALUE klass = rb_define_class("Fresh", rb_cObject);
        rb_include_module(klass, rb_mEnumerable);
        rb_define_method(klass, "each", fresh_each, 1);
        rb_define_method(klass, "call", fresh_call, 1);
        rb_define_method(klass, "as_array", fresh_as_array, -2);
      }
    C
      fresh = Fresh.new
      [5, 40].each do |n|
        args = Array.new(n) { |i| "arg #{i}" }
        p [fresh.to_a(n) == [args], fresh.call(n) == args]
      end
    RUBY
    assert_equal "[true, true]\n[true, true]\n", res
  end
end
