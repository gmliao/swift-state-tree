// Probe P8 of Notes/plans/2026-12-05-concrete-keeper-actor.md (#1097 rev 1, extended in rev 2). Not part of the build.
//
// Run (Linux, perf; malloc counter as an LD_PRELOAD shim):
//   swiftc -O 2026-12-05-concrete-keeper-actor-p8.swift -o /tmp/cow
//   clang -O2 -shared -fPIC mcount.c -o /tmp/mcount.so -ldl   # mcount.c below
//   per shape and entry kind (handler | dirty): X(N) - X(0) over N = 20000, X = instructions:u
//   (perf stat -x, -e instructions:u /tmp/cow <shape> <N> <kind>) or mallocs
//   (LD_PRELOAD=/tmp/mcount.so /tmp/cow <shape> <N> <kind>, the count printed at exit).
//   Shapes: M (concrete state, typed handler: the floor); copy (var s = any as! S; mutate;
//   any = s); open (the existential opened in place); move (moved out behind a placeholder and
//   back); class (a final class box); keep (copy with a second reference held: the control);
//   tM/tcopy/topen/tmove (the same with a throwing handler, as the keeper's are); splitcopy and
//   splitconsume (rev 2: a throwing prepare on the state as a let, then a non-throwing apply that
//   copies, or consumes, the value out and back); read (a cast to a let and
//   three reads).
//
//   Builds: -O and -Onone; -DBOXED_STATE adds four Ints, past the existential's inline buffer.
//
// mcount.c:
//   // LD_PRELOAD shim: counts malloc/calloc/realloc calls and prints the count at exit.
//   #define _GNU_SOURCE
//   #include <dlfcn.h>
//   #include <stdio.h>
//   #include <stdlib.h>
//   static unsigned long count;
//   static void *(*real_malloc)(size_t), *(*real_calloc)(size_t, size_t), *(*real_realloc)(void *, size_t);
//   static char boot[4096]; static size_t boot_used;
//   static void report(void) __attribute__((destructor));
//   static void report(void) { fprintf(stderr, "mallocs=%lu\n", count); }
//   void *malloc(size_t n) { if (!real_malloc) real_malloc = dlsym(RTLD_NEXT, "malloc"); count++; return real_malloc(n); }
//   void *calloc(size_t a, size_t b) {
//       if (!real_calloc) { if (boot_used + a * b > sizeof boot) return NULL; void *p = boot + boot_used; boot_used += (a * b + 15) & ~15; real_calloc = dlsym(RTLD_NEXT, "calloc"); return p; }
//       count++; return real_calloc(a, b);
//   }
//   void *realloc(void *p, size_t n) { if (!real_realloc) real_realloc = dlsym(RTLD_NEXT, "realloc"); count++; return real_realloc(p, n); }
//
// The program (see the shapes above).
import Foundation

protocol ProbeState { init() }

struct BigState: ProbeState {
    var items: [Int] = Array(0 ..< 10_000)
    var dirty: Set<Int> = Set(0 ..< 64)
    var hp = 100
    #if BOXED_STATE
    // Past the existential's 3-word inline buffer: the value lives in a heap box.
    var mp = 50, x = 0, y = 0, z = 0
    #endif
    init() {}
}

struct Placeholder: ProbeState { init() {} }

extension ProbeState {
    /// Runs `body` on self in place as `T` (which must be Self). Called on `inout any ProbeState`,
    /// Swift opens the existential in place (SE-0352), so no copy is made.
    @inline(__always)
    mutating func withConcrete<T: ProbeState, R>(as type: T.Type, _ body: (inout T) -> R) -> R {
        precondition(Self.self == T.self)
        return withUnsafeMutablePointer(to: &self) { $0.withMemoryRebound(to: T.self, capacity: 1) { body(&$0.pointee) } }
    }
}

typealias Entry = (inout any ProbeState, Int) -> Int

