#ifndef ZRUBY_RUBY_H
#define ZRUBY_RUBY_H 1

#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdarg.h>
#include <limits.h>
#include <errno.h>
#include <ctype.h>
#include <assert.h>
#include <math.h>
#include <time.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/time.h>
#include "ruby/config.h"
#include "ruby/version.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef uintptr_t VALUE;
typedef uintptr_t ID;
typedef intptr_t SIGNED_VALUE;
typedef uintptr_t st_data_t;
typedef uintptr_t st_index_t;
typedef pid_t rb_pid_t;

/* Compiler & utility macros */
#ifndef NORETURN
#define NORETURN(x) __attribute__((__noreturn__)) x
#endif
#ifndef PRINTF_ARGS
#define PRINTF_ARGS(decl, string_index, first_to_check) decl __attribute__((format(printf, string_index, first_to_check)))
#endif
#ifndef RUBY_ASSERT
#define RUBY_ASSERT(expr) ((expr) ? (void)0 : rb_bug("RUBY_ASSERT failed: %s", #expr))
#endif
#ifndef _
#define _(args) args
#endif
#ifndef RUBY_EXTERN
#define RUBY_EXTERN extern
#endif
#ifndef InitVM
#define InitVM(ext) do { void InitVM_##ext(void); InitVM_##ext(); } while (0)
#endif
#ifndef InitVM_EXT
#define InitVM_EXT(ext) void InitVM_##ext(void)
#endif
#ifndef UNREACHABLE
#define UNREACHABLE __builtin_unreachable()
#endif
#ifndef UNREACHABLE_RETURN
#define UNREACHABLE_RETURN(v) __builtin_unreachable()
#endif
#ifndef ASSUME
#define ASSUME(x) ((void)0)
#endif
#ifndef RB_LIKELY
#define RB_LIKELY(x) __builtin_expect(!!(x), 1)
#endif
#ifndef RB_UNLIKELY
#define RB_UNLIKELY(x) __builtin_expect(!!(x), 0)
#endif
#ifndef LIKELY
#define LIKELY(x) RB_LIKELY(x)
#endif
#ifndef UNLIKELY
#define UNLIKELY(x) RB_UNLIKELY(x)
#endif
#ifndef RB_UNUSED_VAR
#define RB_UNUSED_VAR(x) x __attribute__((__unused__))
#endif
#ifndef PACKED_STRUCT_UNALIGNED
#define PACKED_STRUCT_UNALIGNED(x) x __attribute__((__packed__))
#endif
#ifndef STRINGIZE
#define STRINGIZE0(expr) #expr
#define STRINGIZE(expr) STRINGIZE0(expr)
#endif

#define PRI_LONG_PREFIX "l"
#define PRI_INT_PREFIX ""
#define PRIdVALUE PRI_LONG_PREFIX"d"
#define PRIuVALUE PRI_LONG_PREFIX"u"
#define PRIxVALUE PRI_LONG_PREFIX"x"
#define PRIsVALUE PRI_LONG_PREFIX"i"
#define PRI_SIZE_PREFIX "z"
#define PRIdSIZE PRI_SIZE_PREFIX"d"
#define PRIiSIZE PRI_SIZE_PREFIX"i"
#define PRIoSIZE PRI_SIZE_PREFIX"o"
#define PRIuSIZE PRI_SIZE_PREFIX"u"
#define PRIxSIZE PRI_SIZE_PREFIX"x"
#define PRIXSIZE PRI_SIZE_PREFIX"X"

#ifndef ANYARGS
#ifdef __cplusplus
#define ANYARGS ...
#else
#define ANYARGS
#endif
#endif
#define RUBY_METHOD_FUNC(func) ((VALUE (*)(ANYARGS))(func))

#ifndef LONG_LONG
#define LONG_LONG long long
#endif

/* Locale-insensitive ctype: ASCII only, whatever the C locale says. */
static inline int rb_isascii(int c) { return '\0' <= c && c <= '\x7f'; }
static inline int rb_isupper(int c) { return 'A' <= c && c <= 'Z'; }
static inline int rb_islower(int c) { return 'a' <= c && c <= 'z'; }
static inline int rb_isalpha(int c) { return rb_isupper(c) || rb_islower(c); }
static inline int rb_isdigit(int c) { return '0' <= c && c <= '9'; }
static inline int rb_isalnum(int c) { return rb_isalpha(c) || rb_isdigit(c); }
static inline int rb_isxdigit(int c) { return rb_isdigit(c) || ('A' <= c && c <= 'F') || ('a' <= c && c <= 'f'); }
static inline int rb_isblank(int c) { return c == ' ' || c == '\t'; }
static inline int rb_isspace(int c) { return c == ' ' || ('\t' <= c && c <= '\r'); }
static inline int rb_iscntrl(int c) { return ('\0' <= c && c < ' ') || c == '\x7f'; }
static inline int rb_isprint(int c) { return ' ' <= c && c <= '\x7e'; }
static inline int rb_isgraph(int c) { return '!' <= c && c <= '\x7e'; }
static inline int rb_ispunct(int c) { return rb_isgraph(c) && !rb_isalnum(c); }
static inline int rb_toupper(int c) { return rb_islower(c) ? (c & 0x5f) : c; }
static inline int rb_tolower(int c) { return rb_isupper(c) ? (c | 0x20) : c; }
#ifndef ISPRINT
#define ISASCII  rb_isascii
#define ISPRINT  rb_isprint
#define ISGRAPH  rb_isgraph
#define ISSPACE  rb_isspace
#define ISUPPER  rb_isupper
#define ISLOWER  rb_islower
#define ISALNUM  rb_isalnum
#define ISALPHA  rb_isalpha
#define ISDIGIT  rb_isdigit
#define ISXDIGIT rb_isxdigit
#define ISBLANK  rb_isblank
#define ISCNTRL  rb_iscntrl
#define ISPUNCT  rb_ispunct
#endif
#define TOUPPER rb_toupper
#define TOLOWER rb_tolower
int st_locale_insensitive_strcasecmp(const char *s1, const char *s2);
int st_locale_insensitive_strncasecmp(const char *s1, const char *s2, size_t n);
#define STRCASECMP(s1, s2) (st_locale_insensitive_strcasecmp((s1), (s2)))
#define STRNCASECMP(s1, s2, n) (st_locale_insensitive_strncasecmp((s1), (s2), (n)))
#define STRTOUL(str, endptr, base) (strtoul((str), (endptr), (base)))

/* Special constants matching ZRuby's Value tags, except false: C sees it as 0,
   so `if (v)` on a returned VALUE tests truthiness the way extensions expect. */
enum ruby_special_consts {
    RUBY_Qfalse = 0x00,
    RUBY_Qtrue  = 0x14,
    RUBY_Qnil   = 0x24,

    RUBY_IMMEDIATE_MASK = 0x07,
    RUBY_FIXNUM_FLAG    = 0x01,
    RUBY_FLONUM_MASK    = 0x03,
    RUBY_FLONUM_FLAG    = 0x02,
    RUBY_SYMBOL_FLAG    = 0x0c,
    RUBY_SPECIAL_SHIFT  = 8
};

