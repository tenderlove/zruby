#ifndef RUBY_ST_H
#define RUBY_ST_H

#include <stddef.h>
#include <stdint.h>

typedef uintptr_t st_data_t;
typedef size_t st_index_t;

typedef struct st_table {
    st_index_t num_entries;
    void *impl;
} st_table;

struct st_hash_type {
    int (*compare)(st_data_t, st_data_t);
    st_index_t (*hash)(st_data_t);
};

enum st_retval {
    ST_CONTINUE,
    ST_STOP,
    ST_DELETE,
    ST_CHECK,
    ST_REPLACE
};

st_table *st_init_table_with_size(const struct st_hash_type *type, st_index_t size);
int st_lookup(st_table *table, st_data_t key, st_data_t *value);
int st_insert(st_table *table, st_data_t key, st_data_t value);
int st_foreach(st_table *table, int (*func)(st_data_t, st_data_t, st_data_t), st_data_t arg);
void st_free_table(st_table *table);

#endif
