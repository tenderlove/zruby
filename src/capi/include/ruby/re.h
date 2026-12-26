#ifndef ZRUBY_RUBY_RE_H
#define ZRUBY_RUBY_RE_H 1

#include "../ruby.h"

#ifdef __cplusplus
extern "C" {
#endif

VALUE rb_reg_new_str(VALUE src, int opts);
VALUE rb_reg_new(const char *src, long len, int opts);
VALUE rb_reg_match(VALUE re, VALUE str);
VALUE rb_reg_nth_match(int nth, VALUE match);
void rb_match_busy(VALUE match);

#ifndef ONIG_OPTION_IGNORECASE
#define ONIG_OPTION_NONE       0U
#define ONIG_OPTION_IGNORECASE 1U
#define ONIG_OPTION_EXTEND     2U
#define ONIG_OPTION_MULTILINE  4U
#endif

#ifdef __cplusplus
}
#endif

#endif /* ZRUBY_RUBY_RE_H */
