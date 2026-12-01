[jemalloc](https://github.com/jemalloc/jemalloc) for Zig, as a `std.mem.Allocator` and, optionally, as `malloc`.

It builds jemalloc 5.4.0 from vendored sources with the Zig build system, so
there is nothing to install and cross-compiling works. `build.zig` does what
jemalloc's configure script would, for Linux (glibc and musl), macOS,
FreeBSD, NetBSD and Windows (MinGW).

## Installation

Requires Zig 0.17, and 0.17.1 for replacing malloc.

```sh
zig fetch --save "git+https://github.com/lalinsky/jemalloc.zig"
```

```zig
const jemalloc = b.dependency("jemalloc", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("jemalloc", jemalloc.module("jemalloc"));
```

## Usage

```zig
const jemalloc = @import("jemalloc");

const gpa = jemalloc.allocator;
const buf = try gpa.alloc(u8, 4096);
defer gpa.free(buf);
```

`allocator` allocates from jemalloc's automatic arenas, through the calling
thread's cache, and works from any thread.

- `resize` succeeds in place up to the size jemalloc actually handed out,
  which is the request rounded up to its size class (`usableSize` tells),
  and for large blocks also when the pages after the block are free.
- `remap` shrinks with `rallocx`, which moves a block to a smaller size
  class. It grows only in place: moving would be allocate, copy and free
  anyway, and the caller knows how much of the old memory is in use and
  needs copying. `ArrayList` copies only its items.

### Arenas

```zig
const arena = try jemalloc.Arena.init();
defer arena.deinit();
const a = arena.allocator();
```

An `Arena` is a jemalloc arena of its own (`arenas.create`), and `deinit`
destroys it with everything still in it. It is for allocations that die
together, like `std.heap.ArenaAllocator`, but:

- blocks can be freed and resized one at a time, and the memory is reused;
- it is thread-safe: any thread can allocate from it and free into it;
- its memory is separate from other arenas', so throwing it away does not
  leave long-lived data fragmented.

`reset` frees every block and keeps the arena for reuse.

Arena allocations bypass the thread caches, since `reset` and `deinit` could
not reach blocks cached there, so each one takes the arena's lock. Free an
arena's blocks only through its own allocator.

### Configuration

jemalloc reads its options when it starts, from the `JE_MALLOC_CONF`
environment variable, or `MALLOC_CONF` when it replaces malloc:

```sh
JE_MALLOC_CONF=background_thread:true,dirty_decay_ms:5000 ./myprogram
```

The options are listed under TUNING and `opt.*` in jemalloc's
[manual](https://jemalloc.net/jemalloc.3.html). By default jemalloc returns
freed memory to the OS gradually over 10 seconds (`dirty_decay_ms`), but
only while the program allocates or frees; with `background_thread:true`, a
thread of its own does it, so an idle program shrinks too.

Much of it can also be read and changed while the program runs, by the
names in the manual's MALLCTL NAMESPACE:

```zig
try jemalloc.set("background_thread", true);
const narenas = try jemalloc.get(c_uint, "arenas.narenas");
const old = try jemalloc.exchange(isize, "arenas.dirty_decay_ms", 1000);
```

The value type is the one the manual gives: `bool`, `unsigned` (`c_uint`),
`size_t` (`usize`), `ssize_t` (`isize`), `uint64_t` (`u64`) or `const char *`
(`[*:0]const u8`). `run` calls the names that act rather than hold a value,
like `"thread.tcache.flush"`. A `Mib` looks a name up once, for reading it
often or for many arenas or size classes:

```zig
var mib = try jemalloc.Mib.init("stats.arenas.0.pactive");
for (0..try jemalloc.get(c_uint, "arenas.narenas")) |i| {
    mib.setIndex(2, i);
    pages += try mib.get(usize);
}
```

### Statistics

```zig
const s = jemalloc.stats();
// s.allocated: bytes in live blocks
// s.resident: bytes jemalloc has touched and not returned to the OS
// s.active, s.metadata, s.mapped, s.retained
```

`stats` refreshes jemalloc's snapshot (`epoch`) and reads its main gauges.
The rest of `stats.*` can be read with `get` after `refreshStats`.
`threadAllocated` and `threadDeallocated` count the calling thread's bytes,
exactly and cheaply.

`printStats` writes jemalloc's full report, as text or, with `"J"`, as JSON:

```zig
try jemalloc.printStats(writer, "");
```

### The rest

`purge` returns all free memory to the OS now, and `decay` what is past the
decay time. `flushThreadCache` empties the calling thread's cache.
`usableSize`, `goodSize` (`nallocx`) and `version` are as named. The whole C
API is in `jemalloc.c`.

## Replacing malloc

```zig
const jemalloc = b.dependency("jemalloc", .{
    .target = target,
    .optimize = optimize,
    .override = true,
});
exe.root_module.addImport("jemalloc", jemalloc.module("jemalloc"));
```

With `.override = true`, jemalloc is built without its `je_` prefix and
defines `malloc`, `free`, `calloc`, `realloc`, `posix_memalign`,
`aligned_alloc` and the rest, and the program gets those instead of libc's.
That covers C code linked into it, libc's own allocations, and
`std.heap.c_allocator`. Nothing has to call the Zig API; importing the
module is enough.

- Linux and the BSDs: jemalloc's definitions take precedence over libc's,
  whether it is linked statically (musl) or dynamically (glibc), and on
  glibc it also takes over `__libc_malloc` and the rest, as upstream does.
- macOS: jemalloc becomes the default malloc zone, which libSystem's malloc
  and free go through.
- Zig 0.17.0: not supported, and the build stops with an error. With musl
  and optimizations on, it sends Zig code's malloc and free calls to the
  libc Zig bundles, not to jemalloc.
- Windows: not supported, and the build stops with an error. Zig links the C
  runtime as a DLL, which would keep allocating from its own heap.

## Options

| Option | Default | |
|---|---|---|
| `override` | `false` | Replace malloc, as above. |
| `debug` | `false` | jemalloc's assertions and debug checks (`--enable-debug`). |
| `safety-checks` | `false` | jemalloc's cheap checks for double frees and sized deallocation mismatches (`--enable-opt-safety-checks`). |
| `lg-page` | per target | Base 2 log of the largest page size the program will run with. jemalloc refuses to start on a system with larger pages. As upstream: 16 on aarch64 Linux and 64-bit PowerPC, 14 on Apple silicon, 12 elsewhere. On aarch64 Linux systems with 4 KiB pages, 12 uses less memory. |

jemalloc itself is always built optimized, even in Debug builds, unless
`debug` is on: there is nothing in it to step through when debugging your
own code. Heap profiling (`--enable-prof`) is not built in.

## License

MIT for this wrapper. jemalloc is under its own
[BSD-style license](vendor/jemalloc/COPYING), copyright Jason Evans,
Facebook and Mozilla.
