#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef uintptr_t VALUE;
typedef uintptr_t ID;

#define ZRUBY_Qnil ((VALUE)0x24)

extern void zruby_set_exception(VALUE exc, const char *msg);
extern VALUE zruby_funcallv(VALUE recv, VALUE mid, int argc, const VALUE *argv);
extern VALUE zruby_funcallv_kw(VALUE recv, VALUE mid, int argc, const VALUE *argv, int kw_splat);
extern int zruby_scan_args(int kw_splat, int argc, const VALUE *argv, const char *fmt, VALUE **vars);
extern void zruby_warn_cstr(const char *msg);
extern VALUE rb_str_new_cstr(const char *ptr);
extern VALUE rb_obj_as_string(VALUE obj);
extern VALUE rb_inspect(VALUE obj);
extern char *rb_rstring_ptr(VALUE str);
extern long rb_rstring_len(VALUE str);
extern VALUE rb_ary_new_from_values(long n, const VALUE *elts);
extern VALUE rb_yield_values2(int n, const VALUE *argv);

static __thread jmp_buf *zruby_current_jmp = NULL;

__attribute__((noreturn)) void zruby_raise_jump(void) {
    if (zruby_current_jmp) {
        longjmp(*zruby_current_jmp, 1);
    }
    abort();
}

