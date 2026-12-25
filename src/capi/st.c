/* CRuby's st tables (ruby/st.h) for C extensions. Entries sit in an array in
 * insertion order, which is the order st_foreach walks; `bins` is an
 * open-addressed index into it. A deleted entry stays in place, marked, until the
 * next rebuild, so a bin pointing at it keeps later probes going. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "include/ruby/st.h"

struct st_table_entry {
    st_index_t hash;
    st_data_t key;
    st_data_t record;
    int deleted;
};

#define ST_EMPTY_BIN ((st_index_t)0)
#define ST_MIN_CAPA 8

static int st_strcmp_cb(st_data_t a, st_data_t b) { return strcmp((const char *)a, (const char *)b); }

static st_index_t st_strhash(st_data_t arg) {
    /* FNV-1a */
    const unsigned char *s = (const unsigned char *)arg;
    st_index_t h = (st_index_t)0xcbf29ce484222325ULL;
    while (*s) { h ^= *s++; h *= (st_index_t)0x100000001b3ULL; }
    return h;
}

static int st_strcasecmp_cb(st_data_t a, st_data_t b) {
    return st_locale_insensitive_strcasecmp((const char *)a, (const char *)b);
}

static st_index_t st_strcasehash(st_data_t arg) {
    const unsigned char *s = (const unsigned char *)arg;
    st_index_t h = (st_index_t)0xcbf29ce484222325ULL;
    while (*s) {
        unsigned char c = *s++;
        if ('A' <= c && c <= 'Z') c |= 0x20;
        h ^= c;
        h *= (st_index_t)0x100000001b3ULL;
    }
    return h;
}

int st_numcmp(st_data_t x, st_data_t y) { return x != y; }

st_index_t st_numhash(st_data_t n) {
    uint64_t x = (uint64_t)n;
    x ^= x >> 33; x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return (st_index_t)x;
}

static const struct st_hash_type st_hashtype_num = { st_numcmp, st_numhash };
static const struct st_hash_type st_hashtype_str = { st_strcmp_cb, st_strhash };
static const struct st_hash_type st_hashtype_strcase = { st_strcasecmp_cb, st_strcasehash };

static st_index_t st_pow2_at_least(st_index_t n) {
    st_index_t c = ST_MIN_CAPA;
    while (c < n) c <<= 1;
    return c;
}

static void *st_xcalloc(size_t n, size_t size) {
    void *p = calloc(n ? n : 1, size);
    if (!p) abort();
    return p;
}

/* Bins hold entry index + 1, so zero means empty. While an st_foreach walks the
 * table, deleted entries keep their place so the walk's index stays valid. */
static void st_rebuild(st_table *tab, st_index_t want) {
    int keep = tab->iter_lev > 0;
    if (keep && want < tab->entries_bound + 1) want = tab->entries_bound + 1;
    st_index_t capa = st_pow2_at_least(want);
    st_table_entry *entries = st_xcalloc(capa, sizeof(st_table_entry));
    st_index_t bins_capa = capa * 2;
    st_index_t *bins = st_xcalloc(bins_capa, sizeof(st_index_t));
    st_index_t n = 0;
    st_index_t live = 0;
    for (st_index_t i = 0; i < tab->entries_bound; i++) {
        st_table_entry *e = &tab->entries[i];
        if (e->deleted && !keep) continue;
        entries[n] = *e;
        if (!e->deleted) {
            st_index_t b = e->hash & (bins_capa - 1);
            while (bins[b] != ST_EMPTY_BIN) b = (b + 1) & (bins_capa - 1);
            bins[b] = n + 1;
            live++;
        }
        n++;
    }
    free(tab->entries);
    free(tab->bins);
    tab->entries = entries;
    tab->entries_capa = capa;
    tab->entries_bound = n;
    tab->num_entries = live;
    tab->bins = bins;
    tab->bins_capa = bins_capa;
}

st_table *st_init_table_with_size(const struct st_hash_type *type, st_index_t size) {
    st_table *tab = st_xcalloc(1, sizeof(st_table));
    tab->type = type;
    st_rebuild(tab, size);
    return tab;
}