#define RUBY_Qundef ((VALUE)0x1c1c1c1c1c1c1c1cULL)
#define Qfalse ((VALUE)RUBY_Qfalse)
#define Qnil   ((VALUE)RUBY_Qnil)
#define Qtrue  ((VALUE)RUBY_Qtrue)
#define Qundef RUBY_Qundef

/* Value type constants */
enum ruby_value_type {
    RUBY_T_NONE   = 0x00,

    RUBY_T_OBJECT = 0x01,
    RUBY_T_CLASS  = 0x02,
    RUBY_T_MODULE = 0x03,
    RUBY_T_FLOAT  = 0x04,
    RUBY_T_STRING = 0x05,
    RUBY_T_REGEXP = 0x06,
    RUBY_T_ARRAY  = 0x07,
    RUBY_T_HASH   = 0x08,
    RUBY_T_STRUCT = 0x09,
    RUBY_T_BIGNUM = 0x0a,
    RUBY_T_FILE   = 0x0b,
    RUBY_T_DATA   = 0x0c,
    RUBY_T_MATCH  = 0x0d,
    RUBY_T_COMPLEX  = 0x0e,
    RUBY_T_RATIONAL = 0x0f,

    RUBY_T_NIL    = 0x11,
    RUBY_T_TRUE   = 0x12,
    RUBY_T_FALSE  = 0x13,
    RUBY_T_SYMBOL = 0x14,
    RUBY_T_FIXNUM = 0x15,
    RUBY_T_UNDEF  = 0x16,

    RUBY_T_IMEMO  = 0x1a,
    RUBY_T_NODE   = 0x1b,
    RUBY_T_ICLASS = 0x1c,
    RUBY_T_ZOMBIE = 0x1d,
    RUBY_T_MOVED  = 0x1e,

    RUBY_T_MASK   = 0x1f
};

#define T_NONE   RUBY_T_NONE
#define T_NIL    RUBY_T_NIL
#define T_OBJECT RUBY_T_OBJECT
#define T_CLASS  RUBY_T_CLASS
#define T_ICLASS RUBY_T_ICLASS
#define T_MODULE RUBY_T_MODULE
#define T_FLOAT  RUBY_T_FLOAT
#define T_STRING RUBY_T_STRING
#define T_REGEXP RUBY_T_REGEXP
#define T_ARRAY  RUBY_T_ARRAY
#define T_HASH   RUBY_T_HASH
#define T_STRUCT RUBY_T_STRUCT
#define T_BIGNUM RUBY_T_BIGNUM
#define T_FILE   RUBY_T_FILE
#define T_FIXNUM RUBY_T_FIXNUM
#define T_TRUE   RUBY_T_TRUE
#define T_FALSE  RUBY_T_FALSE
#define T_DATA   RUBY_T_DATA
#define T_MATCH  RUBY_T_MATCH
#define T_SYMBOL RUBY_T_SYMBOL
#define T_RATIONAL RUBY_T_RATIONAL
#define T_COMPLEX RUBY_T_COMPLEX
#define T_IMEMO  RUBY_T_IMEMO
#define T_UNDEF  RUBY_T_UNDEF
#define T_NODE   RUBY_T_NODE
#define T_ZOMBIE RUBY_T_ZOMBIE
#define T_MOVED  RUBY_T_MOVED
#define T_MASK   RUBY_T_MASK

/* Immediate and type predicates */
#define RB_TEST(v) ((VALUE)(v) != RUBY_Qfalse && (VALUE)(v) != RUBY_Qnil && (VALUE)(v) != RUBY_Qundef)
#define RTEST(v) RB_TEST(v)
#define RB_NIL_P(v) ((VALUE)(v) == RUBY_Qnil)
#define NIL_P(v) RB_NIL_P(v)
#define RB_FIXNUM_P(v) (((int)(intptr_t)(v) & RUBY_FIXNUM_FLAG) != 0)
#define FIXNUM_P(v) RB_FIXNUM_P(v)
#define RB_STATIC_SYM_P(v) (((VALUE)(v) & ~((~(VALUE)0) << RUBY_SPECIAL_SHIFT)) == RUBY_SYMBOL_FLAG)
#define STATIC_SYM_P(v) RB_STATIC_SYM_P(v)
#define RB_FLONUM_P(v) ((((int)(intptr_t)(v)) & RUBY_FLONUM_MASK) == RUBY_FLONUM_FLAG)
#define FLONUM_P(v) RB_FLONUM_P(v)
#define RB_IMMEDIATE_P(v) (((VALUE)(v) & RUBY_IMMEDIATE_MASK) != 0)
#define IMMEDIATE_P(v) RB_IMMEDIATE_P(v)
#define RB_SPECIAL_CONST_P(v) (RB_IMMEDIATE_P(v) || (VALUE)(v) == 0)
#define SPECIAL_CONST_P(v) RB_SPECIAL_CONST_P(v)

int rb_type(VALUE obj);
void rb_check_type(VALUE obj, int t);
#define BUILTIN_TYPE(x) rb_type(x)
#define RB_BUILTIN_TYPE(x) rb_type(x)
#define TYPE(x) rb_type(x)
#define RB_TYPE_P(obj, t) ( \
    ((t) == RUBY_T_FIXNUM) ? RB_FIXNUM_P(obj) : \
    ((t) == RUBY_T_TRUE)   ? ((obj) == RUBY_Qtrue) : \
    ((t) == RUBY_T_FALSE)  ? ((obj) == RUBY_Qfalse) : \
    ((t) == RUBY_T_NIL)    ? ((obj) == RUBY_Qnil) : \
    ((t) == RUBY_T_UNDEF)  ? ((obj) == RUBY_Qundef) : \
    ((t) == RUBY_T_SYMBOL) ? RB_STATIC_SYM_P(obj) : \
    ((t) == RUBY_T_FLOAT)  ? (RB_FLONUM_P(obj) || (!RB_SPECIAL_CONST_P(obj) && rb_type(obj) == RUBY_T_FLOAT)) : \
    (!RB_SPECIAL_CONST_P(obj) && rb_type(obj) == (t)))
#define RB_DYNAMIC_SYM_P(v) 0
#define RB_SYMBOL_P(v) RB_STATIC_SYM_P(v)
#define SYMBOL_P(v) RB_SYMBOL_P(v)
#define RB_FLOAT_TYPE_P(v) RB_TYPE_P((v), RUBY_T_FLOAT)
#define RB_INTEGER_TYPE_P(v) (RB_FIXNUM_P(v) || RB_TYPE_P((v), RUBY_T_BIGNUM))
#define Check_Type(v, t) rb_check_type((VALUE)(v), (t))

