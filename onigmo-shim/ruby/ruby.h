#ifndef RUBY_RUBY_H
#define RUBY_RUBY_H

#include "ruby/defines.h"

#ifdef ONIG_ESCAPE_REGEX_T_COLLISION
struct re_pattern_buffer;
typedef struct re_pattern_buffer regex_t;
#endif

void rb_warn(const char *fmt, ...);
void rb_compile_warn(const char *file, int line, const char *fmt, ...);
void rb_thread_check_ints(void);

#endif
