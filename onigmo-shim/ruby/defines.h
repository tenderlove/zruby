#ifndef RUBY_DEFINES_H
#define RUBY_DEFINES_H

#include "ruby/config.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifndef RUBY_SYMBOL_EXPORT_BEGIN
# define RUBY_SYMBOL_EXPORT_BEGIN
# define RUBY_SYMBOL_EXPORT_END
#endif

#ifndef RB_GNUC_EXTENSION
# ifdef __GNUC__
#  define RB_GNUC_EXTENSION __extension__
#  define RB_GNUC_EXTENSION_BLOCK(x) __extension__ ({ x; })
# else
#  define RB_GNUC_EXTENSION
#  define RB_GNUC_EXTENSION_BLOCK(x) (x)
# endif
#endif

#ifndef UNREACHABLE_RETURN
# define UNREACHABLE_RETURN(x) return (x)
#endif

#ifndef RUBY_EXTERN
# define RUBY_EXTERN extern
#endif

#ifndef RUBY_FUNC_EXPORTED
# define RUBY_FUNC_EXPORTED
#endif

#ifndef ISALNUM
# define ISALNUM(c) ((unsigned)((c) - '0') <= 9 || (unsigned)(((c) | 0x20) - 'a') <= 25)
#endif

#endif