/* Object user flags & frozen state */
#define RUBY_FL_USHIFT 12
#define RUBY_FL_USER0  (((VALUE)1)<<(RUBY_FL_USHIFT+0))
#define RUBY_FL_USER1  (((VALUE)1)<<(RUBY_FL_USHIFT+1))
#define RUBY_FL_USER2  (((VALUE)1)<<(RUBY_FL_USHIFT+2))
#define RUBY_FL_USER3  (((VALUE)1)<<(RUBY_FL_USHIFT+3))
#define RUBY_FL_USER4  (((VALUE)1)<<(RUBY_FL_USHIFT+4))
#define RUBY_FL_USER5  (((VALUE)1)<<(RUBY_FL_USHIFT+5))
#define RUBY_FL_USER6  (((VALUE)1)<<(RUBY_FL_USHIFT+6))
#define RUBY_FL_USER7  (((VALUE)1)<<(RUBY_FL_USHIFT+7))
#define RUBY_FL_USER8  (((VALUE)1)<<(RUBY_FL_USHIFT+8))
#define RUBY_FL_USER9  (((VALUE)1)<<(RUBY_FL_USHIFT+9))
#define RUBY_FL_USER10 (((VALUE)1)<<(RUBY_FL_USHIFT+10))
#define RUBY_FL_USER11 (((VALUE)1)<<(RUBY_FL_USHIFT+11))
#define RUBY_FL_USER12 (((VALUE)1)<<(RUBY_FL_USHIFT+12))
#define RUBY_FL_USER13 (((VALUE)1)<<(RUBY_FL_USHIFT+13))
#define RUBY_FL_USER14 (((VALUE)1)<<(RUBY_FL_USHIFT+14))

#define FL_USHIFT RUBY_FL_USHIFT
#define FL_USER0  RUBY_FL_USER0
#define FL_USER1  RUBY_FL_USER1
#define FL_USER2  RUBY_FL_USER2
#define FL_USER3  RUBY_FL_USER3
#define FL_USER4  RUBY_FL_USER4
#define FL_USER5  RUBY_FL_USER5
#define FL_USER6  RUBY_FL_USER6
#define FL_USER7  RUBY_FL_USER7
#define FL_USER8  RUBY_FL_USER8
#define FL_USER9  RUBY_FL_USER9
#define FL_USER10 RUBY_FL_USER10
#define FL_USER11 RUBY_FL_USER11
#define FL_USER12 RUBY_FL_USER12
#define FL_USER13 RUBY_FL_USER13
#define FL_USER14 RUBY_FL_USER14

VALUE rb_fl_test_raw(VALUE obj, VALUE flags);
void rb_fl_set_raw(VALUE obj, VALUE flags);
void rb_fl_unset_raw(VALUE obj, VALUE flags);
int rb_obj_frozen_p(VALUE obj);
VALUE rb_obj_freeze(VALUE obj);
void rb_check_frozen(VALUE obj);
void rb_error_frozen_object(VALUE obj);
void rb_error_frozen(const char *what);

#define RB_FL_TEST_RAW(x, f) rb_fl_test_raw((VALUE)(x), (VALUE)(f))
#define RB_FL_TEST(x, f) (RB_SPECIAL_CONST_P(x) ? (VALUE)0 : RB_FL_TEST_RAW((x), (f)))
#define RB_FL_SET_RAW(x, f) rb_fl_set_raw((VALUE)(x), (VALUE)(f))
#define RB_FL_SET(x, f) (RB_SPECIAL_CONST_P(x) ? (void)0 : RB_FL_SET_RAW((x), (f)))
#define RB_FL_UNSET_RAW(x, f) rb_fl_unset_raw((VALUE)(x), (VALUE)(f))
#define RB_FL_UNSET(x, f) (RB_SPECIAL_CONST_P(x) ? (void)0 : RB_FL_UNSET_RAW((x), (f)))

#define FL_TEST_RAW(x, f) RB_FL_TEST_RAW((x), (f))
#define FL_TEST(x, f) RB_FL_TEST((x), (f))
#define FL_SET_RAW(x, f) RB_FL_SET_RAW((x), (f))
#define FL_SET(x, f) RB_FL_SET((x), (f))
#define FL_UNSET_RAW(x, f) RB_FL_UNSET_RAW((x), (f))
#define FL_UNSET(x, f) RB_FL_UNSET((x), (f))

#define RB_OBJ_FROZEN(x) (!!rb_obj_frozen_p((VALUE)(x)))
#define RB_OBJ_FROZEN_RAW(x) RB_OBJ_FROZEN(x)
#define OBJ_FROZEN(x) RB_OBJ_FROZEN(x)
#define OBJ_FROZEN_RAW(x) RB_OBJ_FROZEN(x)
#define RB_OBJ_FREEZE(x) ((void)rb_obj_freeze((VALUE)(x)))
#define OBJ_FREEZE(x) RB_OBJ_FREEZE(x)
#define OBJ_FREEZE_RAW(x) RB_OBJ_FREEZE(x)

/* Write barriers & GC */
VALUE rb_obj_write(VALUE a, VALUE *slot, VALUE b);
VALUE rb_obj_written(VALUE a, VALUE oldv, VALUE b);
#define RB_OBJ_WRITE(a, slot, b) rb_obj_write((VALUE)(a), (VALUE *)(slot), (VALUE)(b))
#define RB_OBJ_WRITTEN(a, oldv, b) rb_obj_written((VALUE)(a), (VALUE)(oldv), (VALUE)(b))
#define RB_GC_GUARD(v) (*__extension__ ({ volatile VALUE *rb_gc_guarded_ptr = &(v); __asm__("" : : "m"(rb_gc_guarded_ptr)); rb_gc_guarded_ptr; }))
void rb_gc_mark(VALUE ptr);
void rb_gc_mark_movable(VALUE ptr);
VALUE rb_gc_location(VALUE ptr);
void rb_gc_register_address(VALUE *addr);
void rb_gc_register_mark_object(VALUE obj);
void rb_global_variable(VALUE *addr);

/* Fixnum / Numeric limits & conversions */
#define RUBY_FIXNUM_MAX (LONG_MAX >> 1)
#define RUBY_FIXNUM_MIN (LONG_MIN >> 1)
#define FIXNUM_MAX RUBY_FIXNUM_MAX
#define FIXNUM_MIN RUBY_FIXNUM_MIN
#define POSFIXABLE(f) ((f) <= RUBY_FIXNUM_MAX)
#define NEGFIXABLE(f) ((f) >= RUBY_FIXNUM_MIN)
#define FIXABLE(f) (POSFIXABLE(f) && NEGFIXABLE(f))

#define RB_INT2FIX(i) (((VALUE)(i) << 1) | RUBY_FIXNUM_FLAG)
#define INT2FIX(i) RB_INT2FIX(i)
#define LONG2FIX(i) RB_INT2FIX(i)
#define ST2FIX(h) LONG2FIX((long)(h))
#define RB_CHR2FIX(x) RB_INT2FIX((long)((x)&0xff))
#define CHR2FIX(x) RB_CHR2FIX(x)
#define RB_FIX2LONG(v) ((long)(((intptr_t)(v)) >> 1))
#define FIX2LONG(v) RB_FIX2LONG(v)
#define RB_FIX2INT(v) ((int)RB_FIX2LONG(v))
#define FIX2INT(v) RB_FIX2INT(v)
#define RB_FIX2ULONG(v) ((unsigned long)RB_FIX2LONG(v))
#define FIX2ULONG(v) RB_FIX2ULONG(v)
#define FIX2UINT(v) ((unsigned int)RB_FIX2LONG(v))

