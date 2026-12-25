#include "CHostSupport.h"

#include <errno.h>
#include <stdlib.h>

#if defined(__linux__)

#include <sys/syscall.h>
#include <unistd.h>

// mimalloc is linked into the static musl SDK only. The glibc test build and the macOS build have neither the header nor
// the library, so the calls below are weak and null-checked: the same source links everywhere (no #if on the target).
#if __has_include(<mimalloc.h>)
#include <mimalloc.h>
// The option numbers below are the enum of the header this was written against (2.2.4). A different mimalloc in the SDK
// fails the build here until somebody checks the numbers again.
_Static_assert(MI_MALLOC_VERSION == 224, "mimalloc changed: re-check the option numbers used by alloy_allocator_tune");
extern __typeof__(mi_collect) mi_collect __attribute__((weak));
extern __typeof__(mi_option_set) mi_option_set __attribute__((weak));
extern __typeof__(mi_option_get) mi_option_get __attribute__((weak));
extern __typeof__(mi_version) mi_version __attribute__((weak));
#define ALLOY_HAVE_MIMALLOC_HEADER 1
#endif

int alloy_allocator_collect(void) {
#ifdef ALLOY_HAVE_MIMALLOC_HEADER
    if (mi_collect == NULL) return 0;
    mi_collect(1);
    return 1;
#else
    return 0;
#endif
}

int alloy_allocator_tune(void) {
#ifdef ALLOY_HAVE_MIMALLOC_HEADER
    if (mi_option_set == NULL || mi_option_get == NULL || mi_version == NULL) return 1;
    // The library actually linked must be the version of the header (the options are numbers).
    if (mi_version() != MI_MALLOC_VERSION) return -1;
    // Read back defaults the option numbers must map to (unless the environment overrides them): a wrong number would
    // show up as a wrong default instead of silently changing another option.
    if (getenv("MIMALLOC_PURGE_DELAY") == NULL && mi_option_get(mi_option_purge_delay) != 10) return -2;
    if (getenv("MIMALLOC_ARENA_EAGER_COMMIT") == NULL && mi_option_get(mi_option_arena_eager_commit) != 2) return -2;
    if (getenv("MIMALLOC_EAGER_COMMIT") == NULL && mi_option_get(mi_option_eager_commit) != 1) return -2;
    mi_option_set(mi_option_arena_eager_commit, 0);
    mi_option_set(mi_option_eager_commit, 0);
    mi_option_set(mi_option_purge_delay, 0);
    return 0;
#else
    return 1;
#endif
}

// Runs before every other constructor (priorities below 101 are reserved; mimalloc's own has none, so it runs later) and so
// before mimalloc has reserved its first arena: the eager-commit options are read when an arena is created, and that first
// arena is made before `main`. `main.swift` reads the outcome.
static int tuning_result = ALLOY_TUNING_NOT_RUN;
__attribute__((constructor(101))) static void tune_before_first_allocation(void) { tuning_result = alloy_allocator_tune(); }
int alloy_allocator_tuning_result(void) { return tuning_result; }

int alloy_pidfd_open(int pid) {
#ifdef SYS_pidfd_open
    return (int)syscall(SYS_pidfd_open, pid, 0);
#else
    errno = ENOSYS;
    return -1;
#endif
}

#else  // not Linux

int alloy_allocator_collect(void) { return 0; }
int alloy_allocator_tune(void) { return 1; }
int alloy_allocator_tuning_result(void) { return 1; }
int alloy_pidfd_open(int pid) { (void)pid; errno = ENOSYS; return -1; }

#endif
