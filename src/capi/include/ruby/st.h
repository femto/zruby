#ifndef ZRUBY_RUBY_ST_H
#define ZRUBY_RUBY_ST_H
#include "../ruby.h"

#ifdef __cplusplus
extern "C" {
#endif

/* CRuby's st hash tables: insertion-ordered, keyed through an `st_hash_type`.
 * Only `num_entries` is meant to be read directly; the rest is private. */
typedef struct st_table st_table;

struct st_hash_type {
    int (*compare)(st_data_t, st_data_t);
    st_index_t (*hash)(st_data_t);
};

typedef struct st_table_entry st_table_entry;

struct st_table {
    const struct st_hash_type *type;
    st_index_t num_entries;
    st_index_t entries_bound;
    st_index_t entries_capa;
    st_table_entry *entries;
    st_index_t bins_capa;
    st_index_t *bins;
    unsigned int iter_lev;
};

/* `enum st_retval` is in ruby.h, for rb_hash_foreach. */

typedef int st_foreach_callback_func(st_data_t key, st_data_t val, st_data_t arg);
typedef int st_update_callback_func(st_data_t *key, st_data_t *value, st_data_t arg, int existing);

st_table *st_init_table(const struct st_hash_type *type);
st_table *st_init_table_with_size(const struct st_hash_type *type, st_index_t size);
st_table *st_init_numtable(void);
st_table *st_init_numtable_with_size(st_index_t size);
st_table *st_init_strtable(void);
st_table *st_init_strtable_with_size(st_index_t size);
st_table *st_init_strcasetable(void);
st_table *st_init_strcasetable_with_size(st_index_t size);
void st_free_table(st_table *tab);
void st_clear(st_table *tab);
size_t st_memsize(const st_table *tab);
st_table *st_copy(st_table *old_tab);

int st_insert(st_table *tab, st_data_t key, st_data_t value);
void st_add_direct(st_table *tab, st_data_t key, st_data_t value);
int st_lookup(st_table *tab, st_data_t key, st_data_t *value);
int st_get_key(st_table *tab, st_data_t key, st_data_t *result);
int st_delete(st_table *tab, st_data_t *key, st_data_t *value);
int st_update(st_table *tab, st_data_t key, st_update_callback_func *func, st_data_t arg);
int st_foreach(st_table *tab, st_foreach_callback_func *func, st_data_t arg);
void st_foreach_safe(st_table *tab, st_foreach_callback_func *func, st_data_t arg);
#define st_is_member(table, key) st_lookup((table), (key), (st_data_t *)0)

int st_numcmp(st_data_t x, st_data_t y);
st_index_t st_numhash(st_data_t n);
int st_locale_insensitive_strcasecmp(const char *s1, const char *s2);
int st_locale_insensitive_strncasecmp(const char *s1, const char *s2, size_t n);
#define st_strcasecmp st_locale_insensitive_strcasecmp
#define st_strncasecmp st_locale_insensitive_strncasecmp
#define STRCASECMP(s1, s2) (st_locale_insensitive_strcasecmp((s1), (s2)))
#define STRNCASECMP(s1, s2, n) (st_locale_insensitive_strncasecmp((s1), (s2), (n)))

#ifdef __cplusplus
}
#endif

#endif /* ZRUBY_RUBY_ST_H */
