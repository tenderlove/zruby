#ifndef RUBY_IO_H
#define RUBY_IO_H 1

#include "../ruby.h"
#include "encoding.h"
#include <stdio.h>
#include <fcntl.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FMODE_READABLE             0x00000001
#define FMODE_WRITABLE             0x00000002
#define FMODE_READWRITE            (FMODE_READABLE|FMODE_WRITABLE)
#define FMODE_BINMODE              0x00000004
#define FMODE_SYNC                 0x00000008
#define FMODE_TTY                  0x00000010
#define FMODE_DUPLEX               0x00000020
#define FMODE_APPEND               0x00000040
#define FMODE_CREATE               0x00000080
#define FMODE_NOREVLOOKUP          0x00000100
#define FMODE_TRUNC                0x00000800
#define FMODE_TEXTMODE             0x00001000
#define FMODE_SETENC_BY_BOM        0x00100000

typedef struct rb_io_enc_t {
    rb_encoding *enc;
    rb_encoding *enc2;
    int ecflags;
    VALUE ecopts;
} rb_io_enc_t;

typedef struct rb_io_t {
    VALUE self;
    int fd;
    int mode;
    rb_io_enc_t encs;
} rb_io_t;

#define RB_IO_OPEN 1

void rb_io_extract_modeenc(VALUE *vmode_p, VALUE *vperm_p, VALUE opthash, int *oflags_p, int *fmode_p, rb_io_enc_t *convconfig_p);
int rb_io_modestr_fmode(const char *modestr);
int rb_io_modestr_oflags(const char *modestr);
int rb_io_oflags_fmode(int oflags);
size_t rb_io_memsize(const rb_io_t *fptr);
void rb_eof_error(void);
#define rb_io_taint_check(io) ((void)0)

rb_io_t *zruby_io_get_open_file(VALUE io);
#define GetOpenFile(obj, fptr) ((fptr) = zruby_io_get_open_file(obj))
int rb_io_descriptor(VALUE io);
VALUE rb_io_path(VALUE io);
VALUE rb_io_closed_p(VALUE io);
VALUE rb_io_open_descriptor(VALUE klass, int descriptor, int fmode, VALUE path, VALUE timeout, void *encoding);
VALUE rb_io_get_write_io(VALUE io);
VALUE rb_io_getbyte(VALUE io);
VALUE rb_io_flush(VALUE io);
int rb_io_read_pending(rb_io_t *fptr);
VALUE rb_io_close(VALUE io);
VALUE rb_io_gets(VALUE io);
int rb_cloexec_open(const char *pathname, int flags, mode_t mode);
void rb_update_max_fd(int fd);

#define RB_WAITFD_IN  0x001
#define RB_WAITFD_PRI 0x002
#define RB_WAITFD_OUT 0x004
struct timeval;
int rb_wait_for_single_fd(int fd, int events, struct timeval *tv);
void rb_io_check_readable(rb_io_t *fptr);
void rb_io_check_writable(rb_io_t *fptr);
void rb_io_set_nonblock(rb_io_t *fptr);

VALUE rb_io_write(VALUE io, VALUE str);
VALUE rb_io_addstr(VALUE io, VALUE str);
VALUE rb_io_print(int argc, const VALUE *argv, VALUE out);
VALUE rb_io_printf(int argc, const VALUE *argv, VALUE out);
VALUE rb_io_puts(int argc, const VALUE *argv, VALUE out);

#ifdef __cplusplus
}
#endif

#endif /* RUBY_IO_H */
