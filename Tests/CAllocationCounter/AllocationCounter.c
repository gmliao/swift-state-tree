// Tests/CAllocationCounter/AllocationCounter.c
//
// See CAllocationCounter.h. Counted: every call to malloc, calloc, realloc, memalign,
// aligned_alloc and posix_memalign made through the dynamic symbol (the Swift runtime's
// `swift_slowAlloc`, Foundation, dispatch), on an armed thread, whatever its arguments: a
// refused call and `realloc(p, 0)` count too. Not counted: free, valloc, pvalloc, and
// allocations glibc makes through its own internal entry points (inside `strdup` or
// `reallocarray`, for example).
//
// The wrappers check their arguments as glibc 2.39 (the pinned image's) does, so a caller sees
// the same result as without them.

#include "CAllocationCounter.h"

#if defined(__linux__) && defined(__GLIBC__)

#include <errno.h>
#include <execinfo.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// glibc's allocator under its exported internal names: forwarding to them, not through
// `dlsym(RTLD_NEXT, ...)`, needs no bootstrap allocation.
extern void *__libc_malloc(size_t size);
extern void *__libc_calloc(size_t count, size_t size);
extern void *__libc_realloc(void *pointer, size_t size);
extern void *__libc_memalign(size_t alignment, size_t size);

// Initial-exec TLS: reading it never allocates, so the hooks can run on any thread at any time.
// `paired` is set from arm to disarm; `counting` is cleared while a trace is written.
static __thread int paired __attribute__((tls_model("initial-exec")));
static __thread int counting __attribute__((tls_model("initial-exec")));
static __thread int tracing __attribute__((tls_model("initial-exec")));
static __thread int64_t count __attribute__((tls_model("initial-exec")));

/// With ALLOCATION_COUNTER_TRACE set (and not "0"), each counted allocation writes its
/// backtrace to stderr (fd 2, which `swift test` forwards on its stdout;
/// `backtrace_symbols_fd` doesn't allocate), to name the allocations
/// behind a budget. Counting stops meanwhile: `backtrace`'s first call loads libgcc_s, which
/// allocates. The caller's errno is kept.
static void trace_allocation(void) {
    int saved_errno = errno;
    counting = 0;
    void *frames[48];
    int depth = backtrace(frames, 48);
    static const char header[] = "allocation-counter: counted allocation\n";
    (void)!write(2, header, sizeof header - 1);
    backtrace_symbols_fd(frames, depth, 2);
    counting = 1;
    errno = saved_errno;
}

static inline void note_allocation(void) {
    if (counting) {
        count += 1;
        if (tracing) trace_allocation();
    }
}

static inline int is_power_of_two(size_t value) {
    return value != 0 && (value & (value - 1)) == 0;
}

void *malloc(size_t size) {
    note_allocation();
    return __libc_malloc(size);
}

void *calloc(size_t count_, size_t size) {
    note_allocation();
    return __libc_calloc(count_, size);
}

void *realloc(void *pointer, size_t size) {
    note_allocation();
    return __libc_realloc(pointer, size);
}

void *memalign(size_t alignment, size_t size) {
    note_allocation();
    // glibc's memalign rounds a non-power-of-two alignment up; `__libc_memalign` is that one.
    return __libc_memalign(alignment, size);
}

void *aligned_alloc(size_t alignment, size_t size) {
    note_allocation();
    // glibc 2.38 and later refuse an alignment that isn't a power of two (EINVAL, NULL).
    if (!is_power_of_two(alignment)) {
        errno = EINVAL;
        return NULL;
    }
    return __libc_memalign(alignment, size);
}

int posix_memalign(void **out, size_t alignment, size_t size) {
    note_allocation();
    // glibc: EINVAL, `*out` untouched, unless the alignment is a power of two and a multiple of
    // sizeof(void *) (0 is neither); ENOMEM, `*out` untouched, when the allocation fails. errno
    // isn't part of the result: it is kept.
    if (alignment % sizeof(void *) != 0 || !is_power_of_two(alignment)) return EINVAL;
    int saved_errno = errno;
    void *pointer = __libc_memalign(alignment, size);
    errno = saved_errno;
    if (pointer == NULL) return ENOMEM;
    *out = pointer;
    return 0;
}

int allocation_counter_is_available(void) { return 1; }

int allocation_counter_arm(void) {
    if (paired) return -1;
    // getenv doesn't allocate.
    const char *trace = getenv("ALLOCATION_COUNTER_TRACE");
    tracing = trace != NULL && trace[0] != '\0' && strcmp(trace, "0") != 0;
    count = 0;
    paired = 1;
    counting = 1;
    return 0;
}

int64_t allocation_counter_disarm(void) {
    if (!paired) return -1;
    counting = 0;
    paired = 0;
    return count;
}

#else

int allocation_counter_is_available(void) { return 0; }
int allocation_counter_arm(void) { return -1; }
int64_t allocation_counter_disarm(void) { return -1; }

#endif
