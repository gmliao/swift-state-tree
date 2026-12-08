// Tests/CAllocationCounter/include/CAllocationCounter.h
//
// A per-thread allocation counter for allocation budget tests. On Linux (glibc) the target
// defines malloc, calloc, realloc, memalign, aligned_alloc and posix_memalign, which forward to
// glibc's `__libc_*` entry points; the test runner executable that links this target uses them
// in place of libc's for the whole process. A call counts only while the calling thread is
// armed, so other threads' allocations (dispatch, the test library) never count.
//
// Elsewhere the counter is unavailable: `allocation_counter_is_available` returns 0. The budget
// tests require it on Linux release builds and are disabled everywhere else.

#ifndef C_ALLOCATION_COUNTER_H
#define C_ALLOCATION_COUNTER_H

#include <stdint.h>

/// 1 when the allocation functions are replaced (Linux with glibc), else 0.
int allocation_counter_is_available(void);

/// Starts counting on the calling thread, from zero, and returns 0. Returns -1 and changes
/// nothing when the thread is already armed (a pair that never closed), or when the counter is
/// unavailable. With the environment variable ALLOCATION_COUNTER_TRACE set to anything but ""
/// or "0", each counted allocation also writes its backtrace to stderr (fd 2; under `swift test`
/// it arrives on `swift test`'s stdout).
int allocation_counter_arm(void);

/// Stops counting on the calling thread and returns the allocations made on it since its
/// `allocation_counter_arm`. Returns -1 when the thread isn't armed (a disarm on another thread
/// than its arm, or a second disarm), or when the counter is unavailable.
int64_t allocation_counter_disarm(void);

#endif
