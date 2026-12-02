#ifndef PION_TEST_ALLOC_HOOKS_H
#define PION_TEST_ALLOC_HOOKS_H

#include <stddef.h>

void *pion_test_hook_malloc(size_t sz);
void *pion_test_hook_calloc(size_t n, size_t sz);
void *pion_test_hook_realloc(void *ptr, size_t sz);
void  pion_test_hook_free(void *ptr);

#endif /* PION_TEST_ALLOC_HOOKS_H */