long rb_num2long(VALUE val);
unsigned long rb_num2ulong(VALUE val);
int rb_num2int(VALUE val);
unsigned int rb_num2uint(VALUE val);
long long rb_num2ll(VALUE val);
unsigned long long rb_num2ull(VALUE val);
double rb_num2dbl(VALUE val);
char rb_num2chr(VALUE val);
VALUE rb_int2inum(intptr_t n);
VALUE rb_uint2inum(uintptr_t n);
VALUE rb_ll2inum(long long n);
VALUE rb_ull2inum(unsigned long long n);
VALUE rb_float_new(double d);
VALUE rb_Integer(VALUE val);
VALUE rb_Float(VALUE val);

#define NUM2LONG(v) (RB_FIXNUM_P(v) ? RB_FIX2LONG(v) : rb_num2long(v))
#define RB_NUM2LONG(v) NUM2LONG(v)
#define NUM2ULONG(v) rb_num2ulong(v)
#define NUM2INT(v) (RB_FIXNUM_P(v) ? RB_FIX2INT(v) : rb_num2int(v))
#define NUM2UINT(v) rb_num2uint(v)
#define NUM2LL(v) (RB_FIXNUM_P(v) ? (long long)RB_FIX2LONG(v) : rb_num2ll(v))
#define NUM2ULL(v) rb_num2ull(v)
#define NUM2SIZET(v) ((size_t)NUM2ULL(v))
#define NUM2SSIZET(v) ((ssize_t)NUM2LL(v))
#ifndef NUM2OFFT
#define NUM2OFFT(v) ((off_t)NUM2LL(v))
#endif
#define NUM2DBL(v) rb_num2dbl(v)
#define NUM2CHR(v) rb_num2chr(v)
#define INT2NUM(n) rb_int2inum(n)
#define UINT2NUM(n) rb_uint2inum(n)
#define LONG2NUM(n) rb_int2inum(n)
#define ULONG2NUM(n) rb_uint2inum(n)
#define LL2NUM(n) rb_ll2inum(n)
#define ULL2NUM(n) rb_ull2inum(n)
#define SIZET2NUM(n) rb_ull2inum(n)
#define SSIZET2NUM(n) rb_ll2inum(n)
#ifndef OFFT2NUM
#define OFFT2NUM(n) rb_ll2inum(n)
#endif
#define DBL2NUM(d) rb_float_new(d)

/* Memory allocation */
void *ruby_xmalloc(size_t size);
void *ruby_xmalloc2(size_t n, size_t size);
void *ruby_xcalloc(size_t n, size_t size);
void *ruby_xrealloc(void *ptr, size_t new_size);
void *ruby_xrealloc2(void *ptr, size_t n, size_t size);
void ruby_xfree(void *ptr);

#define xmalloc ruby_xmalloc
#define xmalloc2 ruby_xmalloc2
#define xcalloc ruby_xcalloc
#define xrealloc ruby_xrealloc
#define xrealloc2 ruby_xrealloc2
#define xfree ruby_xfree

#define ALLOC_N(type, n) ((type *)ruby_xmalloc2((size_t)(n), sizeof(type)))
#define ALLOC(type) ((type *)ruby_xmalloc(sizeof(type)))
#define ZALLOC_N(type, n) ((type *)ruby_xcalloc((size_t)(n), sizeof(type)))
#define ZALLOC(type) (ZALLOC_N(type, 1))
#define REALLOC_N(var, type, n) ((var) = (type *)ruby_xrealloc2((char *)(var), (size_t)(n), sizeof(type)))
#define ALLOCA_N(type, n) ((type *)alloca(sizeof(type) * (size_t)(n)))

#define RB_ALLOCV(v, n) ((v) = (VALUE)ruby_xmalloc((size_t)(n)), (void *)(v))
#define RB_ALLOCV_N(type, v, n) ((v) = (VALUE)ruby_xmalloc2((size_t)(n), sizeof(type)), (type *)(v))
#define RB_ALLOCV_END(v) (ruby_xfree((void *)(v)), (v) = 0)
#define ALLOCV(v, n) RB_ALLOCV(v, n)
#define ALLOCV_N(type, v, n) RB_ALLOCV_N(type, v, n)
#define ALLOCV_END(v) RB_ALLOCV_END(v)

#define MEMZERO(p, type, n) memset((p), 0, sizeof(type) * (size_t)(n))
#define MEMCPY(p1, p2, type, n) memcpy((p1), (p2), sizeof(type) * (size_t)(n))
#define MEMMOVE(p1, p2, type, n) memmove((p1), (p2), sizeof(type) * (size_t)(n))
#define MEMCMP(p1, p2, type, n) memcmp((p1), (p2), sizeof(type) * (size_t)(n))

/* TypedData API */
typedef void (*RUBY_DATA_FUNC)(void *);
#define RUBY_DEFAULT_FREE ((RUBY_DATA_FUNC)-1)
#define RUBY_NEVER_FREE   ((RUBY_DATA_FUNC)0)
#define RUBY_TYPED_DEFAULT_FREE RUBY_DEFAULT_FREE
#define RUBY_TYPED_NEVER_FREE   RUBY_NEVER_FREE

#define RUBY_TYPED_FREE_IMMEDIATELY 1
#define RUBY_TYPED_WB_PROTECTED     (1U<<5)
#define RUBY_TYPED_PROMOTED1        (1U<<6)
#define RUBY_TYPED_FROZEN_SHAREABLE (1U<<8)
#define RUBY_TYPED_EMBEDDABLE       (1U<<10)

typedef struct rb_data_type_struct rb_data_type_t;
struct rb_data_type_struct {
    const char *wrap_struct_name;
    struct {
        void (*dmark)(void *);
        void (*dfree)(void *);
        size_t (*dsize)(const void *);
        void (*dcompact)(void *);
        void *reserved[1];
    } function;
    const rb_data_type_t *parent;
    void *data;
    VALUE flags;
};

VALUE rb_data_typed_object_wrap(VALUE klass, void *datap, const rb_data_type_t *type);
VALUE rb_data_typed_object_zalloc(VALUE klass, size_t size, const rb_data_type_t *type);
void *rb_check_typeddata(VALUE obj, const rb_data_type_t *data_type);
int rb_typeddata_is_kind_of(VALUE obj, const rb_data_type_t *data_type);
int rb_typeddata_inherited_p(const rb_data_type_t *child, const rb_data_type_t *parent);
void **rb_data_object_ptr_ref(VALUE obj);

#define DATA_PTR(v) (*rb_data_object_ptr_ref((VALUE)(v)))
#define RTYPEDDATA_DATA(v) DATA_PTR(v)
#define RTYPEDDATA_P(v) RB_TYPE_P((v), RUBY_T_DATA)

#define TypedData_Wrap_Struct(klass, data_type, sval) \
    rb_data_typed_object_wrap((klass), (sval), (data_type))
#define TypedData_Make_Struct(klass, type, data_type, sval) \
    ((sval) = ZALLOC(type), rb_data_typed_object_wrap((klass), (sval), (data_type)))
