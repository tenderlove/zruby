#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>

typedef uintptr_t VALUE;

extern void zruby_set_exception(VALUE exc, const char *msg);
extern VALUE zruby_funcallv(VALUE recv, VALUE mid, int argc, const VALUE *argv);

static __thread jmp_buf *zruby_current_jmp = NULL;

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
            res = f(recv, argc > 0 ? argv[0] : 4 /* Qnil */);
            break;
        }
        case 2: {
            VALUE (*f)(VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : 4, argc > 1 ? argv[1] : 4);
            break;
        }
        case 3: {
            VALUE (*f)(VALUE, VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : 4, argc > 1 ? argv[1] : 4, argc > 2 ? argv[2] : 4);
            break;
        }
        case 4: {
            VALUE (*f)(VALUE, VALUE, VALUE, VALUE, VALUE) = (VALUE (*)(VALUE, VALUE, VALUE, VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : 4, argc > 1 ? argv[1] : 4, argc > 2 ? argv[2] : 4, argc > 3 ? argv[3] : 4);
            break;
        }
        case -1: {
            VALUE (*f)(int, const VALUE *, VALUE) = (VALUE (*)(int, const VALUE *, VALUE))func_ptr;
            res = f(argc, argv, recv);
            break;
        }
        case -2: {
            VALUE (*f)(VALUE, VALUE) = (VALUE (*)(VALUE, VALUE))func_ptr;
            res = f(recv, argc > 0 ? argv[0] : 4);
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

void rb_raise(VALUE exc, const char *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    zruby_set_exception(exc, buf);
    if (zruby_current_jmp) {
        longjmp(*zruby_current_jmp, 1);
    }
    abort();
}

void rb_exc_raise(VALUE exc) {
    zruby_set_exception(exc, NULL);
    if (zruby_current_jmp) {
        longjmp(*zruby_current_jmp, 1);
    }
    abort();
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

VALUE rb_funcallv_public(VALUE recv, VALUE mid, int argc, const VALUE *argv) {
    return zruby_funcallv(recv, mid, argc, argv);
}

void rb_warn(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "%s\n", buf);
}

void rb_warning(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "%s\n", buf);
}

extern void rb_define_module(void);
extern void rb_define_module_under(void);
extern void rb_define_module_id_under(void);
extern void rb_define_class(void);
extern void rb_define_class_under(void);
extern void rb_define_class_id_under(void);
extern void rb_define_method(void);
extern void rb_define_singleton_method(void);
extern void rb_define_module_function(void);
extern void rb_define_global_function(void);
extern void rb_define_const(void);
extern void rb_str_new(void);
extern void rb_str_new_cstr(void);
extern void rb_str_new_static(void);
extern void rb_str_cat(void);
extern void rb_str_cat_cstr(void);
extern void rb_string_value(void);
extern void rb_string_value_cstr(void);
extern void rb_string_value_ptr(void);
extern void rb_type(void);
extern void rb_check_type(void);
extern void rb_unexpected_type(void);
extern void rb_assert_failure(void);
extern void rb_out_of_long(void);
extern void rb_intern(void);
extern void rb_intern2(void);
extern void rb_id2name(void);
extern void rb_id2sym(void);
extern void rb_sym2id(void);
extern void rb_int2big(void);
extern void rb_int2inum(void);
extern void rb_num2long(void);
extern void rb_num2ulong(void);
extern void rb_num2int(void);
extern void rb_num2uint(void);
extern void rb_ary_new(void);
extern void rb_ary_new_capa(void);
extern void rb_ary_push(void);
extern void rb_ary_entry(void);
extern void rb_hash_new(void);
extern void rb_hash_aref(void);
extern void rb_hash_aset(void);
extern void rb_gc_mark(void);
extern void rb_gc_register_address(void);
extern void rb_gc_unregister_address(void);
extern void rb_gc_register_mark_object(void);
extern void ruby_abi_version(void);

__attribute__((used)) void * const zruby_keep_symbols[] = {
    (void *)zruby_call_c_func,
    (void *)rb_raise,
    (void *)rb_exc_raise,
    (void *)rb_funcall,
    (void *)rb_funcallv,
    (void *)rb_funcallv_public,
    (void *)rb_warn,
    (void *)rb_warning,
    (void *)zruby_set_exception,
    (void *)zruby_funcallv,
    (void *)ruby_abi_version,
    (void *)rb_define_module,
    (void *)rb_define_module_under,
    (void *)rb_define_module_id_under,
    (void *)rb_define_class,
    (void *)rb_define_class_under,
    (void *)rb_define_class_id_under,
    (void *)rb_define_method,
    (void *)rb_define_singleton_method,
    (void *)rb_define_module_function,
    (void *)rb_define_global_function,
    (void *)rb_define_const,
    (void *)rb_str_new,
    (void *)rb_str_new_cstr,
    (void *)rb_str_new_static,
    (void *)rb_str_cat,
    (void *)rb_str_cat_cstr,
    (void *)rb_string_value,
    (void *)rb_string_value_cstr,
    (void *)rb_string_value_ptr,
    (void *)rb_type,
    (void *)rb_check_type,
    (void *)rb_unexpected_type,
    (void *)rb_assert_failure,
    (void *)rb_out_of_long,
    (void *)rb_intern,
    (void *)rb_intern2,
    (void *)rb_id2name,
    (void *)rb_id2sym,
    (void *)rb_sym2id,
    (void *)rb_int2big,
    (void *)rb_int2inum,
    (void *)rb_num2long,
    (void *)rb_num2ulong,
    (void *)rb_num2int,
    (void *)rb_num2uint,
    (void *)rb_ary_new,
    (void *)rb_ary_new_capa,
    (void *)rb_ary_push,
    (void *)rb_ary_entry,
    (void *)rb_hash_new,
    (void *)rb_hash_aref,
    (void *)rb_hash_aset,
    (void *)rb_gc_mark,
    (void *)rb_gc_register_address,
    (void *)rb_gc_unregister_address,
    (void *)rb_gc_register_mark_object,
};
