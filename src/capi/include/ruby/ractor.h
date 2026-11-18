#ifndef RUBY_RACTOR_H
#define RUBY_RACTOR_H 1

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rb_ractor_local_storage_type {
    void (*mark)(void *ptr);
    void (*free)(void *ptr);
} rb_ractor_local_storage_type;

typedef unsigned int rb_ractor_local_key_t;

rb_ractor_local_key_t rb_ractor_local_storage_ptr_newkey(const struct rb_ractor_local_storage_type *type);
void *rb_ractor_local_storage_ptr(rb_ractor_local_key_t key);
void rb_ractor_local_storage_ptr_set(rb_ractor_local_key_t key, void *ptr);

#ifdef __cplusplus
}
#endif

#endif /* RUBY_RACTOR_H */