#define TypedData_Get_Struct(obj, type, data_type, sval) \
    ((sval) = (type *)rb_check_typeddata((obj), (data_type)))
#define Check_TypedStruct(v, t) rb_check_typeddata((VALUE)(v), (t))

typedef void (*RUBY_DATA_FUNC)(void *);
VALUE rb_data_object_wrap(VALUE klass, void *datap, RUBY_DATA_FUNC dmark, RUBY_DATA_FUNC dfree);
#define Data_Wrap_Struct(klass, mark, free, sval) \
    rb_data_object_wrap((klass), (sval), (RUBY_DATA_FUNC)(mark), (RUBY_DATA_FUNC)(free))
#define Data_Make_Struct(klass, type, mark, free, sval) \
    ((sval) = ZALLOC(type), Data_Wrap_Struct((klass), (mark), (free), (sval)))
#define Data_Get_Struct(obj, type, sval) \
    ((sval) = (type *)DATA_PTR(obj))

/* String and Array accessors via C-API functions */
char *rb_rstring_ptr(VALUE str);
long rb_rstring_len(VALUE str);
char *rb_string_value_ptr(volatile VALUE *ptr);
char *rb_string_value_cstr(volatile VALUE *ptr);
VALUE rb_string_value(volatile VALUE *ptr);

#define RSTRING_PTR(str) rb_rstring_ptr(str)
#define RSTRING_LEN(str) rb_rstring_len(str)
#define RSTRING_END(str) (RSTRING_PTR(str) + RSTRING_LEN(str))
#define RSTRING_LENINT(str) ((int)RSTRING_LEN(str))
#define RSTRING_GETMEM(str, ptrvar, lenvar) \
    ((ptrvar) = RSTRING_PTR(str), (lenvar) = RSTRING_LEN(str))
#define StringValue(v) rb_string_value(&(v))
#define StringValuePtr(v) rb_string_value_ptr(&(v))
#define StringValueCStr(v) rb_string_value_cstr(&(v))
#define SafeStringValue(v) StringValue(v)

long rb_rarray_len(VALUE ary);
const VALUE *rb_rarray_const_ptr(VALUE ary);
VALUE rb_ary_entry(VALUE ary, long offset);

#define RARRAY_LEN(a) rb_rarray_len(a)
static inline long rb_array_len(VALUE ary) { return RARRAY_LEN(ary); }
#define RARRAY_LENINT(a) ((int)RARRAY_LEN(a))
#define RARRAY_CONST_PTR(a) rb_rarray_const_ptr(a)
#define RARRAY_AREF(a, i) rb_ary_entry((a), (i))
#define RARRAY_ASET(a, i, v) rb_ary_store((a), (i), (v))

/* String creation & manipulation */
VALUE rb_str_new(const char *ptr, long len);
VALUE rb_str_new_cstr(const char *ptr);
#define rb_str_new2 rb_str_new_cstr
VALUE rb_interned_str(const char *ptr, long len);
VALUE rb_interned_str_cstr(const char *ptr);
#define rb_str_new_literal(str) rb_str_new((str), (long)sizeof(str) - 1)
#define rb_strlen_lit(str) (sizeof(str "") - 1)
VALUE rb_usascii_str_new(const char *ptr, long len);
VALUE rb_usascii_str_new_cstr(const char *ptr);
#define rb_usascii_str_new2 rb_usascii_str_new_cstr
#define rb_usascii_str_new_lit(str) rb_usascii_str_new((str), (long)sizeof(str) - 1)
VALUE rb_utf8_str_new(const char *ptr, long len);
VALUE rb_utf8_str_new_cstr(const char *ptr);
#define rb_utf8_str_new_lit(str) rb_utf8_str_new((str), (long)sizeof(str) - 1)
/* ZRuby strings own their bytes, so a static one is a copy like any other. */
#define rb_utf8_str_new_static(str, len) rb_utf8_str_new((str), (len))
VALUE rb_filesystem_str_new_cstr(const char *ptr);

VALUE rb_str_buf_new(long capa);
VALUE rb_str_buf_new_cstr(const char *ptr);
VALUE rb_str_buf_cat(VALUE str, const char *ptr, long len);
VALUE rb_str_buf_cat2(VALUE str, const char *ptr);
VALUE rb_str_buf_cat_ascii(VALUE str, const char *ptr);
VALUE rb_str_buf_append(VALUE str, VALUE str2);
VALUE rb_str_cat(VALUE str, const char *ptr, long len);
VALUE rb_str_cat_cstr(VALUE str, const char *ptr);
#define rb_str_cat2 rb_str_cat_cstr
VALUE rb_str_append(VALUE str, VALUE str2);
VALUE rb_str_concat(VALUE str, VALUE str2);
VALUE rb_str_plus(VALUE str1, VALUE str2);
VALUE rb_str_dup(VALUE str);
VALUE rb_str_new_shared(VALUE str);
VALUE rb_str_tmp_new(long len);
VALUE rb_str_replace(VALUE str, VALUE other);
double rb_cstr_to_dbl(const char *p, int badcheck);
double rb_str_to_dbl(VALUE str, int badcheck);
VALUE rb_str_freeze(VALUE str);
VALUE rb_str_new_frozen(VALUE str);
#define rb_str_new4 rb_str_new_frozen
#define rb_str_dup_frozen rb_str_new_frozen
#define rb_str_resurrect rb_str_dup
VALUE rb_str_drop_bytes(VALUE str, long len);
VALUE rb_str_substr(VALUE str, long beg, long len);
VALUE rb_str_subseq(VALUE str, long beg, long len);
void rb_str_modify(VALUE str);
void rb_str_modify_expand(VALUE str, long expand);
VALUE rb_str_resize(VALUE str, long len);
void rb_str_set_len(VALUE str, long len);
size_t rb_str_capacity(VALUE str);
VALUE rb_str_equal(VALUE str1, VALUE str2);
int rb_str_cmp(VALUE str1, VALUE str2);
VALUE rb_str_intern(VALUE str);
VALUE rb_String(VALUE val);
VALUE rb_obj_as_string(VALUE obj);
VALUE rb_check_string_type(VALUE val);
VALUE rb_convert_type(VALUE val, int type, const char *tname, const char *method);
VALUE rb_check_convert_type(VALUE val, int type, const char *tname, const char *method);
VALUE rb_sprintf(const char *format, ...);
VALUE rb_vsprintf(const char *format, va_list ap);
VALUE rb_str_catf(VALUE str, const char *format, ...);
void rb_str_locktmp(VALUE str);
void rb_str_unlocktmp(VALUE str);

