# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

# The C API that the native extensions of date, erb, json and io-console lean on.
class TestCGemExtAPI < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_gem_ext_api
    res = run_with_extension("gemapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/encoding.h>
      #include <ruby/re.h>
      #include <ruby/util.h>
      static VALUE g_cmpint(VALUE self, VALUE a, VALUE b) { return INT2FIX(rb_cmpint(rb_funcall(a, rb_intern("<=>"), 1, b), a, b)); }
      static VALUE g_format(VALUE self, VALUE fmt, VALUE a, VALUE b) { VALUE args[2] = {a, b}; return rb_str_format(2, args, fmt); }
      static VALUE g_nth(VALUE self, VALUE m, VALUE n) { return rb_reg_nth_match(NUM2INT(n), m); }
      static VALUE g_icase(VALUE self) { return rb_reg_new("abc", 3, ONIG_OPTION_IGNORECASE); }
      static VALUE g_inum(VALUE self, VALUE s, VALUE base, VALUE bad) { return rb_str_to_inum(s, NUM2INT(base), RTEST(bad)); }
      static VALUE g_hash(VALUE self, VALUE o) { return rb_hash(o); }
      static VALUE g_marshal(VALUE self, VALUE o) { return rb_marshal_load(rb_marshal_dump(o, Qnil)); }
      static VALUE g_copy_ivars(VALUE self, VALUE to, VALUE from) { rb_copy_generic_ivar(to, from); return to; }
      static VALUE g_asciicompat(VALUE self, VALUE s) { return rb_enc_str_asciicompat_p(s) ? Qtrue : Qfalse; }
      static VALUE g_casecmp(VALUE self, VALUE a, VALUE b) { return INT2FIX(STRNCASECMP(RSTRING_PTR(a), RSTRING_PTR(b), RSTRING_LEN(a))); }
      static VALUE g_strlen(VALUE self, VALUE s) { return LONG2NUM(rb_enc_strlen(RSTRING_PTR(s), RSTRING_END(s), rb_enc_get(s))); }
      static VALUE g_dbl(VALUE self, VALUE s) { return DBL2NUM(rb_cstr_to_dbl(StringValueCStr(s), 0)); }
      static VALUE g_struct(VALUE self, VALUE st) { RSTRUCT_SET(st, 1, INT2FIX(9)); return RSTRUCT_GET(st, 0); }
      static VALUE g_proc(VALUE self, VALUE pr, VALUE blk) { VALUE a = INT2FIX(2); return rb_proc_call_with_block(pr, 1, &a, blk); }
      static VALUE g_replace(VALUE self, VALUE s, VALUE o) { return rb_str_replace(s, o); }
      static VALUE g_lit(VALUE self) { return LONG2NUM(rb_strlen_lit("four")); }
      void Init_gemapi(void) {
        VALUE m = rb_define_module("GemAPI");
        rb_define_module_function(m, "cmpint", g_cmpint, 2);
        rb_define_module_function(m, "format", g_format, 3);
        rb_define_module_function(m, "nth", g_nth, 2);
        rb_define_module_function(m, "icase", g_icase, 0);
        rb_define_module_function(m, "inum", g_inum, 3);
        rb_define_module_function(m, "hash", g_hash, 1);
        rb_define_module_function(m, "marshal", g_marshal, 1);
        rb_define_module_function(m, "copy_ivars", g_copy_ivars, 2);
        rb_define_module_function(m, "asciicompat", g_asciicompat, 1);
        rb_define_module_function(m, "casecmp", g_casecmp, 2);
        rb_define_module_function(m, "strlen", g_strlen, 1);
        rb_define_module_function(m, "dbl", g_dbl, 1);
        rb_define_module_function(m, "struct", g_struct, 1);
        rb_define_module_function(m, "proc", g_proc, 2);
        rb_define_module_function(m, "replace", g_replace, 2);
        rb_define_module_function(m, "lit", g_lit, 0);
      }
    C
      p [GemAPI.cmpint(1, 2), GemAPI.cmpint(2**70, 1), GemAPI.cmpint("a", "a")]
      p((GemAPI.cmpint(1, "a") rescue $!.class))
      p GemAPI.format("%02d-%s", 7, "x")
      m = /(a)(b)?/.match("ac")
      p [GemAPI.nth(m, 1), GemAPI.nth(m, 2), GemAPI.nth(nil, 1)]
      p GemAPI.icase.match?("ABC")
      p [GemAPI.inum("0x1f", 16, false), GemAPI.inum("12z", 10, false), (GemAPI.inum("12z", 10, true) rescue $!.class)]
      p GemAPI.hash("k") == "k".hash
      p GemAPI.marshal([1, "two", :three])
      from = Object.new
      from.instance_variable_set(:@a, 1)
      p GemAPI.copy_ivars(Object.new, from).instance_variable_get(:@a)
      p [GemAPI.asciicompat("x"), GemAPI.asciicompat("x".b)]
      p [GemAPI.casecmp("GMT", "gmt"), GemAPI.casecmp("abc", "abd")]
      p GemAPI.strlen("héllo")
      p [GemAPI.dbl("1.5e3"), GemAPI.dbl("junk")]
      st = Struct.new(:a, :b) { def [](i) = :overridden; def []=(i, v); :overridden; end }.new(1, 2)
      p [GemAPI.struct(st), st.b]
      p GemAPI.proc(proc { |x, &b| b.call(x) }, proc { |x| x * 10 })
      class Integer; def gem_api_twice = yield(self * 2); end
      p GemAPI.proc(:gem_api_twice.to_proc, proc { |x| x * 3 })
      p((GemAPI.proc(:gem_api_twice.to_proc, nil) rescue $!.class))
      s = +"old"
      GemAPI.replace(s, "new")
      p [s, GemAPI.lit]
    RUBY
    assert_equal <<~OUT, res
      [-1, 1, 0]
      ArgumentError
      "07-x"
      ["a", nil, nil]
      true
      [31, 12, ArgumentError]
      true
      [1, "two", :three]
      1
      [true, true]
      [0, -1]
      5
      [1500.0, 0.0]
      [1, 9]
      20
      12
      LocalJumpError
      ["new", 4]
    OUT
  end

  def test_io_ext_api
    res = run_with_extension("ioapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/io.h>
      #include <sys/time.h>
      static VALUE i_getbyte(VALUE self, VALUE io) { return rb_io_getbyte(io); }
      static VALUE i_gets(VALUE self, VALUE io) { return rb_io_gets(io); }
      static VALUE i_closed(VALUE self, VALUE io) { return rb_io_closed_p(io); }
      static VALUE i_close(VALUE self, VALUE io) { return rb_io_close(io); }
      static VALUE i_ready(VALUE self, VALUE io) {
        struct timeval tv = {0, 0};
        return INT2FIX(rb_wait_for_single_fd(rb_io_descriptor(io), RB_WAITFD_IN, &tv));
      }
      static VALUE i_reopen(VALUE self, VALUE io) {
        int fd = rb_cloexec_open("/dev/null", O_RDWR, 0);
        return rb_io_open_descriptor(rb_cFile, fd, FMODE_READWRITE | FMODE_SYNC, Qnil, Qnil, NULL);
      }
      static VALUE i_check_id(VALUE self, VALUE name) { ID id = rb_check_id(&name); return id ? ID2SYM(id) : Qnil; }
      static VALUE i_append(VALUE self, VALUE path) {
        int fd = rb_cloexec_open(StringValueCStr(path), O_WRONLY | O_APPEND, 0);
        return rb_io_open_descriptor(rb_cFile, fd, FMODE_WRITABLE | FMODE_APPEND, Qnil, Qnil, NULL);
      }
      static VALUE i_resize(VALUE self, VALUE ary, VALUE len) { return rb_ary_resize(ary, NUM2LONG(len)); }
      static VALUE i_remove(VALUE self, VALUE mod, VALUE name) { return rb_const_remove(mod, rb_intern_str(name)); }
      static VALUE i_interned(VALUE self, VALUE s) { return rb_str_to_interned_str(s); }
      static VALUE i_std(VALUE self) { return rb_ary_new_from_args(3, rb_stdin, rb_stdout, rb_stderr); }
      void Init_ioapi(void) {
        VALUE m = rb_define_module("IOAPI");
        rb_define_module_function(m, "getbyte", i_getbyte, 1);
        rb_define_module_function(m, "gets", i_gets, 1);
        rb_define_module_function(m, "closed", i_closed, 1);
        rb_define_module_function(m, "close", i_close, 1);
        rb_define_module_function(m, "ready", i_ready, 1);
        rb_define_module_function(m, "reopen", i_reopen, 1);
        rb_define_module_function(m, "check_id", i_check_id, 1);
        rb_define_module_function(m, "append", i_append, 1);
        rb_define_module_function(m, "resize", i_resize, 2);
        rb_define_module_function(m, "remove", i_remove, 2);
        rb_define_module_function(m, "interned", i_interned, 1);
        rb_define_module_function(m, "std", i_std, 0);
      }
    C
      r, w = IO.pipe
      p IOAPI.ready(r)
      w.write("ab\ncd\n")
      p [IOAPI.ready(r), IOAPI.getbyte(r), IOAPI.gets(r)]
      p [IOAPI.closed(r), IOAPI.close(r), IOAPI.closed(r)]
      io = IOAPI.reopen(nil)
      p [io.class, io.sync, io.closed?]
      p [IOAPI.check_id("name"), IOAPI.check_id(:sym), IOAPI.check_id("never_interned_#{rand(1 << 30)}")]
      to_str = Object.new.tap { def _1.to_str = "to_str" }
      to_s = Object.new.tap { def _1.to_s = "to_s" }
      p [IOAPI.check_id(to_str), (IOAPI.check_id(to_s) rescue $!.class)]
      p [IOAPI.resize([1, 2, 3], 1), IOAPI.resize([1], 3), (IOAPI.resize([1], -1) rescue $!.class)]
      require "tmpdir"
      Dir.mktmpdir do |dir|
        path = File.join(dir, "log")
        File.write(path, "one\n")
        a = IOAPI.append(path)
        a.write("two\n")
        a.close
        p File.read(path)
      end
      module Holder; X = 1; end
      p [IOAPI.remove(Holder, "X"), Holder.const_defined?(:X)]
      s = IOAPI.interned(+"abc")
      p [s, s.frozen?]
      p IOAPI.std == [STDIN, STDOUT, STDERR]
    RUBY
    assert_equal <<~OUT, res
      0
      [1, 97, "b\\n"]
      [false, nil, true]
      [File, true, false]
      [:name, :sym, nil]
      [:to_str, TypeError]
      [[1], [1, nil, nil], ArgumentError]
      "one\\ntwo\\n"
      [1, false]
      ["abc", true]
      true
    OUT
  end
end