@inline(never) func copyEntry<S: ProbeState>(_ h: @escaping (inout S, Int) -> Int) -> Entry {
    { any, x in var s = any as! S; let r = h(&s, x); any = s; return r }
}
@inline(never) func openEntry<S: ProbeState>(_ h: @escaping (inout S, Int) -> Int) -> Entry {
    { any, x in any.withConcrete(as: S.self) { h(&$0, x) } }
}
@inline(never) func moveEntry<S: ProbeState>(_ h: @escaping (inout S, Int) -> Int) -> Entry {
    { any, x in
        var taken: any ProbeState = Placeholder()
        swap(&taken, &any)
        var s = taken as! S
        taken = Placeholder()            // drop the box's reference before the mutation
        let r = h(&s, x)
        any = s
        return r
    }
}
/// Shape "keep": as copy, with a second reference held across the mutation: the control that
/// shows the counters catch a full copy.
@inline(never) func keepEntry<S: ProbeState>(_ h: @escaping (inout S, Int) -> Int) -> Entry {
    { any, x in let keep = any; var s = any as! S; let r = h(&s, x); any = s; withExtendedLifetime(keep) {}; return r }
}
/// The keeper's storage shape: the model is a field of a class-held core, the entries sit in a
/// table, and a step reaches the state through both.
struct Model { var state: any ProbeState; var steps = 0 }
final class Core {
    var machine: Model
    let table: [Entry]
    init(_ m: Model, _ t: [Entry]) { machine = m; table = t }
    @inline(never) func step(_ which: Int, _ x: Int) -> Int {
        machine.steps &+= 1
        return table[which](&machine.state, x)
    }
}
// Throwing entries: the keeper's handlers are `(inout State, Any, LandContext) throws -> …`.
struct ProbeError: Error {}
typealias TEntry = (inout any ProbeState, Int) throws -> Int
@inline(never) func tcopyEntry<S: ProbeState>(_ h: @escaping (inout S, Int) throws -> Int) -> TEntry {
    { any, x in var s = any as! S; let r = try h(&s, x); any = s; return r }
}
@inline(never) func topenEntry<S: ProbeState>(_ h: @escaping (inout S, Int) throws -> Int) -> TEntry {
    { any, x in try any.withConcreteThrowing(as: S.self) { try h(&$0, x) } }
}
@inline(never) func tmoveEntry<S: ProbeState>(_ h: @escaping (inout S, Int) throws -> Int) -> TEntry {
    { any, x in
        var taken: any ProbeState = Placeholder()
        swap(&taken, &any)
        var s = taken as! S
        taken = Placeholder()
        defer { any = s }               // moved back on every exit, as an in-place mutation would leave it
        return try h(&s, x)
    }
}
extension ProbeState {
    @inline(__always)
    mutating func withConcreteThrowing<T: ProbeState, R>(as type: T.Type, _ body: (inout T) throws -> R) rethrows -> R {
        precondition(Self.self == T.self)
        return try withUnsafeMutablePointer(to: &self) { try $0.withMemoryRebound(to: T.self, capacity: 1) { try body(&$0.pointee) } }
    }
}
final class TCore {
    var machine: Model
    let table: [TEntry]
    init(_ m: Model, _ t: [TEntry]) { machine = m; table = t }
    @inline(never) func step(_ which: Int, _ x: Int) -> Int {
        machine.steps &+= 1
        do { return try table[which](&machine.state, x) } catch { return -1 }
    }
}
// The split entry (rev 2): a throwing prepare on a read-only view (the payload check and
// `validate`, the state as a `let`), then a non-throwing apply. The plan crosses as `Any`.
struct SplitEntry {
    let prepare: (any ProbeState, Int) throws -> Any
    let apply: (inout any ProbeState, Int, Any) -> Int
}
@inline(never) func splitCopyEntry<S: ProbeState>(
    _ validate: @escaping (S, Int) throws -> Int, _ apply: @escaping (inout S, Int, Int) -> Int
) -> SplitEntry {
    SplitEntry(
        prepare: { any, x in try validate(any as! S, x) },
        apply: { any, x, plan in var s = any as! S; let r = apply(&s, x, plan as! Int); any = s; return r }
    )
}
@inline(never) func splitConsumeEntry<S: ProbeState>(
    _ validate: @escaping (S, Int) throws -> Int, _ apply: @escaping (inout S, Int, Int) -> Int
) -> SplitEntry {
    SplitEntry(
        prepare: { any, x in try validate(any as! S, x) },
        apply: { any, x, plan in var s = (consume any) as! S; let r = apply(&s, x, plan as! Int); any = s; return r }
    )
}
final class SCore {
    var machine: Model
    let table: [SplitEntry]
    init(_ m: Model, _ t: [SplitEntry]) { machine = m; table = t }
    @inline(never) func step(_ which: Int, _ x: Int) -> Int {
        machine.steps &+= 1
        let e = table[which]
        let plan: Any
        do { plan = try e.prepare(machine.state, x) } catch { return -1 }
        return e.apply(&machine.state, x, plan)
    }
}
final class Box<S> { var s: S; init(_ s: S) { self.s = s } }
@inline(never) func classEntry<S: ProbeState>(_ h: @escaping (inout S, Int) -> Int) -> (AnyObject, Int) -> Int {
    { obj, x in h(&unsafeDowncast(obj, to: Box<S>.self).s, x) }
}

