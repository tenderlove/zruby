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
end
