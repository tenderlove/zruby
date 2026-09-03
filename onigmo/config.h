/* Hand-written stand-in for the `configure`-generated config.h that upstream
   Onigmo and CRuby both supply. Only regint.h reads it. */
#ifndef ONIGMO_CONFIG_H
#define ONIGMO_CONFIG_H

#define SIZEOF_INT        4
#define SIZEOF_LONG       8
#define SIZEOF_LONG_LONG  8

#define HAVE_STDINT_H     1
#define HAVE_INTTYPES_H   1
#define HAVE_ALLOCA_H     1
#define HAVE_UNISTD_H     1
#define HAVE_SYS_TYPES_H  1
#define HAVE_SYS_TIME_H   1
#define HAVE_SYS_TIMES_H  1

#endif
