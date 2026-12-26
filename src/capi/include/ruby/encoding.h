#ifndef RUBY_ENCODING_H
#define RUBY_ENCODING_H 1

#include "../ruby.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rb_encoding rb_encoding;

typedef enum {
    RUBY_ENC_CODERANGE_UNKNOWN = 0,
    RUBY_ENC_CODERANGE_7BIT    = 1,
    RUBY_ENC_CODERANGE_VALID   = 2,
    RUBY_ENC_CODERANGE_BROKEN  = 3
} ruby_coderange_type;

#define ENC_CODERANGE_UNKNOWN RUBY_ENC_CODERANGE_UNKNOWN
#define ENC_CODERANGE_7BIT    RUBY_ENC_CODERANGE_7BIT
#define ENC_CODERANGE_VALID   RUBY_ENC_CODERANGE_VALID
#define ENC_CODERANGE_BROKEN  RUBY_ENC_CODERANGE_BROKEN

int rb_enc_coderange(VALUE obj);
void rb_enc_coderange_set(VALUE obj, int cr);
void rb_enc_coderange_clear(VALUE obj);

#define ENC_CODERANGE(obj) rb_enc_coderange(obj)
#define RB_ENC_CODERANGE(obj) rb_enc_coderange(obj)
#define ENC_CODERANGE_SET(obj, cr) rb_enc_coderange_set((obj), (cr))
#define ENC_CODERANGE_CLEAR(obj) rb_enc_coderange_clear(obj)
#define RUBY_ENC_CODERANGE_CLEAN_P(cr) ((cr) == ENC_CODERANGE_7BIT || (cr) == ENC_CODERANGE_VALID)
#define ENC_CODERANGE_CLEAN_P(cr) RUBY_ENC_CODERANGE_CLEAN_P(cr)

rb_encoding *rb_enc_get(VALUE obj);
rb_encoding *rb_enc_from_index(int idx);
int rb_enc_to_index(const rb_encoding *enc);
ID rb_intern3(const char *name, long len, rb_encoding *enc);
int rb_enc_find_index(const char *name);
rb_encoding *rb_enc_find(const char *name);
VALUE rb_enc_from_encoding(const rb_encoding *enc);
rb_encoding *rb_to_encoding(VALUE enc);
rb_encoding *rb_find_encoding(VALUE enc);
int rb_to_encoding_index(VALUE enc);

VALUE rb_enc_associate(VALUE obj, const rb_encoding *enc);
VALUE rb_enc_associate_index(VALUE obj, int idx);
void rb_enc_copy(VALUE dst, VALUE src);
rb_encoding *rb_enc_check(VALUE str1, VALUE str2);
rb_encoding *rb_enc_compatible(VALUE str1, VALUE str2);

rb_encoding *rb_ascii8bit_encoding(void);
int rb_ascii8bit_encindex(void);
rb_encoding *rb_utf8_encoding(void);
int rb_utf8_encindex(void);
rb_encoding *rb_usascii_encoding(void);
int rb_usascii_encindex(void);
rb_encoding *rb_locale_encoding(void);
int rb_locale_encindex(void);
rb_encoding *rb_filesystem_encoding(void);
int rb_filesystem_encindex(void);
rb_encoding *rb_default_external_encoding(void);
rb_encoding *rb_default_internal_encoding(void);

const char *rb_enc_name(const rb_encoding *enc);
int rb_enc_mbminlen(const rb_encoding *enc);
int rb_enc_mbmaxlen(const rb_encoding *enc);
int rb_enc_dummy_p(const rb_encoding *enc);
int rb_enc_asciicompat(const rb_encoding *enc);
int rb_enc_str_asciicompat_p(VALUE str);

int rb_enc_mbclen(const char *p, const char *e, const rb_encoding *enc);
int rb_enc_precise_mbclen(const char *p, const char *e, const rb_encoding *enc);
#define MBCLEN_CHARFOUND_P(ret)   ((ret) > 0)
#define MBCLEN_CHARFOUND_LEN(ret) (ret)
#define MBCLEN_INVALID_P(ret)     ((ret) == -1)
#define MBCLEN_NEEDMORE_P(ret)    ((ret) < -1)
#define MBCLEN_NEEDMORE_LEN(ret)  (-(ret) - 1)

int rb_enc_codelen(int code, const rb_encoding *enc);
int rb_enc_code_to_mbclen(int code, const rb_encoding *enc);
int rb_enc_mbcput(unsigned int c, void *buf, const rb_encoding *enc);
unsigned int rb_enc_codepoint_len(const char *p, const char *e, int *len_p, const rb_encoding *enc);
char *rb_enc_prev_char(const char *s, const char *p, const char *e, const rb_encoding *enc);
char *rb_enc_left_char_head(const char *s, const char *p, const char *e, const rb_encoding *enc);
char *rb_enc_right_char_head(const char *s, const char *p, const char *e, const rb_encoding *enc);
VALUE rb_enc_uint_chr(unsigned int code, const rb_encoding *enc);

int rb_enc_str_coderange(VALUE str);
int rb_enc_str_asciionly_p(VALUE str);
VALUE rb_enc_str_new(const char *ptr, long len, const rb_encoding *enc);
VALUE rb_enc_str_new_cstr(const char *ptr, const rb_encoding *enc);
VALUE rb_enc_interned_str(const char *ptr, long len, const rb_encoding *enc);
VALUE rb_enc_interned_str_cstr(const char *ptr, const rb_encoding *enc);
VALUE rb_enc_str_buf_cat(VALUE str, const char *ptr, long len, const rb_encoding *enc);
VALUE rb_str_conv_enc(VALUE str, const rb_encoding *from, const rb_encoding *to);
VALUE rb_str_conv_enc_opts(VALUE str, const rb_encoding *from, const rb_encoding *to, int ecflags, VALUE ecopts);
VALUE rb_str_export_to_enc(VALUE str, const rb_encoding *enc);
int rb_enc_get_index(VALUE obj);
#define RB_ENCODING_GET(obj) rb_enc_get_index(obj)
#define RB_ENCODING_GET_INLINED(obj) rb_enc_get_index(obj)
#ifndef ENCODING_GET
#define ENCODING_GET(obj) rb_enc_get_index(obj)
#endif
long rb_enc_strlen(const char *p, const char *e, rb_encoding *enc);
VALUE rb_external_str_new_with_enc(const char *ptr, long len, const rb_encoding *eenc);
VALUE rb_enc_sprintf(const rb_encoding *enc, const char *format, ...);

int rb_enc_is_ascii_word(const char *s, const char *end, const rb_encoding *enc);

#define ONIGENC_MBC_ENC_LEN(enc, p, e) rb_enc_mbclen((const char *)(p), (const char *)(e), (enc))
#define ONIGENC_IS_MBC_ASCII_WORD(enc, s, end) rb_enc_is_ascii_word((const char *)(s), (const char *)(end), (enc))

#ifdef __cplusplus
}
#endif

#endif /* RUBY_ENCODING_H */
