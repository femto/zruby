#ifndef RUBY_UTIL_H
#define RUBY_UTIL_H 1

#include "ruby.h"

#ifdef __cplusplus
extern "C" {
#endif

#define DECIMAL_SIZE_OF_BITS(n) (((n) * 3010 + 9998) / 9999)
#define DECIMAL_SIZE_OF_BYTES(n) DECIMAL_SIZE_OF_BITS((n) * CHAR_BIT)
#define DECIMAL_SIZE_OF(expr) DECIMAL_SIZE_OF_BYTES(sizeof(expr))

unsigned long ruby_scan_digits(const char *str, ssize_t len, int base, size_t *retlen, int *overflow);
unsigned long ruby_scan_oct(const char *str, size_t len, size_t *consumed);
unsigned long ruby_scan_hex(const char *str, size_t len, size_t *ret);
#define scan_oct(s,l,e) ((int)ruby_scan_oct((s),(l),(e)))
#define scan_hex(s,l,e) ((int)ruby_scan_hex((s),(l),(e)))

void ruby_qsort(void *, const size_t, const size_t, int (*)(const void *, const void *, void *), void *);
void ruby_setenv(const char *key, const char *val);
void ruby_unsetenv(const char *key);
char *ruby_strdup(const char *str);
#define strdup(s) ruby_strdup(s)
char *ruby_getcwd(void);
double ruby_strtod(const char *str, char **endptr);
#define strtod(s,e) ruby_strtod((s),(e))
void ruby_each_words(const char *str, void (*func)(const char *word, int len, void *argv), void *argv);

#ifdef __cplusplus
}
#endif

#endif /* RUBY_UTIL_H */