int zruby_call_c_func(void *func_ptr, int arity, int argc, VALUE recv, const VALUE *argv, VALUE *out_val) {
    jmp_buf jb;
    jmp_buf *prev = zruby_current_jmp;
    zruby_current_jmp = &jb;

    if (setjmp(jb) != 0) {
        zruby_current_jmp = prev;
        return 1;
    }

    VALUE res = 0;
    switch (arity) {
        case 0: {
            VALUE (*f)(VALUE) = (VALUE (*)(VALUE))func_ptr;
            res = f(recv);
            break;
        }
        case 1: {
            VALUE (*f)(VALUE, VALUE) = (VALUE (*)(VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil);
            break;
        }
        case 2: {
            VALUE (*f)(VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil, argc > 1 ? argv[1] : ZRUBY_Qnil);
            break;
        }
        case 3: {
            VALUE (*f)(VALUE, VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil, argc > 1 ? argv[1] : ZRUBY_Qnil, argc > 2 ? argv[2] : ZRUBY_Qnil);
            break;
        }
        case 4: {
            VALUE (*f)(VALUE, VALUE, VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil, argc > 1 ? argv[1] : ZRUBY_Qnil, argc > 2 ? argv[2] : ZRUBY_Qnil, argc > 3 ? argv[3] : ZRUBY_Qnil);
            break;
        }
        case 5: {
            VALUE (*f)(VALUE, VALUE, VALUE, VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE, VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil, argc > 1 ? argv[1] : ZRUBY_Qnil, argc > 2 ? argv[2] : ZRUBY_Qnil, argc > 3 ? argv[3] : ZRUBY_Qnil, argc > 4 ? argv[4] : ZRUBY_Qnil);
            break;
        }
        case -1: {
            VALUE (*f)(int, const VALUE *, VALUE) = (VALUE (*)(int, const VALUE *, VALUE))func_ptr;
            res = f(argc, argv, recv);
            break;
        }
        case -2: {
            VALUE (*f)(VALUE, VALUE) = (VALUE (*)(VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : ZRUBY_Qnil);
            break;
        }
        default: {
            VALUE (*f)(VALUE) = (VALUE (*)(VALUE))func_ptr;
            res = f(recv);
            break;
        }
    }

    zruby_current_jmp = prev;
    *out_val = res;
    return 0;
}

static void format_ruby_va(char *out, size_t out_size, const char *fmt, va_list ap) {
    if (!fmt) {
        if (out_size > 0) out[0] = '\0';
        return;
    }
    /* Fast path if no %li / %+li (PRIsVALUE) is present */
    if (!strstr(fmt, "li")) {
        vsnprintf(out, out_size, fmt, ap);
        return;
    }
    size_t pos = 0;
    const char *p = fmt;
    while (*p && pos + 1 < out_size) {
        if (*p != '%') {
            out[pos++] = *p++;
            continue;
        }
        if (p[1] == '%') {
            out[pos++] = '%';
            p += 2;
            continue;
        }
        const char *spec_start = p++;
        int plus_flag = 0;
        while (*p == '+' || *p == '-' || *p == ' ' || *p == '#' || *p == '0') {
            if (*p == '+') plus_flag = 1;
            p++;
        }
        while ((*p >= '0' && *p <= '9') || *p == '.') p++;
        if (p[0] == 'l' && p[1] == 'i') {
            p += 2;
            VALUE val = va_arg(ap, VALUE);
            VALUE str = plus_flag ? rb_inspect(val) : rb_obj_as_string(val);
            const char *sptr = rb_rstring_ptr(str);
            long slen = rb_rstring_len(str);
            if (sptr && slen > 0) {
                size_t copy_len = (size_t)slen;
                if (pos + copy_len >= out_size) copy_len = out_size - 1 - pos;
                memcpy(out + pos, sptr, copy_len);
                pos += copy_len;
            }
            continue;
        }
        while (*p && (*p == 'l' || *p == 'h' || *p == 'z' || *p == 'j' || *p == 't')) p++;
        if (*p) p++;
        char subfmt[32];
        size_t spec_len = (size_t)(p - spec_start);
        if (spec_len >= sizeof(subfmt)) spec_len = sizeof(subfmt) - 1;
        memcpy(subfmt, spec_start, spec_len);
        subfmt[spec_len] = '\0';
        int n = vsnprintf(out + pos, out_size - pos, subfmt, ap);
        /* Advance va_arg by consuming one pointer-sized/int/double arg via va_copy is non-portable on arm64 if we don't step ap, so step ap based on conversion char */
        char conv = p[-1];
        if (conv == 'f' || conv == 'g' || conv == 'e' || conv == 'F' || conv == 'G' || conv == 'E') {
            (void)va_arg(ap, double);
        } else {
            (void)va_arg(ap, uintptr_t);
        }
        if (n > 0) {
            if (pos + (size_t)n >= out_size) pos = out_size - 1;
            else pos += (size_t)n;
        }
    }
    out[pos] = '\0';
}

void rb_raise(VALUE exc, const char *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    zruby_set_exception(exc, buf);
    zruby_raise_jump();
}

void rb_exc_raise(VALUE exc) {
    zruby_set_exception(exc, NULL);
    zruby_raise_jump();
}

VALUE rb_vsprintf(const char *fmt, va_list ap) {
    char buf[4096];
    va_list copy;
    va_copy(copy, ap);
    format_ruby_va(buf, sizeof(buf), fmt, copy);
    va_end(copy);
    return rb_str_new_cstr(buf);
}

VALUE rb_sprintf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    VALUE res = rb_vsprintf(fmt, ap);
    va_end(ap);
    return res;
}

extern VALUE rb_str_cat_cstr(VALUE str, const char *ptr);
extern VALUE rb_enc_associate(VALUE obj, void *enc);

VALUE rb_str_catf(VALUE str, const char *fmt, ...) {
    char buf[4096];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    return rb_str_cat_cstr(str, buf);
}

VALUE rb_enc_sprintf(void *enc, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    VALUE res = rb_vsprintf(fmt, ap);
    va_end(ap);
    if (enc) rb_enc_associate(res, enc);
    return res;
}

VALUE rb_funcall(VALUE recv, VALUE mid, int argc, ...) {
    va_list ap;
    va_start(ap, argc);
    VALUE argv[16];
    for (int i = 0; i < argc && i < 16; i++) {
        argv[i] = va_arg(ap, VALUE);
    }
    va_end(ap);
    return zruby_funcallv(recv, mid, argc, argv);
}

VALUE rb_funcallv(VALUE recv, VALUE mid, int argc, const VALUE *argv) {
    return zruby_funcallv(recv, mid, argc, argv);
}

VALUE rb_funcallv_kw(VALUE recv, VALUE mid, int argc, const VALUE *argv, int kw_splat) {
    return zruby_funcallv_kw(recv, mid, argc, argv, kw_splat);
}

VALUE rb_funcallv_public(VALUE recv, VALUE mid, int argc, const VALUE *argv) {
    return zruby_funcallv(recv, mid, argc, argv);
}

int rb_scan_args(int argc, const VALUE *argv, const char *fmt, ...) {
    VALUE *vars[10] = {NULL};
    int n_vars = 0;
    for (const char *p = fmt; *p; p++) {
        if (*p >= '0' && *p <= '9') {
            int d = *p - '0';
            for (int i = 0; i < d && n_vars < 10; i++) n_vars++;
        } else if (*p == '*' || *p == ':' || *p == '&') {
            if (n_vars < 10) n_vars++;
        }
    }
    va_list ap;
    va_start(ap, fmt);
    for (int i = 0; i < n_vars; i++) {
        vars[i] = va_arg(ap, VALUE *);
    }
    va_end(ap);
    return zruby_scan_args(0, argc, argv, fmt, vars);
}

int rb_scan_args_kw(int kw_splat, int argc, const VALUE *argv, const char *fmt, ...) {
    VALUE *vars[10] = {NULL};
    int n_vars = 0;
    for (const char *p = fmt; *p; p++) {
        if (*p >= '0' && *p <= '9') {
            int d = *p - '0';
            for (int i = 0; i < d && n_vars < 10; i++) n_vars++;
        } else if (*p == '*' || *p == ':' || *p == '&') {
            if (n_vars < 10) n_vars++;
        }
    }
    va_list ap;
    va_start(ap, fmt);
    for (int i = 0; i < n_vars; i++) {
        vars[i] = va_arg(ap, VALUE *);
    }
    va_end(ap);
    return zruby_scan_args(kw_splat, argc, argv, fmt, vars);
}

VALUE rb_yield_values(int n, ...) {
    VALUE argv[16];
    va_list ap;
    va_start(ap, n);
    for (int i = 0; i < n && i < 16; i++) {
        argv[i] = va_arg(ap, VALUE);
    }
    va_end(ap);
    return rb_yield_values2(n, argv);
}

VALUE rb_ary_new_from_args(long n, ...) {
    VALUE argv[32];
    va_list ap;
    va_start(ap, n);
    for (long i = 0; i < n && i < 32; i++) {
        argv[i] = va_arg(ap, VALUE);
    }
    va_end(ap);
    return rb_ary_new_from_values(n, argv);
}

void rb_warn(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    zruby_warn_cstr(buf);
}

void rb_warning(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    zruby_warn_cstr(buf);
}

void rb_bug(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[BUG] %s\n", buf);
    abort();
}

void rb_fatal(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    format_ruby_va(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[FATAL] %s\n", buf);
    abort();
}

extern void ruby_abi_version(void);
extern void ruby_xmalloc(void);
extern void ruby_xmalloc2(void);
extern void ruby_xcalloc(void);
extern void ruby_xrealloc(void);
extern void ruby_xrealloc2(void);
extern void ruby_xfree(void);
extern void rb_define_alloc_func(void);
extern void rb_undef_alloc_func(void);
extern void rb_define_module(void);
extern void rb_define_module_under(void);
extern void rb_define_module_id_under(void);
extern void rb_define_class(void);
extern void rb_define_class_under(void);
extern void rb_define_class_id_under(void);
extern void rb_include_module(void);
extern void rb_prepend_module(void);
extern void rb_extend_object(void);
extern void rb_define_method(void);
extern void rb_define_method_id(void);
extern void rb_define_private_method(void);
extern void rb_define_protected_method(void);
extern void rb_define_singleton_method(void);
extern void rb_define_module_function(void);
extern void rb_define_global_function(void);
extern void rb_define_alias(void);
extern void rb_alias(void);
extern void rb_undef_method(void);
extern void rb_undef(void);
extern void rb_define_attr(void);
extern void rb_define_const(void);
extern void rb_define_global_const(void);
extern void rb_const_get(void);
extern void rb_const_get_at(void);
extern void rb_const_set(void);
extern void rb_const_defined(void);
extern void rb_const_defined_at(void);
extern void rb_data_typed_object_wrap(void);
extern void rb_data_typed_object_zalloc(void);
extern void rb_check_typeddata(void);
extern void rb_typeddata_is_kind_of(void);
extern void rb_typeddata_inherited_p(void);
extern void rb_data_object_ptr_ref(void);
extern void rb_fl_test_raw(void);
extern void rb_fl_set_raw(void);
extern void rb_fl_unset_raw(void);
extern void rb_obj_frozen_p(void);
extern void rb_obj_freeze(void);
extern void rb_check_frozen(void);
extern void rb_error_frozen_object(void);
extern void rb_error_frozen(void);
extern void rb_obj_write(void);
extern void rb_obj_written(void);
extern void rb_str_new(void);
extern void rb_str_new_static(void);
extern void rb_usascii_str_new(void);
extern void rb_usascii_str_new_cstr(void);
extern void rb_utf8_str_new(void);
extern void rb_utf8_str_new_cstr(void);
extern void rb_str_buf_new(void);
extern void rb_str_buf_new_cstr(void);
extern void rb_str_buf_cat(void);
extern void rb_str_buf_cat2(void);
extern void rb_str_buf_cat_ascii(void);
extern void rb_str_buf_append(void);
extern void rb_str_cat(void);
extern void rb_str_append(void);
extern void rb_str_concat(void);
extern void rb_str_plus(void);
extern void rb_str_dup(void);
extern void rb_str_substr(void);
extern void rb_str_subseq(void);
extern void rb_str_modify(void);
extern void rb_str_modify_expand(void);
extern void rb_str_resize(void);
extern void rb_str_set_len(void);
extern void rb_str_capacity(void);
extern void rb_str_equal(void);
extern void rb_str_cmp(void);
extern void rb_str_intern(void);
extern void rb_String(void);
extern void rb_check_string_type(void);
extern void rb_convert_type(void);
extern void rb_check_convert_type(void);
extern void rb_string_value(void);
extern void rb_string_value_cstr(void);
extern void rb_string_value_ptr(void);
extern void rb_type(void);
extern void rb_obj_class(void);
extern void rb_obj_classname(void);
extern void rb_class2name(void);
extern void rb_obj_alloc(void);
extern void rb_obj_is_kind_of(void);
extern void rb_obj_is_instance_of(void);
extern void rb_respond_to(void);
extern void rb_obj_respond_to(void);
extern void rb_equal(void);
extern void rb_check_type(void);
extern void rb_unexpected_type(void);
extern void rb_assert_failure(void);
extern void rb_out_of_long(void);
extern void rb_intern(void);
extern void rb_intern2(void);
extern void rb_intern_str(void);
extern void rb_id2name(void);
extern void rb_id2str(void);
extern void rb_sym2str(void);
extern void rb_id2sym(void);
extern void rb_sym2id(void);
extern void rb_int2big(void);
extern void rb_int2inum(void);
extern void rb_uint2inum(void);
extern void rb_ll2inum(void);
extern void rb_ull2inum(void);
extern void rb_num2long(void);
extern void rb_num2ulong(void);
extern void rb_num2int(void);
extern void rb_num2uint(void);
extern void rb_num2ll(void);
extern void rb_num2ull(void);
extern void rb_num2dbl(void);
extern void rb_num2chr(void);
extern void rb_float_new(void);
extern void rb_Integer(void);
extern void rb_Float(void);
extern void rb_str2inum(void);
extern void rb_cstr2inum(void);
extern void rb_ary_new(void);
extern void rb_ary_new_capa(void);
extern void rb_ary_push(void);
extern void rb_ary_pop(void);
extern void rb_ary_shift(void);
extern void rb_ary_unshift(void);
extern void rb_ary_entry(void);
extern void rb_ary_store(void);
extern void rb_ary_dup(void);
extern void rb_ary_join(void);
extern void rb_ary_clear(void);
extern void rb_rarray_len(void);
extern void rb_rarray_const_ptr(void);
extern void rb_Array(void);
extern void rb_check_array_type(void);
extern void rb_hash_new(void);
extern void rb_hash_new_capa(void);
extern void rb_hash_dup(void);
extern void rb_hash_aref(void);
extern void rb_hash_aset(void);
extern void rb_hash_bulk_insert(void);
extern void rb_hash_update_by(void);
extern void rb_hash_delete(void);
extern void rb_hash_lookup(void);
extern void rb_hash_lookup2(void);
extern void rb_hash_size_num(void);
extern void rb_interned_str(void);
extern void rb_interned_str_cstr(void);
extern void rb_get_kwargs(void);
extern void rb_keyword_given_p(void);
extern void rb_error_arity(void);
extern void rb_check_arity(void);
extern void rb_call_super(void);
extern void rb_call_super_kw(void);
extern void rb_class_new_instance(void);
extern void rb_class_new_instance_kw(void);
extern void rb_block_given_p(void);
extern void rb_block_proc(void);
extern void rb_yield(void);
extern void rb_yield_splat(void);
extern void rb_ensure(void);
extern void rb_rescue(void);
extern void rb_rescue2(void);
extern void rb_protect(void);
extern void rb_jump_tag(void);
extern void rb_enumeratorize_with_size(void);
extern void rb_frame_this_func(void);
extern void rb_ivar_get(void);
extern void rb_ivar_set(void);
extern void rb_ivar_defined(void);
extern void rb_attr_get(void);
extern void rb_gv_get(void);
extern void rb_gv_set(void);
extern void rb_lastline_get(void);
extern void rb_lastline_set(void);
extern void rb_backref_get(void);
extern void rb_backref_set(void);
extern void rb_exc_new(void);
extern void rb_exc_new_cstr(void);
extern void rb_exc_new_str(void);
extern void rb_sys_fail(void);
extern void rb_sys_fail_str(void);
extern void rb_syserr_fail(void);
extern void rb_syserr_fail_str(void);
extern void rb_eof_error(void);
extern void rb_notimplement(void);
extern void rb_errinfo(void);
extern void rb_set_errinfo(void);
extern void rb_gc_mark(void);
extern void rb_gc_mark_movable(void);
extern void rb_gc_location(void);
extern void rb_gc_register_address(void);
extern void rb_gc_unregister_address(void);
extern void rb_gc_register_mark_object(void);
extern void rb_global_variable(void);
extern void rb_enc_coderange(void);
extern void rb_enc_coderange_set(void);
extern void rb_enc_coderange_clear(void);
extern void rb_enc_get(void);
extern void rb_enc_from_index(void);
extern void rb_enc_to_index(void);
extern void rb_enc_find_index(void);
extern void rb_enc_find(void);
extern void rb_enc_from_encoding(void);
extern void rb_to_encoding(void);
extern void rb_find_encoding(void);
extern void rb_to_encoding_index(void);
extern void rb_enc_associate_index(void);
extern void rb_enc_copy(void);
extern void rb_enc_check(void);
extern void rb_enc_compatible(void);
extern void rb_ascii8bit_encoding(void);
extern void rb_ascii8bit_encindex(void);
extern void rb_utf8_encoding(void);
extern void rb_utf8_encindex(void);
extern void rb_usascii_encoding(void);
extern void rb_usascii_encindex(void);
extern void rb_locale_encoding(void);
extern void rb_locale_encindex(void);
extern void rb_filesystem_encoding(void);
extern void rb_filesystem_encindex(void);
extern void rb_default_external_encoding(void);
extern void rb_default_internal_encoding(void);
extern void rb_enc_name(void);
extern void rb_enc_mbminlen(void);
extern void rb_enc_mbmaxlen(void);
extern void rb_enc_dummy_p(void);
extern void rb_enc_asciicompat(void);
extern void rb_enc_mbclen(void);
extern void rb_enc_precise_mbclen(void);
extern void rb_enc_codelen(void);
extern void rb_enc_code_to_mbclen(void);
extern void rb_enc_mbcput(void);
extern void rb_enc_codepoint_len(void);
extern void rb_enc_prev_char(void);
extern void rb_enc_left_char_head(void);
extern void rb_enc_right_char_head(void);
extern void rb_enc_uint_chr(void);
extern void rb_enc_str_coderange(void);
extern void rb_enc_str_asciionly_p(void);
extern void rb_enc_str_new(void);
extern void rb_enc_str_new_cstr(void);
extern void rb_enc_interned_str(void);
extern void rb_enc_interned_str_cstr(void);
extern void rb_enc_str_buf_cat(void);
extern void rb_str_conv_enc(void);
extern void rb_str_conv_enc_opts(void);
extern void rb_external_str_new_with_enc(void);
extern void rb_enc_is_ascii_word(void);
extern void rb_io_extract_modeenc(void);
extern void rb_io_modestr_fmode(void);
extern void rb_io_modestr_oflags(void);
extern void rb_io_oflags_fmode(void);
extern void rb_io_memsize(void);
extern void rb_io_write(void);
extern void rb_io_addstr(void);
extern void rb_io_print(void);
extern void rb_io_printf(void);
extern void rb_io_puts(void);
extern void rb_absint_size(void);
extern void rb_assoc_new(void);
extern void rb_attr(void);
extern void rb_block_call(void);
extern void rb_class_superclass(void);
extern void rb_cstr_to_inum(void);
extern void rb_f_notimplement(void);
extern void rb_hash_set_ifnone(void);
extern void rb_integer_pack(void);
extern void rb_io_check_readable(void);
extern void rb_io_check_writable(void);
extern void rb_io_descriptor(void);
extern void rb_io_set_nonblock(void);
extern void rb_iv_get(void);
extern void rb_iv_set(void);
extern void rb_long2int(void);
extern void rb_memhash(void);
extern void rb_obj_dup(void);
extern void rb_out_of_int(void);
extern void rb_path2class(void);
extern void rb_ractor_local_storage_ptr_newkey(void);
extern void rb_ractor_local_storage_ptr(void);
extern void rb_ractor_local_storage_ptr_set(void);
extern void rb_require(void);
extern void rb_aref(void);
extern void rb_during_gc(void);
extern void rb_singleton_class(void);
extern void rb_str_drop_bytes(void);
extern void rb_str_locktmp(void);
extern void rb_str_new4(void);
extern void rb_str_unlocktmp(void);
extern void rb_syserr_new(void);
extern void rb_thread_call_with_gvl(void);
extern void rb_thread_call_without_gvl(void);
extern void rb_data_object_wrap(void);
extern void rb_ary_delete_at(void);
extern void rb_apply(void);
extern void rb_str_encode(void);
extern void rb_str_export_to_enc(void);
extern void rb_enc_get_index(void);
extern void rb_hash_foreach(void);
extern void rb_thread_current(void);
extern void rb_thread_local_aref(void);
extern void rb_thread_local_aset(void);
extern void rb_path_to_class(void);
extern VALUE rb_eNoMemError;
extern void rb_obj_clone(void);
extern void rb_obj_call_init(void);
extern void zruby_io_get_open_file(void);
extern VALUE rb_cTime;
extern VALUE rb_mWaitReadable;
extern VALUE rb_mWaitWritable;
extern VALUE ruby_verbose;

__attribute__((used)) void * const zruby_keep_symbols[] = {
    (void *)zruby_call_c_func,
    (void *)zruby_raise_jump,
    (void *)rb_raise,
    (void *)rb_exc_raise,
    (void *)rb_vsprintf,
    (void *)rb_sprintf,
    (void *)rb_funcall,
    (void *)rb_funcallv,
    (void *)rb_funcallv_kw,
    (void *)rb_funcallv_public,
    (void *)rb_scan_args,
    (void *)rb_scan_args_kw,
    (void *)rb_yield_values,
    (void *)rb_yield_values2,
    (void *)rb_ary_new_from_args,
    (void *)rb_ary_new_from_values,
    (void *)rb_warn,
    (void *)rb_warning,
    (void *)rb_bug,
    (void *)zruby_set_exception,
    (void *)zruby_funcallv,
    (void *)zruby_funcallv_kw,
    (void *)zruby_scan_args,
    (void *)zruby_warn_cstr,
    (void *)ruby_abi_version,
    (void *)ruby_xmalloc,
    (void *)ruby_xmalloc2,
    (void *)ruby_xcalloc,
    (void *)ruby_xrealloc,
    (void *)ruby_xrealloc2,
    (void *)ruby_xfree,
    (void *)rb_define_alloc_func,
    (void *)rb_undef_alloc_func,
    (void *)rb_define_module,
    (void *)rb_define_module_under,
    (void *)rb_define_module_id_under,
    (void *)rb_define_class,
    (void *)rb_define_class_under,
    (void *)rb_define_class_id_under,
    (void *)rb_include_module,
    (void *)rb_prepend_module,
    (void *)rb_extend_object,
    (void *)rb_define_method,
    (void *)rb_define_method_id,
    (void *)rb_define_private_method,
    (void *)rb_define_protected_method,
    (void *)rb_define_singleton_method,
    (void *)rb_define_module_function,
    (void *)rb_define_global_function,
    (void *)rb_define_alias,
    (void *)rb_alias,
    (void *)rb_undef_method,
    (void *)rb_undef,
    (void *)rb_define_attr,
    (void *)rb_define_const,
    (void *)rb_define_global_const,
    (void *)rb_const_get,
    (void *)rb_const_get_at,
    (void *)rb_const_set,
    (void *)rb_const_defined,
    (void *)rb_const_defined_at,
    (void *)rb_data_typed_object_wrap,
    (void *)rb_data_typed_object_zalloc,
    (void *)rb_check_typeddata,
    (void *)rb_typeddata_is_kind_of,
    (void *)rb_typeddata_inherited_p,
    (void *)rb_data_object_ptr_ref,
    (void *)rb_fl_test_raw,
    (void *)rb_fl_set_raw,
    (void *)rb_fl_unset_raw,
    (void *)rb_obj_frozen_p,
    (void *)rb_obj_freeze,
    (void *)rb_check_frozen,
    (void *)rb_error_frozen_object,
    (void *)rb_error_frozen,
    (void *)rb_obj_write,
    (void *)rb_obj_written,
    (void *)rb_str_new,
    (void *)rb_str_new_cstr,
    (void *)rb_str_new_static,
    (void *)rb_usascii_str_new,
    (void *)rb_usascii_str_new_cstr,
    (void *)rb_utf8_str_new,
    (void *)rb_utf8_str_new_cstr,
    (void *)rb_str_buf_new,
    (void *)rb_str_buf_new_cstr,
    (void *)rb_str_buf_cat,
    (void *)rb_str_buf_cat2,
    (void *)rb_str_buf_cat_ascii,
    (void *)rb_str_buf_append,
    (void *)rb_str_cat,
    (void *)rb_str_cat_cstr,
    (void *)rb_str_append,
    (void *)rb_str_concat,
    (void *)rb_str_plus,
    (void *)rb_str_dup,
    (void *)rb_str_substr,
    (void *)rb_str_subseq,
    (void *)rb_str_modify,
    (void *)rb_str_modify_expand,
    (void *)rb_str_resize,
    (void *)rb_str_set_len,
    (void *)rb_str_capacity,
    (void *)rb_str_equal,
    (void *)rb_str_cmp,
    (void *)rb_str_intern,
    (void *)rb_String,
    (void *)rb_obj_as_string,
    (void *)rb_check_string_type,
    (void *)rb_convert_type,
    (void *)rb_check_convert_type,
    (void *)rb_string_value,
    (void *)rb_string_value_cstr,
    (void *)rb_string_value_ptr,
    (void *)rb_rstring_ptr,
    (void *)rb_rstring_len,
    (void *)rb_type,
    (void *)rb_obj_class,
    (void *)rb_obj_classname,
    (void *)rb_class2name,
    (void *)rb_obj_alloc,
    (void *)rb_obj_is_kind_of,
    (void *)rb_obj_is_instance_of,
    (void *)rb_respond_to,
    (void *)rb_obj_respond_to,
    (void *)rb_equal,
    (void *)rb_inspect,
    (void *)rb_check_type,
    (void *)rb_unexpected_type,
    (void *)rb_assert_failure,
    (void *)rb_out_of_long,
    (void *)rb_intern,
    (void *)rb_intern2,
    (void *)rb_intern_str,
    (void *)rb_id2name,
    (void *)rb_id2str,
    (void *)rb_sym2str,
    (void *)rb_id2sym,
    (void *)rb_sym2id,
    (void *)rb_int2big,
    (void *)rb_int2inum,
    (void *)rb_uint2inum,
    (void *)rb_ll2inum,
    (void *)rb_ull2inum,
    (void *)rb_num2long,
    (void *)rb_num2ulong,
    (void *)rb_num2int,
    (void *)rb_num2uint,
    (void *)rb_num2ll,
    (void *)rb_num2ull,
    (void *)rb_num2dbl,
    (void *)rb_num2chr,
    (void *)rb_float_new,
    (void *)rb_Integer,
    (void *)rb_Float,
    (void *)rb_str2inum,
    (void *)rb_cstr2inum,
    (void *)rb_ary_new,
    (void *)rb_ary_new_capa,
    (void *)rb_ary_push,
    (void *)rb_ary_pop,
    (void *)rb_ary_shift,
    (void *)rb_ary_unshift,
    (void *)rb_ary_entry,
    (void *)rb_ary_store,
    (void *)rb_ary_dup,
    (void *)rb_ary_join,
    (void *)rb_ary_clear,
    (void *)rb_rarray_len,
    (void *)rb_rarray_const_ptr,
    (void *)rb_Array,
    (void *)rb_check_array_type,
    (void *)rb_hash_new,
    (void *)rb_hash_new_capa,
    (void *)rb_hash_dup,
    (void *)rb_hash_aref,
    (void *)rb_hash_aset,
    (void *)rb_hash_bulk_insert,
    (void *)rb_hash_update_by,
    (void *)rb_hash_delete,
    (void *)rb_hash_lookup,
    (void *)rb_hash_lookup2,
    (void *)rb_hash_size_num,
    (void *)rb_interned_str,
    (void *)rb_interned_str_cstr,
    (void *)rb_get_kwargs,
    (void *)rb_keyword_given_p,
    (void *)rb_error_arity,
    (void *)rb_check_arity,
    (void *)rb_call_super,
    (void *)rb_call_super_kw,
    (void *)rb_class_new_instance,
    (void *)rb_class_new_instance_kw,
    (void *)rb_block_given_p,
    (void *)rb_block_proc,
    (void *)rb_yield,
    (void *)rb_yield_splat,
    (void *)rb_ensure,
    (void *)rb_rescue,
    (void *)rb_rescue2,
    (void *)rb_protect,
    (void *)rb_jump_tag,
    (void *)rb_enumeratorize_with_size,
    (void *)rb_frame_this_func,
    (void *)rb_ivar_get,
    (void *)rb_ivar_set,
    (void *)rb_ivar_defined,
    (void *)rb_attr_get,
    (void *)rb_gv_get,
    (void *)rb_gv_set,
    (void *)rb_lastline_get,
    (void *)rb_lastline_set,
    (void *)rb_backref_get,
    (void *)rb_backref_set,
    (void *)rb_exc_new,
    (void *)rb_exc_new_cstr,
    (void *)rb_exc_new_str,
    (void *)rb_sys_fail,
    (void *)rb_sys_fail_str,
    (void *)rb_syserr_fail,
    (void *)rb_syserr_fail_str,
    (void *)rb_eof_error,
    (void *)rb_notimplement,
    (void *)rb_errinfo,
    (void *)rb_set_errinfo,
    (void *)rb_gc_mark,
    (void *)rb_gc_mark_movable,
    (void *)rb_gc_location,
    (void *)rb_gc_register_address,
    (void *)rb_gc_unregister_address,
    (void *)rb_gc_register_mark_object,
    (void *)rb_global_variable,
    (void *)rb_enc_coderange,
    (void *)rb_enc_coderange_set,
    (void *)rb_enc_coderange_clear,
    (void *)rb_enc_get,
    (void *)rb_enc_from_index,
    (void *)rb_enc_to_index,
    (void *)rb_enc_find_index,
    (void *)rb_enc_find,
    (void *)rb_enc_from_encoding,
    (void *)rb_to_encoding,
    (void *)rb_find_encoding,
    (void *)rb_to_encoding_index,
    (void *)rb_enc_associate,
    (void *)rb_enc_associate_index,
    (void *)rb_enc_copy,
    (void *)rb_enc_check,
    (void *)rb_enc_compatible,
    (void *)rb_ascii8bit_encoding,
    (void *)rb_ascii8bit_encindex,
    (void *)rb_utf8_encoding,
    (void *)rb_utf8_encindex,
    (void *)rb_usascii_encoding,
    (void *)rb_usascii_encindex,
    (void *)rb_locale_encoding,
    (void *)rb_locale_encindex,
    (void *)rb_filesystem_encoding,
    (void *)rb_filesystem_encindex,
    (void *)rb_default_external_encoding,
    (void *)rb_default_internal_encoding,
    (void *)rb_enc_name,
    (void *)rb_enc_mbminlen,
    (void *)rb_enc_mbmaxlen,
    (void *)rb_enc_dummy_p,
    (void *)rb_enc_asciicompat,
    (void *)rb_enc_mbclen,
    (void *)rb_enc_precise_mbclen,
    (void *)rb_enc_codelen,
    (void *)rb_enc_code_to_mbclen,
    (void *)rb_enc_mbcput,
    (void *)rb_enc_codepoint_len,
    (void *)rb_enc_prev_char,
    (void *)rb_enc_left_char_head,
    (void *)rb_enc_right_char_head,
    (void *)rb_enc_uint_chr,
    (void *)rb_enc_str_coderange,
    (void *)rb_enc_str_asciionly_p,
    (void *)rb_enc_str_new,
    (void *)rb_enc_str_new_cstr,
    (void *)rb_enc_interned_str,
    (void *)rb_enc_interned_str_cstr,
    (void *)rb_enc_str_buf_cat,
    (void *)rb_str_conv_enc,
    (void *)rb_str_conv_enc_opts,
    (void *)rb_external_str_new_with_enc,
    (void *)rb_enc_is_ascii_word,
    (void *)rb_io_extract_modeenc,
    (void *)rb_io_modestr_fmode,
    (void *)rb_io_modestr_oflags,
    (void *)rb_io_oflags_fmode,
    (void *)rb_io_memsize,
    (void *)rb_io_write,
    (void *)rb_io_addstr,
    (void *)rb_io_print,
    (void *)rb_io_printf,
    (void *)rb_io_puts,
    (void *)rb_str_catf,
    (void *)rb_enc_sprintf,
    (void *)rb_absint_size,
    (void *)rb_assoc_new,
    (void *)rb_attr,
    (void *)rb_block_call,
    (void *)rb_class_superclass,
    (void *)rb_cstr_to_inum,
    (void *)rb_f_notimplement,
    (void *)rb_hash_set_ifnone,
    (void *)rb_integer_pack,
    (void *)rb_io_check_readable,
    (void *)rb_io_check_writable,
    (void *)rb_io_descriptor,
    (void *)rb_io_set_nonblock,
    (void *)rb_iv_get,
    (void *)rb_iv_set,
    (void *)rb_long2int,
    (void *)rb_memhash,
    (void *)rb_obj_dup,
    (void *)rb_out_of_int,
    (void *)rb_path2class,
    (void *)rb_ractor_local_storage_ptr_newkey,
    (void *)rb_ractor_local_storage_ptr,
    (void *)rb_ractor_local_storage_ptr_set,
    (void *)rb_require,
    (void *)rb_aref,
    (void *)rb_during_gc,
    (void *)rb_singleton_class,
    (void *)rb_str_drop_bytes,
    (void *)rb_str_locktmp,
    (void *)rb_str_new4,
    (void *)rb_str_unlocktmp,
    (void *)rb_syserr_new,
    (void *)rb_thread_call_with_gvl,
    (void *)rb_thread_call_without_gvl,
    (void *)rb_data_object_wrap,
    (void *)rb_fatal,
    (void *)rb_ary_delete_at,
    (void *)rb_apply,
    (void *)rb_str_encode,
    (void *)rb_str_export_to_enc,
    (void *)rb_enc_get_index,
    (void *)rb_hash_foreach,
    (void *)rb_thread_current,
    (void *)rb_thread_local_aref,
    (void *)rb_thread_local_aset,
    (void *)rb_path_to_class,
    (void *)&rb_eNoMemError,
    (void *)rb_obj_clone,
    (void *)rb_obj_call_init,
    (void *)zruby_io_get_open_file,
    (void *)&rb_cTime,
    (void *)&rb_mWaitReadable,
    (void *)&rb_mWaitWritable,
    (void *)&ruby_verbose,
};