let handler: (inout BigState, Int) -> Int = { s, x in
    s.items.append(x); s.items.removeFirst(); s.hp &+= 1; return s.hp
}
let clearDirty: (inout BigState, Int) -> Int = { s, x in s.dirty.insert(x & 63); s.dirty.remove((x + 1) & 63); return s.dirty.count }

let args = CommandLine.arguments
let shape = args[1], n = Int(args[2])!, which = args.count > 3 ? args[3] : "handler"
let h = which == "dirty" ? clearDirty : handler
var sum = 0
switch shape {
case "M":
    var state = BigState()
    for i in 0 ..< n { sum &+= h(&state, i) }
case "copy", "open", "move", "keep":
    let e: Entry = shape == "copy" ? copyEntry(h) : shape == "open" ? openEntry(h) : shape == "move" ? moveEntry(h) : keepEntry(h)
    let core = Core(Model(state: BigState()), [e])
    for i in 0 ..< n { sum &+= core.step(0, i) }
case "class":
    let e = classEntry(h); let box = Box(BigState())
    for i in 0 ..< n { sum &+= e(box, i) }
case "read":
    // A read entry on the erased state: cast to a let, read three fields.
    let state: any ProbeState = BigState()
    let read: (any ProbeState) -> Int = { any in let s = any as! BigState; return s.items[0] &+ s.hp &+ s.dirty.count }
    for i in 0 ..< n { sum &+= read(state) &+ i }
case "tM":
    let th: (inout BigState, Int) throws -> Int = { s, x in if x < 0 { throw ProbeError() }; return h(&s, x) }
    var state = BigState()
    for i in 0 ..< n { sum &+= (try? th(&state, i)) ?? -1 }
case "tcopy", "topen", "tmove":
    let th: (inout BigState, Int) throws -> Int = { s, x in if x < 0 { throw ProbeError() }; return h(&s, x) }
    let e: TEntry = shape == "tcopy" ? tcopyEntry(th) : shape == "topen" ? topenEntry(th) : tmoveEntry(th)
    let core = TCore(Model(state: BigState()), [e])
    for i in 0 ..< n { sum &+= core.step(0, i) }
case "splitcopy", "splitconsume":
    let validate: (BigState, Int) throws -> Int = { s, x in if s.hp < -1_000_000_000 { throw ProbeError() }; return s.items.count &+ x }
    let apply: (inout BigState, Int, Int) -> Int = { s, x, plan in h(&s, x) &+ plan }
    let e = shape == "splitcopy" ? splitCopyEntry(validate, apply) : splitConsumeEntry(validate, apply)
    let core = SCore(Model(state: BigState()), [e])
    for i in 0 ..< n { sum &+= core.step(0, i) }
default: fatalError("shape")
}
print("shape=\(shape) which=\(which) n=\(n) sum=\(sum)")