/* Array creation and manipulation */
VALUE rb_ary_new(void);
VALUE rb_ary_new_capa(long capa);
#define rb_ary_new2 rb_ary_new_capa
VALUE rb_ary_new_from_args(long n, ...);
#define rb_ary_new3 rb_ary_new_from_args
VALUE rb_assoc_new(VALUE car, VALUE cdr);
VALUE rb_obj_dup(VALUE obj);
VALUE rb_obj_clone(VALUE obj);
void rb_obj_call_init(VALUE obj, int argc, const VALUE *argv);
VALUE rb_singleton_class(VALUE obj);
VALUE rb_class_superclass(VALUE klass);
VALUE rb_path2class(const char *path);
VALUE rb_path_to_class(VALUE path);
VALUE rb_require(const char *fname);
VALUE rb_aref(VALUE obj, VALUE key);
VALUE rb_iv_get(VALUE obj, const char *name);
VALUE rb_iv_set(VALUE obj, const char *name, VALUE val);
void rb_attr(VALUE klass, ID id, int read, int write, int ex);
VALUE rb_f_notimplement(int argc, const VALUE *argv, VALUE obj);
int rb_during_gc(void);
int rb_long2int(long val);
void rb_out_of_int(SIGNED_VALUE num);
VALUE rb_syserr_new(int n, const char *mesg);
VALUE rb_ary_new_from_values(long n, const VALUE *elts);
#define rb_ary_new4 rb_ary_new_from_values
VALUE rb_ary_push(VALUE ary, VALUE item);
VALUE rb_ary_pop(VALUE ary);
VALUE rb_ary_shift(VALUE ary);
VALUE rb_ary_unshift(VALUE ary, VALUE item);
void rb_ary_store(VALUE ary, long idx, VALUE val);
VALUE rb_ary_dup(VALUE ary);
VALUE rb_ary_join(VALUE ary, VALUE sep);
VALUE rb_ary_clear(VALUE ary);
VALUE rb_Array(VALUE val);
VALUE rb_check_array_type(VALUE val);

/* Hash creation and manipulation */
VALUE rb_hash_new(void);
VALUE rb_hash_new_capa(long capa);
VALUE rb_hash_dup(VALUE hash);
VALUE rb_hash_aref(VALUE hash, VALUE key);
VALUE rb_hash_aset(VALUE hash, VALUE key, VALUE val);
void rb_hash_bulk_insert(long argc, const VALUE *argv, VALUE hash);
typedef VALUE rb_hash_update_func(VALUE newkey, VALUE oldval, VALUE newval);
VALUE rb_hash_update_by(VALUE hash1, VALUE hash2, rb_hash_update_func *func);
VALUE rb_hash_delete(VALUE hash, VALUE key);
VALUE rb_hash_lookup(VALUE hash, VALUE key);
VALUE rb_hash_lookup2(VALUE hash, VALUE key, VALUE def);
size_t rb_hash_size_num(VALUE hash);
#define RHASH_SIZE(h) rb_hash_size_num(h)
VALUE rb_hash_set_ifnone(VALUE hash, VALUE ifnone);
#define RHASH_SET_IFNONE(h, v) rb_hash_set_ifnone((h), (v))
enum st_retval {
    ST_CONTINUE,
    ST_STOP,
    ST_DELETE,
    ST_CHECK
};
void rb_hash_foreach(VALUE hash, int (*func)(VALUE, VALUE, VALUE), VALUE farg);

/* Class, Module, Method, and Constant definitions */
typedef VALUE (*rb_alloc_func_t)(VALUE klass);
void rb_define_alloc_func(VALUE klass, rb_alloc_func_t func);
void rb_undef_alloc_func(VALUE klass);

VALUE rb_define_class(const char *name, VALUE super);
VALUE rb_define_class_under(VALUE outer, const char *name, VALUE super);
VALUE rb_define_class_id_under(VALUE outer, ID id, VALUE super);
VALUE rb_define_module(const char *name);
VALUE rb_define_module_under(VALUE outer, const char *name);
VALUE rb_define_module_id_under(VALUE outer, ID id);
void rb_include_module(VALUE klass, VALUE module);
void rb_prepend_module(VALUE klass, VALUE module);
void rb_extend_object(VALUE obj, VALUE module);

