#ifndef ZRUBY_RUBY_VM_H
#define ZRUBY_RUBY_VM_H 1

#include "../ruby.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rb_vm_struct ruby_vm_t;

/* Runs `func` once the VM is gone, after every Ruby-level at_exit. */
void ruby_vm_at_exit(void (*func)(ruby_vm_t *));

#ifdef __cplusplus
}
#endif

#endif /* ZRUBY_RUBY_VM_H */
