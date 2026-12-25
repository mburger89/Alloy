#ifndef CHOSTSUPPORT_H
#define CHOSTSUPPORT_H

/// Linux-only helpers the Swift code cannot reach itself. Every function exists on every platform (a stub where the
/// feature does not apply), so no caller needs a platform conditional of its own.

/// Asks the allocator to hand its free memory back to the kernel now (mimalloc's `mi_collect(true)`). Returns 1 when it
/// did, 0 when this process has no mimalloc (the glibc test build, macOS).
int alloy_allocator_collect(void);

/// Sets mimalloc's options so a session's memory is not kept: no eager commit of arenas or segments, and an immediate
/// purge delay. Runs once, from a constructor, before the first allocation (the first arena is made then); calling it later
/// only changes the arenas made after. Returns 0 when it applied them, 1 when this
/// process has no mimalloc, and a negative value when the linked mimalloc is not the version the option numbers were
/// checked against (-1) or its option defaults read back wrong (-2); nothing is changed then.
int alloy_allocator_tune(void);

/// `alloy_allocator_tune`'s result from the constructor that runs it before `main` (so before mimalloc's first arena exists),
/// or ALLOY_TUNING_NOT_RUN when that constructor did not run.
#define ALLOY_TUNING_NOT_RUN (-3)
int alloy_allocator_tuning_result(void);

/// `pidfd_open(2)`: a descriptor that becomes readable when the child `pid` exits. -1 with errno set when the kernel has
/// none (before Linux 5.3) or on a platform without pidfds.
int alloy_pidfd_open(int pid);

#endif
