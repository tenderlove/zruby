# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCHashCombine < ZRuby::TestCase
  include ZRuby::ExtHelper

  # Extensions build #hash from their contents with rb_hash_start, rb_hash_uint and
  # rb_hash_end (roaring-ruby hashes a bitmap's class and then each member).
  def test_an_extension_can_hash_by_its_contents
    res = run_with_extension("pair", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE pair_hash(VALUE self) {
        st_index_t h = rb_hash_start(NUM2LONG(rb_iv_get(self, "@a")));
        h = rb_hash_uint(h, NUM2LONG(rb_iv_get(self, "@b")));
        h = rb_hash_uint32(h, (uint32_t)NUM2LONG(rb_iv_get(self, "@c")));
        return ST2FIX(rb_hash_end(h));
      }
      void Init_pair(void) { rb_define_method(rb_define_class("Pair", rb_cObject), "hash", pair_hash, 0); }
    C
      class Pair
        attr_reader :a, :b, :c
        def initialize(a, b, c) = (@a, @b, @c = a, b, c)
        def eql?(o) = [a, b, c] == [o.a, o.b, o.c]
      end
      h = { Pair.new(1, 2, 3) => :hit }
      before = Pair.new(1, 2, 3).hash
      GC.start
      print h[Pair.new(1, 2, 3)].inspect, " ", h[Pair.new(3, 2, 1)].inspect, " ", Pair.new(1, 2, 3).hash == before
    RUBY
    assert_equal ":hit nil true", res
  end
end
