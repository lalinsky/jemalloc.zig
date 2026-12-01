//! [jemalloc](https://github.com/jemalloc/jemalloc) as a `std.mem.Allocator`.
//!
//! `allocator` allocates from jemalloc's automatic arenas, through the
//! calling thread's cache. `Arena` is an arena of its own, whose blocks can
//! all be thrown away at once.
//!
//! ```zig
//! const gpa = jemalloc.allocator;
//!
//! const arena = try jemalloc.Arena.init();
//! defer arena.deinit();
//! const scratch = arena.allocator();
//! ```
//!
//! jemalloc reads its options from the `JE_MALLOC_CONF` environment
//! variable (`MALLOC_CONF` with `-Doverride`) when it starts, and much of
//! it can be inspected and changed while running through `get` and `set`,
//! which take the names in jemalloc's manual under MALLCTL NAMESPACE.
//!
//! With `-Doverride=true`, `malloc` and the rest of the C allocation
//! functions are jemalloc's too, so `std.heap.c_allocator` and any C code
//! linked in use it as well.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// jemalloc's C API, translated from `jemalloc.h`. The functions have the
/// `je_` prefix, as in `je_mallctl`, except with `-Doverride`.
pub const c = @import("c");

/// Whether this build replaces `malloc` and the other C allocation functions
/// (`-Doverride`).
pub const override = build_options.override;

/// The functions of `c` this file uses, by their names without the prefix.
const je = struct {
    const prefix = if (override) "" else "je_";
    const mallocx = @field(c, prefix ++ "mallocx");
    const rallocx = @field(c, prefix ++ "rallocx");
    const xallocx = @field(c, prefix ++ "xallocx");
    const sallocx = @field(c, prefix ++ "sallocx");
    const dallocx = @field(c, prefix ++ "dallocx");
    const nallocx = @field(c, prefix ++ "nallocx");
    const mallctl = @field(c, prefix ++ "mallctl");
    const mallctlnametomib = @field(c, prefix ++ "mallctlnametomib");
    const mallctlbymib = @field(c, prefix ++ "mallctlbymib");
    const malloc_stats_print = @field(c, prefix ++ "malloc_stats_print");
};

/// Allocates from jemalloc's automatic arenas.
pub const allocator: Allocator = .{
    // The context is the mallocx flags plus one, so that it is not null.
    .ptr = @ptrFromInt(1),
    .vtable = &vtable,
};

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn ctxFlags(ctx: *anyopaque) c_int {
    return @intCast(@intFromPtr(ctx) - 1);
}