st_table *st_init_table(const struct st_hash_type *type) { return st_init_table_with_size(type, 0); }
st_table *st_init_numtable(void) { return st_init_table(&st_hashtype_num); }
st_table *st_init_numtable_with_size(st_index_t size) { return st_init_table_with_size(&st_hashtype_num, size); }
st_table *st_init_strtable(void) { return st_init_table(&st_hashtype_str); }
st_table *st_init_strtable_with_size(st_index_t size) { return st_init_table_with_size(&st_hashtype_str, size); }
st_table *st_init_strcasetable(void) { return st_init_table(&st_hashtype_strcase); }
st_table *st_init_strcasetable_with_size(st_index_t size) { return st_init_table_with_size(&st_hashtype_strcase, size); }

void st_free_table(st_table *tab) {
    if (!tab) return;
    free(tab->entries);
    free(tab->bins);
    free(tab);
}

void st_clear(st_table *tab) {
    tab->entries_bound = 0;
    tab->num_entries = 0;
    memset(tab->bins, 0, tab->bins_capa * sizeof(st_index_t));
}

size_t st_memsize(const st_table *tab) {
    return sizeof(st_table) + tab->entries_capa * sizeof(st_table_entry) + tab->bins_capa * sizeof(st_index_t);
}

st_table *st_copy(st_table *old_tab) {
    st_table *tab = st_init_table_with_size(old_tab->type, old_tab->num_entries);
    for (st_index_t i = 0; i < old_tab->entries_bound; i++) {
        st_table_entry *e = &old_tab->entries[i];
        if (!e->deleted) st_add_direct(tab, e->key, e->record);
    }
    return tab;
}

static st_index_t st_hash_of(st_table *tab, st_data_t key) { return tab->type->hash(key); }

static int st_keys_equal(st_table *tab, st_table_entry *e, st_index_t hash, st_data_t key) {
    if (e->deleted || e->hash != hash) return 0;
    return e->key == key || tab->type->compare(key, e->key) == 0;
}

/* The entry holding `key`, or NULL. */
static st_table_entry *st_find(st_table *tab, st_index_t hash, st_data_t key) {
    st_index_t mask = tab->bins_capa - 1;
    for (st_index_t b = hash & mask;; b = (b + 1) & mask) {
        st_index_t slot = tab->bins[b];
        if (slot == ST_EMPTY_BIN) return NULL;
        st_table_entry *e = &tab->entries[slot - 1];
        if (st_keys_equal(tab, e, hash, key)) return e;
    }
}

static void st_append(st_table *tab, st_index_t hash, st_data_t key, st_data_t value) {
    if (tab->entries_bound == tab->entries_capa) st_rebuild(tab, (tab->num_entries + 1) * 2);
    st_index_t i = tab->entries_bound++;
    tab->entries[i] = (st_table_entry){ hash, key, value, 0 };
    st_index_t mask = tab->bins_capa - 1;
    st_index_t b = hash & mask;
    while (tab->bins[b] != ST_EMPTY_BIN) b = (b + 1) & mask;
    tab->bins[b] = i + 1;
    tab->num_entries++;
}

int st_insert(st_table *tab, st_data_t key, st_data_t value) {
    st_index_t hash = st_hash_of(tab, key);
    st_table_entry *e = st_find(tab, hash, key);
    if (e) {
        e->record = value;
        return 1;
    }
    st_append(tab, hash, key, value);
    return 0;
}

void st_add_direct(st_table *tab, st_data_t key, st_data_t value) { st_append(tab, st_hash_of(tab, key), key, value); }

int st_lookup(st_table *tab, st_data_t key, st_data_t *value) {
    st_table_entry *e = st_find(tab, st_hash_of(tab, key), key);
    if (!e) return 0;
    if (value) *value = e->record;
    return 1;
}

