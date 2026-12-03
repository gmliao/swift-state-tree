// Tests/CAllocationCounter/AllocationCounter.c
//
// See CAllocationCounter.h. Counted: every call to malloc, calloc, realloc, memalign,
// aligned_alloc and posix_memalign made through the dynamic symbol (the Swift runtime's
// `swift_slowAlloc`, Foundation, dispatch). Not counted: free, and allocations glibc makes
// through its own internal entry points (for example inside `strdup` or `reallocarray`).

#include "CAllocationCounter.h"

#if defined(__linux__) && defined(__GLIBC__)

#include <errno.h>
#include <stddef.h>

// glibc's allocator under its exported internal names: forwarding to them, not through
// `dlsym(RTLD_NEXT, ...)`, needs no bootstrap allocation.
extern void *__libc_malloc(size_t size);
extern void *__libc_calloc(size_t count, size_t size);
extern void *__libc_realloc(void *pointer, size_t size);
extern void *__libc_memalign(size_t alignment, size_t size);

#include <execinfo.h>
#include <stdlib.h>
#include <unistd.h>

// Initial-exec TLS: reading it never allocates, so the hooks can run on any thread at any time.
static __thread int armed __attribute__((tls_model("initial-exec")));
static __thread int tracing __attribute__((tls_model("initial-exec")));
static __thread int64_t count __attribute__((tls_model("initial-exec")));

/// With ALLOCATION_COUNTER_TRACE set, each counted allocation writes its backtrace to stderr
/// (`backtrace_symbols_fd` doesn't allocate), to name the allocations behind a budget. The
/// thread is disarmed meanwhile: `backtrace`'s first call loads libgcc_s, which allocates.
static void trace_allocation(void) {
    armed = 0;
    void *frames[48];
    int depth = backtrace(frames, 48);
    static const char header[] = "allocation-counter: counted allocation\n";
    (void)!write(2, header, sizeof header - 1);
    backtrace_symbols_fd(frames, depth, 2);
    armed = 1;
}

static inline void note_allocation(void) {
    if (armed) {
        count += 1;
        if (tracing) trace_allocation();
    }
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
    return __libc_memalign(alignment, size);
}

void *aligned_alloc(size_t alignment, size_t size) {
    note_allocation();
    return __libc_memalign(alignment, size);
}

int posix_memalign(void **out, size_t alignment, size_t size) {
    note_allocation();
    if (alignment % sizeof(void *) != 0 || (alignment & (alignment - 1)) != 0) return EINVAL;
    void *pointer = __libc_memalign(alignment, size);
    if (pointer == NULL) return ENOMEM;
    *out = pointer;
    return 0;
}

int allocation_counter_is_available(void) { return 1; }

void allocation_counter_arm(void) {
    // getenv doesn't allocate.
    tracing = getenv("ALLOCATION_COUNTER_TRACE") != NULL;
    count = 0;
    armed = 1;
}

int64_t allocation_counter_disarm(void) {
    armed = 0;
    return count;
}

#else

int allocation_counter_is_available(void) { return 0; }
void allocation_counter_arm(void) {}
int64_t allocation_counter_disarm(void) { return -1; }

#endif