/// jemalloc aligns every block to its size class, up to 16 bytes, so only a
/// larger alignment, or one past the size, needs asking for.
fn alignFlags(len: usize, alignment: Alignment) c_int {
    const a = alignment.toByteUnits();
    if (a <= 16 and a <= len) return 0;
    return c.MALLOCX_LG_ALIGN(@backingInt(alignment));
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    // mallocx does not take 0.
    return @ptrCast(je.mallocx(@max(len, 1), ctxFlags(ctx) | alignFlags(len, alignment)));
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    // xallocx resizes in place as far as it can and says how large the
    // block is after.
    return je.xallocx(memory.ptr, @max(new_len, 1), 0, ctxFlags(ctx) | alignFlags(new_len, alignment)) >= new_len;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (new_len < memory.len) {
        return @ptrCast(je.rallocx(memory.ptr, @max(new_len, 1), ctxFlags(ctx) | alignFlags(new_len, alignment)));
    }
    // Growing past the block is left to the caller, as `remap` asks: it
    // knows how much of the memory is in use and has to be copied.
    return if (resize(ctx, memory, alignment, new_len, 0)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    // Not sdallocx: after an in-place shrink, `memory.len` can name a
    // smaller size class than the block's.
    je.dallocx(memory.ptr, ctxFlags(ctx));
}

/// An arena of its own (`arenas.create`), which `deinit` frees with
/// everything in it.
///
/// Like `std.heap.ArenaAllocator`, it is for allocations that die together,
/// but its blocks can also be freed and resized one at a time, the memory
/// they free is reused, and any thread can allocate from it and free into
/// it. Its memory is separate from the automatic arenas', so throwing it
/// away does not leave holes in long-lived data.
///
/// It bypasses the thread caches, which `reset` and `deinit` could not
/// reach, so each allocation takes the arena's lock. Free its blocks only
/// through its own allocator, which does the same.
pub const Arena = struct {
    index: c_uint,

    pub fn init() Error!Arena {
        return .{ .index = try get(c_uint, "arenas.create") };
    }

    /// Frees the arena and every block still allocated from it. The index
    /// can be handed out again by a later `init`.
    pub fn deinit(self: Arena) void {
        self.run("destroy") catch unreachable;
    }

    /// Frees every block allocated from the arena, keeping the arena.
    pub fn reset(self: Arena) void {
        self.run("reset") catch unreachable;
    }

    pub fn allocator(self: Arena) Allocator {
        const flags = c.MALLOCX_ARENA(self.index) | c.MALLOCX_TCACHE_NONE;
        return .{ .ptr = @ptrFromInt(@as(usize, @intCast(flags)) + 1), .vtable = &vtable };
    }

    /// Returns the arena's free memory to the OS now.
    pub fn purge(self: Arena) void {
        self.run("purge") catch unreachable;
    }

    /// The name of this arena's `arena.<i>.<name>` control, for `get` and
    /// `set`, such as `"dirty_decay_ms"`.
    pub fn ctlName(self: Arena, buf: []u8, name: []const u8) error{NoSpaceLeft}![:0]u8 {
        return std.fmt.bufPrintSentinel(buf, "arena.{d}.{s}", .{ self.index, name }, 0);
    }

    fn run(self: Arena, comptime name: []const u8) Error!void {
        var buf: [64]u8 = undefined;
        return jemalloc.run(self.ctlName(&buf, name) catch unreachable);
    }
};

const jemalloc = @This();

/// The size of the block `ptr` points into: at least what was asked for,
/// and what `resize` can grow it to.
pub fn usableSize(ptr: *const anyopaque) usize {
    return je.sallocx(ptr, 0);
}

/// The size jemalloc would actually hand out for a request of `size`.
/// Asking for this much instead wastes nothing.
pub fn goodSize(size: usize) usize {
    return je.nallocx(@max(size, 1), 0);
}

/// What `mallctl` fails with.
pub const Error = error{
    /// No such name, or an index past those that exist.
    NotFound,
    /// The value has the wrong size, or is out of range.
    InvalidArgument,
    /// Read-only, or not available in this build.
    PermissionDenied,
    /// Temporarily unavailable, such as when no arena index is left.
    WouldBlock,
    /// Failed for lack of memory or another resource.
    SystemResources,
    Unexpected,
};

fn check(rc: c_int) Error!void {
    if (rc == 0) return;
    const eagain: c_int = if (builtin.os.tag == .windows) 11 else @backingInt(std.c.E.AGAIN);
    // The same numbers on every platform jemalloc.zig supports.
    return switch (rc) {
        2 => error.NotFound,
        22 => error.InvalidArgument,
        1 => error.PermissionDenied,
        12, 14 => error.SystemResources,
        else => if (rc == eagain) error.WouldBlock else error.Unexpected,
    };
}

/// Reads the value of `name`, of the type jemalloc's manual gives it:
/// `bool`, `unsigned` (`c_uint`), `size_t` (`usize`), `ssize_t` (`isize`),
/// `uint64_t` (`u64`) or `const char *` (`[*:0]const u8`).
///
/// The `stats.*` values are a snapshot, which `refreshStats` updates.
pub fn get(comptime T: type, name: [:0]const u8) Error!T {
    var value: T = undefined;
    var len: usize = @sizeOf(T);
    try check(je.mallctl(name, @ptrCast(&value), &len, null, 0));
    return value;
}

/// Sets `name` to `value`, which must have the type jemalloc's manual gives
/// it, as for `get`.
pub fn set(name: [:0]const u8, value: anytype) Error!void {
    var v = value;
    try check(je.mallctl(name, null, null, @ptrCast(&v), @sizeOf(@TypeOf(v))));
}

/// Sets `name` to `value` and returns what it was.
pub fn exchange(comptime T: type, name: [:0]const u8, value: T) Error!T {
    var old: T = undefined;
    var len: usize = @sizeOf(T);
    var new = value;
    try check(je.mallctl(name, @ptrCast(&old), &len, @ptrCast(&new), @sizeOf(T)));
    return old;
}

/// Runs `name`, one of the controls that act rather than hold a value,
/// such as `"thread.tcache.flush"`.
pub fn run(name: [:0]const u8) Error!void {
    try check(je.mallctl(name, null, null, null, 0));
}

/// A name looked up once, for reading often or for many indices: the
/// `<i>` and `<j>` components in a name can be replaced with `setIndex`.
///
/// ```zig
/// var mib = try jemalloc.Mib.init("stats.arenas.0.pactive");
/// for (0..try jemalloc.get(c_uint, "arenas.narenas")) |i| {
///     mib.setIndex(2, i);
///     total += try mib.get(usize);
/// }
/// ```
pub const Mib = struct {
    buf: [max_len]usize,
    len: usize,

    const max_len = 8;

    pub fn init(name: [:0]const u8) Error!Mib {
        var mib: Mib = .{ .buf = undefined, .len = max_len };
        try check(je.mallctlnametomib(name, &mib.buf, &mib.len));
        return mib;
    }

    /// Replaces the component at `pos`, counting from 0, with `index`.
    pub fn setIndex(self: *Mib, pos: usize, index: usize) void {
        self.buf[pos] = index;
    }

    pub fn get(self: *const Mib, comptime T: type) Error!T {
        var value: T = undefined;
        var len: usize = @sizeOf(T);
        try check(je.mallctlbymib(&self.buf, self.len, @ptrCast(&value), &len, null, 0));
        return value;
    }

    pub fn set(self: *const Mib, value: anytype) Error!void {
        var v = value;
        try check(je.mallctlbymib(&self.buf, self.len, null, null, @ptrCast(&v), @sizeOf(@TypeOf(v))));
    }

    pub fn run(self: *const Mib) Error!void {
        try check(je.mallctlbymib(&self.buf, self.len, null, null, null, 0));
    }
};

/// Returns the free memory of every arena to the OS now, rather than as
/// the decay settings would.
pub fn purge() void {
    run(std.fmt.comptimePrint("arena.{d}.purge", .{c.MALLCTL_ARENAS_ALL})) catch unreachable;
}

/// Returns to the OS the free memory of every arena that has outlived the
/// decay settings, as a background thread would.
pub fn decay() void {
    run(std.fmt.comptimePrint("arena.{d}.decay", .{c.MALLCTL_ARENAS_ALL})) catch unreachable;
}

/// Moves the blocks the calling thread has cached back to their arenas.
pub fn flushThreadCache() void {
    // Fails only with the thread cache turned off, when there is nothing
    // to flush.
    run("thread.tcache.flush") catch {};
}

/// Bytes the calling thread has allocated since it started, counting
/// reallocations as both.
pub fn threadAllocated() u64 {
    return get(u64, "thread.allocated") catch unreachable;
}

/// Bytes the calling thread has freed since it started.
pub fn threadDeallocated() u64 {
    return get(u64, "thread.deallocated") catch unreachable;
}

/// Updates the snapshot the `stats.*` values are read from.
pub fn refreshStats() void {
    _ = exchange(u64, "epoch", 1) catch unreachable;
}

/// jemalloc's main gauges, in bytes. See the `stats.*` controls in
/// jemalloc's manual.
pub const Stats = struct {
    /// In blocks the program holds.
    allocated: usize,
    /// In pages with any such block in them.
    active: usize,
    /// jemalloc's own data structures.
    metadata: usize,
    /// Pages jemalloc has touched and not returned to the OS. Close to
    /// what jemalloc adds to the resident size.
    resident: usize,
    /// In extents jemalloc holds, whether in use or cached.
    mapped: usize,
    /// Address space kept for reuse but returned to the OS.
    retained: usize,
};

/// A fresh snapshot of the gauges for the whole process.
pub fn stats() Stats {
    refreshStats();
    var s: Stats = undefined;
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        @field(s, name) = get(usize, "stats." ++ name) catch unreachable;
    }
    return s;
}

/// Writes jemalloc's report on its statistics and settings, as
/// `malloc_stats_print` does. `options` are its letters, such as `"J"` for
/// JSON or `"a"` to leave out the arenas; see jemalloc's manual.
pub fn printStats(w: *std.Io.Writer, options: [:0]const u8) std.Io.Writer.Error!void {
    const Ctx = struct {
        w: *std.Io.Writer,
        err: ?std.Io.Writer.Error = null,

        fn write(opaque_ctx: ?*anyopaque, s: [*c]const u8) callconv(.c) void {
            const ctx: *@This() = @ptrCast(@alignCast(opaque_ctx));
            if (ctx.err != null) return;
            ctx.w.writeAll(std.mem.span(s)) catch |err| {
                ctx.err = err;
            };
        }
    };
    var ctx: Ctx = .{ .w = w };
    je.malloc_stats_print(Ctx.write, &ctx, options);
    if (ctx.err) |err| return err;
}

/// The version of jemalloc built in, like "5.4.0-0-g7a34f18502e7b2227...".
pub fn version() [:0]const u8 {
    return std.mem.span(get([*:0]const u8, "version") catch unreachable);
}

test {
    _ = @import("test.zig");
}
