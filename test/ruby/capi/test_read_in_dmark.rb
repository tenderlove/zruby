# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCReadInDmark < ZRuby::TestCase
  include ZRuby::ExtHelper

  # A collector can run a dmark on a thread that never ran Ruby.
  def test_a_dmark_can_read_objects
    res = run_with_extension("reader", <<~C, <<~RUBY)
      #include <ruby.h>
      struct reader { VALUE ary, str, hash, flo; long seen[8]; };
      static void reader_mark(void *p) {
        struct reader *r = p;
        if (!r->ary) return;
        r->seen[0] = TYPE(r->ary) == T_ARRAY;
        r->seen[1] = RARRAY_LEN(r->ary);
        r->seen[2] = RB_TYPE_P(r->str, T_STRING);
        r->seen[3] = RSTRING_LEN(r->str);
        r->seen[4] = !!OBJ_FROZEN(r->str);
        r->seen[5] = (long)RHASH_SIZE(r->hash);
        r->seen[6] = !!OBJ_FROZEN(r->hash);
        r->seen[7] = RFLOAT_VALUE(r->flo) == 1.5e300;
        rb_gc_mark(r->ary);
        rb_gc_mark(r->str);
        rb_gc_mark(r->hash);
        rb_gc_mark(r->flo);
      }
      static const rb_data_type_t type = { "reader", { reader_mark, RUBY_DEFAULT_FREE, 0 }, 0, 0, RUBY_TYPED_FREE_IMMEDIATELY };
      static VALUE reader_new(VALUE self, VALUE ary, VALUE str, VALUE hash, VALUE flo) {
        struct reader *r;
        VALUE obj = TypedData_Make_Struct(rb_cObject, struct reader, &type, r);
        r->ary = ary; r->str = str; r->hash = hash; r->flo = flo;
        return obj;
      }
      static VALUE reader_seen(VALUE self, VALUE obj) {
        struct reader *r;
        TypedData_Get_Struct(obj, struct reader, &type, r);
        VALUE seen = rb_ary_new();
        for (int i = 0; i < 8; i++) rb_ary_push(seen, LONG2NUM(r->seen[i]));
        return seen;
      }
      void Init_reader(void) {
        VALUE mod = rb_define_module("Reader");
        rb_define_singleton_method(mod, "make", reader_new, 4);
        rb_define_singleton_method(mod, "seen", reader_seen, 1);
      }
    C
      def make = Reader.make([1, 2, 3], "x".dup << "yz", { a: 1, b: 2 }.freeze, "1.5e300".to_f)
      readers = Array.new(20) { make }
      2.times { GC.start }
      print readers.map { |r| Reader.seen(r) }.uniq
    RUBY
    assert_equal "[[1, 3, 1, 3, 0, 2, 1, 1]]", res
  end
  # The arrays here are reached before the objects whose dmark reads them, and after.
  def test_a_dmark_can_read_objects_that_already_moved
    res = run_with_extension("walker", <<~C, <<~RUBY)
      #include <ruby.h>
      struct walker { VALUE ary, first; int types[4]; };
      static void walker_mark(void *p) {
        struct walker *w = p;
        w->types[0] = TYPE(w->ary);
        if (!RB_TYPE_P(w->ary, T_ARRAY)) return;
        rb_gc_mark(w->ary);
        for (long i = 0; i < RARRAY_LEN(w->ary); i++) {
          VALUE item = RARRAY_AREF(w->ary, i);
          if (i < 3) w->types[i + 1] = TYPE(item);
          rb_gc_mark(item);
        }
      }
      static const rb_data_type_t type = { "walker", { walker_mark, RUBY_DEFAULT_FREE, 0 }, 0, 0, RUBY_TYPED_FREE_IMMEDIATELY };
      static VALUE walker_new(VALUE self, VALUE ary) {
        struct walker *w;
        VALUE obj = TypedData_Make_Struct(rb_cObject, struct walker, &type, w);
        w->ary = ary;
        w->first = RARRAY_AREF(ary, 0);
        return obj;
      }
      static VALUE walker_types(VALUE self, VALUE obj) {
        struct walker *w;
        TypedData_Get_Struct(obj, struct walker, &type, w);
        VALUE res = rb_ary_new();
        rb_ary_push(res, w->types[0] == T_ARRAY ? Qtrue : Qfalse);
        rb_ary_push(res, w->types[1] == T_OBJECT ? Qtrue : Qfalse);
        rb_ary_push(res, w->types[2] == T_RATIONAL ? Qtrue : Qfalse);
        rb_ary_push(res, w->types[3] == T_COMPLEX ? Qtrue : Qfalse);
        rb_ary_push(res, RARRAY_AREF(w->ary, 0) == w->first ? Qtrue : Qfalse);
        return res;
      }
      static VALUE walker_first(VALUE self, VALUE obj) {
        struct walker *w;
        TypedData_Get_Struct(obj, struct walker, &type, w);
        return w->first;
      }
      void Init_walker(void) {
        VALUE mod = rb_define_module("Walker");
        rb_define_singleton_method(mod, "make", walker_new, 1);
        rb_define_singleton_method(mod, "types", walker_types, 1);
        rb_define_singleton_method(mod, "first", walker_first, 1);
      }
    C
      def items(i) = [Object.new, Rational(i, 7).tap(&:singleton_class), Complex(i, 1)]
      before = Array.new(20) { |i| ary = items(i); [ary, [[[Walker.make(ary)]]]] }
      after = Array.new(20) { |i| ary = items(i); [[[[ary]]], Walker.make(ary)] }
      2.times { GC.start }
      pairs = before.map { |ary, nested| [ary, nested.flatten[0]] } + after.map { |nested, w| [nested[0][0][0], w] }
      print pairs.map { |ary, w| Walker.types(w) << ary[0].equal?(Walker.first(w)) }.uniq
    RUBY
    assert_equal "[[true, true, true, true, true, true]]", res
  end
end
