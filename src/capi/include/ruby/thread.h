#ifndef RUBY_THREAD_H
#define RUBY_THREAD_H 1

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*rb_unblock_function_t)(void *);
#define RUBY_UBF_IO ((rb_unblock_function_t)(-1))
#define RUBY_UBF_PROCESS ((rb_unblock_function_t)(-1))

void *rb_thread_call_without_gvl(void *(*func)(void *), void *data1, rb_unblock_function_t ubf, void *data2);
void *rb_thread_call_with_gvl(void *(*func)(void *), void *data1);
void rb_thread_check_ints(void);

#ifdef __cplusplus
}
#endif

#endif /* RUBY_THREAD_H */