void rb_define_method(VALUE klass, const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_method_id(VALUE klass, ID name, VALUE (*func)(ANYARGS), int argc);
void rb_define_private_method(VALUE klass, const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_protected_method(VALUE klass, const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_singleton_method(VALUE obj, const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_module_function(VALUE module, const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_global_function(const char *name, VALUE (*func)(ANYARGS), int argc);
void rb_define_alias(VALUE klass, const char *new_name, const char *old_name);
void rb_alias(VALUE klass, ID new_name, ID old_name);
void rb_undef_method(VALUE klass, const char *name);
void rb_undef(VALUE klass, ID id);
void rb_define_attr(VALUE klass, const char *name, int read, int write);

void rb_define_const(VALUE klass, const char *name, VALUE val);
void rb_define_global_const(const char *name, VALUE val);
VALUE rb_const_get(VALUE klass, ID id);
VALUE rb_const_get_at(VALUE klass, ID id);
void rb_const_set(VALUE klass, ID id, VALUE val);
int rb_const_defined(VALUE klass, ID id);
int rb_const_defined_at(VALUE klass, ID id);

/* Argument & keyword scanning */
#define RB_NO_KEYWORDS          0x00
#define RB_PASS_KEYWORDS        0x01
#define RB_PASS_EMPTY_KEYWORDS  0x02
#define RB_PASS_CALLED_KEYWORDS 0x03
#define RB_SCAN_ARGS_PASS_CALLED_KEYWORDS 0
#define RB_SCAN_ARGS_KEYWORDS 1
#define RB_SCAN_ARGS_LAST_HASH_KEYWORDS 3

int rb_scan_args(int argc, const VALUE *argv, const char *fmt, ...);
int rb_scan_args_kw(int kw_splat, int argc, const VALUE *argv, const char *fmt, ...);
int rb_get_kwargs(VALUE keyword_hash, const ID *table, int required, int optional, VALUE *values);
int rb_keyword_given_p(void);
void rb_error_arity(int argc, int min, int max);
int rb_check_arity(int argc, int min, int max);
#define UNLIMITED_ARGUMENTS (-1)

/* Method dispatch & Control flow */
ID rb_intern(const char *name);
ID rb_intern2(const char *name, long len);
ID rb_intern_str(VALUE str);
#define rb_intern_const(str) rb_intern2((str), (long)strlen(str))
const char *rb_id2name(ID id);
VALUE rb_id2str(ID id);
VALUE rb_sym2str(VALUE sym);
ID rb_sym2id(VALUE sym);
VALUE rb_id2sym(ID id);
#define ID2SYM(x) rb_id2sym(x)
#define SYM2ID(x) rb_sym2id(x)
VALUE rb_str2inum(VALUE str, int base);
VALUE rb_cstr2inum(const char *str, int base);

VALUE rb_funcall(VALUE recv, ID mid, int n, ...);
VALUE rb_funcallv(VALUE recv, ID mid, int argc, const VALUE *argv);
VALUE rb_apply(VALUE recv, ID mid, VALUE args);
VALUE rb_funcallv_kw(VALUE recv, ID mid, int argc, const VALUE *argv, int kw_splat);
#define rb_funcall2 rb_funcallv
#define rb_funcall3 rb_funcallv

#define RB_BLOCK_CALL_FUNC_ARGLIST(yielded_arg, callback_arg) \
    VALUE yielded_arg, VALUE callback_arg, int argc, const VALUE *argv, VALUE blockarg
typedef VALUE (*rb_block_call_func_t)(VALUE yielded_arg, VALUE callback_arg, int argc, const VALUE *argv, VALUE blockarg);
typedef VALUE rb_block_call_func(VALUE yielded_arg, VALUE callback_arg, int argc, const VALUE *argv, VALUE blockarg);
VALUE rb_catch(const char *tag, rb_block_call_func_t func, VALUE data);
VALUE rb_catch_obj(VALUE tag, rb_block_call_func_t func, VALUE data);
NORETURN(void rb_throw(const char *tag, VALUE val));
NORETURN(void rb_throw_obj(VALUE tag, VALUE val));
NORETURN(void rb_iter_break(void));
NORETURN(void rb_iter_break_value(VALUE val));
VALUE rb_block_call(VALUE obj, ID mid, int argc, const VALUE *argv, rb_block_call_func_t proc, VALUE data2);

#define INTEGER_PACK_MSWORD_FIRST 0x01
#define INTEGER_PACK_LSWORD_FIRST 0x02
#define INTEGER_PACK_MSBYTE_FIRST 0x10
#define INTEGER_PACK_LSBYTE_FIRST 0x20
#define INTEGER_PACK_BIG_ENDIAN (INTEGER_PACK_MSWORD_FIRST | INTEGER_PACK_MSBYTE_FIRST)
#define INTEGER_PACK_LITTLE_ENDIAN (INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_LSBYTE_FIRST)
#define INTEGER_PACK_NATIVE_BYTE_ORDER INTEGER_PACK_LITTLE_ENDIAN
#define INTEGER_PACK_2COMP 0x80
#define INTEGER_PACK_NEGATIVE 0x100
#define HAVE_RB_INTEGER_PACK 1
size_t rb_absint_size(VALUE val, int *nlz_bits_ret);
int rb_integer_pack(VALUE val, void *words, size_t numwords, size_t wordsize, size_t nails, int flags);
VALUE rb_cstr_to_inum(const char *str, int base, int badcheck);
VALUE rb_str_to_inum(VALUE str, int base, int badcheck);
int rb_cmpint(VALUE val, VALUE a, VALUE b);
VALUE rb_str_format(int argc, const VALUE *argv, VALUE fmt);
VALUE rb_hash(VALUE obj);
VALUE rb_ary_freeze(VALUE ary);
VALUE rb_marshal_load(VALUE port);
VALUE rb_marshal_dump(VALUE obj, VALUE port);
void rb_copy_generic_ivar(VALUE clone, VALUE obj);
ID rb_check_id(volatile VALUE *namep);
VALUE rb_ary_resize(VALUE ary, long len);
VALUE rb_const_remove(VALUE mod, ID id);
VALUE rb_str_to_interned_str(VALUE str);
st_index_t rb_memhash(const void *ptr, long len);
st_index_t rb_hash_start(st_index_t h);
st_index_t rb_hash_uint(st_index_t h, st_index_t i);
st_index_t rb_hash_uint32(st_index_t h, uint32_t i);
st_index_t rb_hash_end(st_index_t h);
VALUE rb_check_funcall(VALUE recv, ID mid, int argc, const VALUE *argv);
VALUE rb_call_super(int argc, const VALUE *argv);
VALUE rb_call_super_kw(int argc, const VALUE *argv, int kw_splat);
VALUE rb_class_new_instance(int argc, const VALUE *argv, VALUE klass);
VALUE rb_class_new_instance_kw(int argc, const VALUE *argv, VALUE klass, int kw_splat);

int rb_block_given_p(void);
VALUE rb_block_proc(void);
VALUE rb_obj_is_proc(VALUE obj);
int rb_proc_arity(VALUE proc);
VALUE rb_proc_call(VALUE proc, VALUE args);
VALUE rb_proc_call_with_block(VALUE proc, int argc, const VALUE *argv, VALUE passed_proc);
VALUE rb_obj_hide(VALUE obj);
VALUE rb_obj_reveal(VALUE obj, VALUE klass);
VALUE rb_io_write(VALUE io, VALUE str);
VALUE rb_io_flush(VALUE io);
int ruby_stack_check(void);
NORETURN(void ruby_malloc_size_overflow(size_t x, size_t y));
VALUE rb_struct_aref(VALUE st, VALUE idx);
VALUE rb_struct_aset(VALUE st, VALUE idx, VALUE val);
VALUE zruby_rstruct_get(VALUE st, long idx);
VALUE zruby_rstruct_set(VALUE st, long idx, VALUE val);
#define RSTRUCT_GET(st, idx) zruby_rstruct_get((st), (long)(idx))
#define RSTRUCT_SET(st, idx, v) zruby_rstruct_set((st), (long)(idx), (v))
VALUE rb_yield(VALUE val);
VALUE rb_yield_values(int n, ...);
VALUE rb_yield_values2(int n, const VALUE *argv);
VALUE rb_yield_splat(VALUE values);

VALUE rb_ensure(VALUE (*b_proc)(VALUE), VALUE data1, VALUE (*e_proc)(VALUE), VALUE data2);
VALUE rb_rescue(VALUE (*b_proc)(VALUE), VALUE data1, VALUE (*r_proc)(VALUE, VALUE), VALUE data2);
VALUE rb_rescue2(VALUE (*b_proc)(VALUE), VALUE data1, VALUE (*r_proc)(VALUE, VALUE), VALUE data2, ...);
VALUE rb_protect(VALUE (*proc)(VALUE), VALUE data, int *pstate);
void rb_jump_tag(int state);

typedef VALUE rb_enumerator_size_func(VALUE, VALUE, VALUE);
VALUE rb_enumeratorize_with_size(VALUE obj, VALUE meth, int argc, const VALUE *argv, rb_enumerator_size_func *size_fn);
ID rb_frame_this_func(void);

#define RETURN_SIZED_ENUMERATOR(obj, argc, argv, size_fn) do { \
    if (!rb_block_given_p()) { \
        return rb_enumeratorize_with_size((obj), ID2SYM(rb_frame_this_func()), (argc), (argv), (size_fn)); \
    } \
} while (0)
#define RETURN_ENUMERATOR(obj, argc, argv) RETURN_SIZED_ENUMERATOR((obj), (argc), (argv), 0)

/* Object & Ivar inspection */
VALUE rb_ivar_get(VALUE obj, ID id);
VALUE rb_ivar_set(VALUE obj, ID id, VALUE val);
VALUE rb_ivar_defined(VALUE obj, ID id);
VALUE rb_attr_get(VALUE obj, ID id);
VALUE rb_obj_alloc(VALUE klass);
VALUE rb_obj_class(VALUE obj);
VALUE rb_class_of(VALUE obj);
VALUE rb_ary_subseq(VALUE ary, long beg, long len);
VALUE rb_ary_includes(VALUE ary, VALUE item);
VALUE rb_hash_clear(VALUE hash);
VALUE rb_str_split(VALUE str, const char *sep);
int rb_range_values(VALUE range, VALUE *begp, VALUE *endp, int *exclp);
VALUE rb_range_beg_len(VALUE range, long *begp, long *lenp, long len, int err);
void rb_need_block(void);
NORETURN(void rb_memerror(void));
#define CONST_ID(var, str) \
    do { static ID zruby_const_id_; if (!zruby_const_id_) zruby_const_id_ = rb_intern(str); (var) = zruby_const_id_; } while (0)
#define CLASS_OF(obj) rb_class_of(obj)
#define RBASIC_CLASS(obj) rb_class_of(obj)
const char *rb_obj_classname(VALUE obj);
const char *rb_class2name(VALUE klass);
VALUE rb_obj_is_kind_of(VALUE obj, VALUE klass);
VALUE rb_obj_is_instance_of(VALUE obj, VALUE klass);
int rb_respond_to(VALUE obj, ID id);
int rb_obj_respond_to(VALUE obj, ID id, int priv);
VALUE rb_equal(VALUE obj1, VALUE obj2);
VALUE rb_inspect(VALUE obj);

/* Globals & thread-local variables */
VALUE rb_gv_get(const char *name);
VALUE rb_gv_set(const char *name, VALUE val);
VALUE rb_lastline_get(void);
void rb_lastline_set(VALUE val);
VALUE rb_backref_get(void);
void rb_backref_set(VALUE val);

extern VALUE rb_rs;
extern VALUE rb_default_rs;
extern VALUE rb_output_rs;
extern VALUE rb_output_fs;

/* Ractor compatibility stub */
static inline void rb_ext_ractor_safe(bool flag) { (void)flag; }

/* Exceptions & Diagnostics */
NORETURN(void rb_raise(VALUE exc, const char *fmt, ...));
NORETURN(void rb_exc_raise(VALUE exc));
VALUE rb_exc_new(VALUE etype, const char *ptr, long len);
VALUE rb_exc_new_cstr(VALUE etype, const char *s);
#define rb_exc_new2 rb_exc_new_cstr
VALUE rb_exc_new_str(VALUE etype, VALUE str);
#define rb_exc_new3 rb_exc_new_str

/* Numeric coercion, Rational, Bignum */
VALUE rb_num_coerce_bin(VALUE x, VALUE y, ID func);
VALUE rb_num_coerce_cmp(VALUE x, VALUE y, ID func);
VALUE rb_num_coerce_relop(VALUE x, VALUE y, ID func);
VALUE rb_to_int(VALUE val);
VALUE rb_Rational(VALUE num, VALUE den);
#define rb_Rational1(x) rb_Rational((x), INT2FIX(1))
#define rb_Rational2(x, y) rb_Rational((x), (y))
VALUE rb_rational_new(VALUE num, VALUE den);
#define rb_rational_new1(x) rb_rational_new((x), INT2FIX(1))
#define rb_rational_new2(x, y) rb_rational_new((x), (y))
VALUE rb_rational_num(VALUE rat);
VALUE rb_rational_den(VALUE rat);
VALUE rb_big_cmp(VALUE x, VALUE y);
VALUE rb_big2str(VALUE x, int base);
int rb_big_sign(VALUE x);
#define RBIGNUM_SIGN(b) rb_big_sign(b)
#define RBIGNUM_POSITIVE_P(b) (RBIGNUM_SIGN(b) != 0)
#define RBIGNUM_NEGATIVE_P(b) (RBIGNUM_SIGN(b) == 0)
double rb_float_value(VALUE v);
#define RFLOAT_VALUE(v) rb_float_value(v)
short rb_num2short(VALUE v);
unsigned short rb_num2ushort(VALUE v);
#define NUM2SHORT(v) rb_num2short(v)
#define NUM2USHORT(v) rb_num2ushort(v)
VALUE rb_class_name(VALUE klass);
VALUE rb_class_path(VALUE klass);
void rb_must_asciicompat(VALUE str);
static inline VALUE rb_special_const_p(VALUE v) { return RB_SPECIAL_CONST_P(v) ? Qtrue : Qfalse; }
NORETURN(void rb_sys_fail(const char *mesg));
NORETURN(void rb_sys_fail_str(VALUE mesg));
NORETURN(void rb_syserr_fail(int e, const char *mesg));
NORETURN(void rb_syserr_fail_str(int e, VALUE mesg));
NORETURN(void rb_notimplement(void));
NORETURN(void rb_bug(const char *fmt, ...));
NORETURN(void rb_fatal(const char *fmt, ...));
VALUE rb_ary_delete_at(VALUE ary, long pos);
VALUE rb_str_encode(VALUE str, VALUE to, int ecflags, VALUE ecopts);
void rb_warn(const char *fmt, ...);
void rb_warning(const char *fmt, ...);
VALUE rb_errinfo(void);
void rb_set_errinfo(VALUE err);
VALUE rb_thread_current(void);
void rb_thread_check_ints(void);
VALUE rb_thread_local_aref(VALUE thread, ID id);
VALUE rb_thread_local_aset(VALUE thread, ID id, VALUE val);

/* Core classes and modules */
extern VALUE rb_cBasicObject;
extern VALUE rb_cObject;
extern VALUE rb_cModule;
extern VALUE rb_cClass;
extern VALUE rb_cArray;
extern VALUE rb_cHash;
extern VALUE rb_cString;
extern VALUE rb_cSymbol;
extern VALUE rb_cInteger;
extern VALUE rb_cFloat;
extern VALUE rb_cNumeric;
extern VALUE rb_cNilClass;
extern VALUE rb_cTrueClass;
extern VALUE rb_cFalseClass;
extern VALUE rb_cProc;
extern VALUE rb_cRegexp;
extern VALUE rb_cRange;
extern VALUE rb_cStruct;
extern VALUE rb_cIO;
extern VALUE rb_cFile;
extern VALUE rb_stdin, rb_stdout, rb_stderr;
extern VALUE rb_cTime;
extern VALUE rb_cRational;
extern VALUE rb_cComplex;
extern VALUE rb_cRandom;
extern VALUE rb_cEncoding;

extern VALUE rb_mKernel;
extern VALUE rb_mComparable;
extern VALUE rb_mEnumerable;
extern VALUE rb_mErrno;
extern VALUE rb_mWaitReadable;
extern VALUE rb_mWaitWritable;
extern VALUE ruby_verbose;

/* Standard exceptions */
extern VALUE rb_eException;
extern VALUE rb_eStandardError;
extern VALUE rb_eRuntimeError;
extern VALUE rb_eTypeError;
extern VALUE rb_eArgError;
extern VALUE rb_eIndexError;
extern VALUE rb_eKeyError;
extern VALUE rb_eRangeError;
extern VALUE rb_eFloatDomainError;
extern VALUE rb_eNameError;
extern VALUE rb_eNoMethodError;
extern VALUE rb_eNotImpError;
extern VALUE rb_eFrozenError;
extern VALUE rb_eZeroDivError;
extern VALUE rb_eIOError;
extern VALUE rb_eEOFError;
extern VALUE rb_eSystemCallError;
extern VALUE rb_eEncodingError;
extern VALUE rb_eEncCompatError;
extern VALUE rb_eNoMemError;
extern VALUE rb_eSysStackError;

#ifdef __cplusplus
}
#endif

#endif /* ZRUBY_RUBY_H */