int st_get_key(st_table *tab, st_data_t key, st_data_t *result) {
    st_table_entry *e = st_find(tab, st_hash_of(tab, key), key);
    if (!e) return 0;
    if (result) *result = e->key;
    return 1;
}

int st_delete(st_table *tab, st_data_t *key, st_data_t *value) {
    st_table_entry *e = st_find(tab, st_hash_of(tab, *key), *key);
    if (!e) {
        if (value) *value = 0;
        return 0;
    }
    *key = e->key;
    if (value) *value = e->record;
    e->deleted = 1;
    tab->num_entries--;
    return 1;
}

int st_update(st_table *tab, st_data_t key, st_update_callback_func *func, st_data_t arg) {
    st_index_t hash = st_hash_of(tab, key);
    st_table_entry *e = st_find(tab, hash, key);
    int existing = e != NULL;
    st_data_t k = existing ? e->key : key;
    st_data_t v = existing ? e->record : 0;
    int ret = func(&k, &v, arg, existing);
    switch (ret) {
      case ST_CONTINUE:
        if (existing) {
            e->key = k;
            e->record = v;
        } else {
            st_append(tab, st_hash_of(tab, k), k, v);
        }
        break;
      case ST_DELETE:
        if (existing) {
            e->deleted = 1;
            tab->num_entries--;
        }
        break;
    }
    return existing;
}

struct st_walk {
    st_table *tab;
    st_foreach_callback_func *func;
    st_data_t arg;
};

static VALUE st_walk_entries(VALUE data) {
    struct st_walk *w = (struct st_walk *)data;
    st_table *tab = w->tab;
    for (st_index_t i = 0; i < tab->entries_bound; i++) {
        if (tab->entries[i].deleted) continue;
        st_data_t key = tab->entries[i].key;
        st_data_t record = tab->entries[i].record;
        int ret = w->func(key, record, w->arg);
        switch (ret) {
          case ST_STOP:
            return Qnil;
          case ST_DELETE:
            if (i < tab->entries_bound && !tab->entries[i].deleted && tab->entries[i].key == key) {
                tab->entries[i].deleted = 1;
                tab->num_entries--;
            }
            break;
          case ST_CHECK:
          case ST_CONTINUE:
          default:
            break;
        }
    }
    return Qnil;
}

/* Walks entries in insertion order. The callback may insert and delete: while a
 * walk is on, a rebuild keeps entries in place (`iter_lev`). The walk runs under
 * rb_protect, so a callback that raises still ends it before the raise goes on. */
int st_foreach(st_table *tab, st_foreach_callback_func *func, st_data_t arg) {
    struct st_walk w = { tab, func, arg };
    int state = 0;
    tab->iter_lev++;
    rb_protect(st_walk_entries, (VALUE)&w, &state);
    tab->iter_lev--;
    if (state) rb_jump_tag(state);
    return 0;
}

/* st_foreach is already safe against the callback inserting and deleting. */
void st_foreach_safe(st_table *tab, st_foreach_callback_func *func, st_data_t arg) { st_foreach(tab, func, arg); }

int st_locale_insensitive_strcasecmp(const char *s1, const char *s2) {
    for (;; s1++, s2++) {
        int c1 = (unsigned char)*s1, c2 = (unsigned char)*s2;
        if ('A' <= c1 && c1 <= 'Z') c1 |= 0x20;
        if ('A' <= c2 && c2 <= 'Z') c2 |= 0x20;
        if (c1 != c2) return c1 < c2 ? -1 : 1;
        if (!c1) return 0;
    }
}

int st_locale_insensitive_strncasecmp(const char *s1, const char *s2, size_t n) {
    for (size_t i = 0; i < n; i++, s1++, s2++) {
        int c1 = (unsigned char)*s1, c2 = (unsigned char)*s2;
        if ('A' <= c1 && c1 <= 'Z') c1 |= 0x20;
        if ('A' <= c2 && c2 <= 'Z') c2 |= 0x20;
        if (c1 != c2) return c1 < c2 ? -1 : 1;
        if (!c1) return 0;
    }
    return 0;
}
