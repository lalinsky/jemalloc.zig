const std = @import("std");
const builtin = @import("builtin");
const jemalloc = @import("root.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

test "allocator passes std's allocator tests" {
    try std.heap.testAllocator(jemalloc.allocator);
    try std.heap.testAllocatorAligned(jemalloc.allocator);
    try std.heap.testAllocatorLargeAlignment(jemalloc.allocator);
    try std.heap.testAllocatorAlignedShrink(jemalloc.allocator);
}

test "arena passes std's allocator tests" {
    const arena = try jemalloc.Arena.init();
    defer arena.deinit();
    try std.heap.testAllocator(arena.allocator());
    try std.heap.testAllocatorAligned(arena.allocator());
    try std.heap.testAllocatorLargeAlignment(arena.allocator());
    try std.heap.testAllocatorAlignedShrink(arena.allocator());
}

test "alignment is honored for every size" {
    const gpa = jemalloc.allocator;
    inline for (.{ 1, 8, 16, 64, 4096, 1 << 16 }) |a| {
        for ([_]usize{ 1, 7, 13, 100, 1000, 5000, 100_000, 3 << 20 }) |len| {
            const mem = try gpa.alignedAlloc(u8, .fromByteUnits(a), len);
            defer gpa.free(mem);
            try testing.expect(std.mem.isAligned(@intFromPtr(mem.ptr), a));
            try testing.expect(jemalloc.usableSize(mem.ptr) >= len);
            @memset(mem, 0xaa);
        }
    }
}

test "resize stays within the block" {
    const gpa = jemalloc.allocator;
    const mem = try gpa.alloc(u8, 100);
    const usable = jemalloc.usableSize(mem.ptr);
    try testing.expect(usable >= 100);

    // Growing into the rest of the block and shrinking back keep the address.
    try testing.expect(gpa.resize(mem, usable));
    try testing.expect(gpa.resize(mem.ptr[0..usable], 10));
    // Past the block it has to move, which resize cannot do.
    try testing.expect(!gpa.resize(mem.ptr[0..10], usable + 1));
    gpa.free(mem.ptr[0..10]);
}

test "remap grows in place or leaves the copy to the caller" {
    const gpa = jemalloc.allocator;
    const mem = try gpa.alloc(u8, 100);
    const usable = jemalloc.usableSize(mem.ptr);

    const same = gpa.remap(mem, usable) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(mem.ptr, same.ptr);
    try testing.expect(gpa.remap(same, 1 << 20) == null);
    gpa.free(same);
}

test "remap moves a large block that shrinks a lot" {
    const gpa = jemalloc.allocator;
    const mem = try gpa.alloc(u8, 1 << 20);
    for (mem, 0..) |*b, i| b.* = @truncate(i);

    const small = gpa.remap(mem, 100) orelse return error.TestUnexpectedResult;
    for (small, 0..) |b, i| try testing.expectEqual(@as(u8, @truncate(i)), b);
    try testing.expect(jemalloc.usableSize(small.ptr) < 1 << 19);
    gpa.free(small);
}

test "a block shrunk in place frees" {
    const gpa = jemalloc.allocator;
    for ([_]usize{ 48, 4096, 1 << 16, 1 << 20 }) |len| {
        const mem = try gpa.alloc(u8, len);
        if (gpa.resize(mem, 8)) gpa.free(mem[0..8]) else gpa.free(mem);
    }
}

test "array list grows and shrinks" {
    const gpa = jemalloc.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (0..100_000) |i| try list.append(gpa, @intCast(i));
    list.shrinkAndFree(gpa, 10);
    for (list.items, 0..) |x, i| try testing.expectEqual(@as(u32, @intCast(i)), x);
}

fn fillList(a: Allocator, out: *anyerror![]u64) void {
    out.* = fill: {
        var list: std.ArrayList(u64) = .empty;
        errdefer list.deinit(a);
        for (0..10_000) |i| list.append(a, i) catch |err| break :fill err;
        break :fill list.toOwnedSlice(a);
    };
}

/// Fills lists on other threads and frees them on this one.
fn crossThreads(a: Allocator) !void {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = testing.io;
    var results: [4]anyerror![]u64 = undefined;
    var group: std.Io.Group = .init;
    for (&results) |*r| group.concurrent(io, fillList, .{ a, r }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    try group.await(io);
    for (results) |r| {
        const list = try r;
        try testing.expectEqual(@as(u64, 9999), list[9999]);
        a.free(list);
    }
}

test "blocks move between threads" {
    try crossThreads(jemalloc.allocator);
}

test "arena is shared between threads" {
    const arena = try jemalloc.Arena.init();
    defer arena.deinit();
    try crossThreads(arena.allocator());
}

test "arena reset and deinit free its blocks" {
    const arena = try jemalloc.Arena.init();
    const a = arena.allocator();

    // Left allocated on purpose.
    for (0..100) |_| _ = try a.alloc(u8, 1000);
    _ = try a.alloc(u8, 1 << 20);

    arena.reset();
    const again = try a.alloc(u8, 1000);
    @memset(again, 1);
    arena.purge();
    arena.deinit();

    // The index is free for the next arena.
    const next = try jemalloc.Arena.init();
    defer next.deinit();
    try testing.expectEqual(arena.index, next.index);
}

test "arena controls" {
    const arena = try jemalloc.Arena.init();
    defer arena.deinit();
    var name_buf: [64]u8 = undefined;
    const name = try arena.ctlName(&name_buf, "dirty_decay_ms");
    var expected: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "arena.{d}.dirty_decay_ms", .{arena.index}), name);
    try jemalloc.set(name, @as(isize, 0));
    try testing.expectEqual(@as(isize, 0), try jemalloc.get(isize, name));
}

test "get, set and exchange" {
    try testing.expect(try jemalloc.get(c_uint, "arenas.narenas") >= 1);
    try testing.expect(try jemalloc.get(usize, "arenas.page") >= 4096);
    try testing.expect(try jemalloc.get(bool, "config.stats"));

    const was = try jemalloc.exchange(bool, "thread.tcache.enabled", false);
    try testing.expect(!try jemalloc.get(bool, "thread.tcache.enabled"));
    try jemalloc.set("thread.tcache.enabled", was);
    try testing.expectEqual(was, try jemalloc.get(bool, "thread.tcache.enabled"));

    try testing.expectError(error.NotFound, jemalloc.get(usize, "no.such.name"));
    try testing.expectError(error.PermissionDenied, jemalloc.set("arenas.page", @as(usize, 1)));
    try testing.expectError(error.InvalidArgument, jemalloc.get(u8, "arenas.page"));
}

test "Mib reads many indices" {
    var mib = try jemalloc.Mib.init("arenas.bin.0.size");
    var last: usize = 0;
    for (0..try jemalloc.get(c_uint, "arenas.nbins")) |i| {
        mib.setIndex(2, i);
        const size = try mib.get(usize);
        try testing.expect(size > last);
        last = size;
    }
    mib.setIndex(2, 1 << 20);
    try testing.expectError(error.NotFound, mib.get(usize));
}

test "goodSize and version" {
    const good = jemalloc.goodSize(100);
    try testing.expect(good >= 100);
    try testing.expectEqual(good, jemalloc.goodSize(good));
    try testing.expect(std.mem.startsWith(u8, jemalloc.version(), "5.4.0-"));
}

test "thread counters" {
    const before = jemalloc.threadAllocated();
    const freed = jemalloc.threadDeallocated();
    const mem = try jemalloc.allocator.alloc(u8, 10_000);
    try testing.expect(jemalloc.threadAllocated() >= before + 10_000);
    jemalloc.allocator.free(mem);
    try testing.expect(jemalloc.threadDeallocated() >= freed + 10_000);
    jemalloc.flushThreadCache();
}

test "malloc is jemalloc's with -Doverride" {
    if (!jemalloc.override) return error.SkipZigTest;
    const before = jemalloc.threadAllocated();
    const p = std.c.malloc(100_000) orelse return error.OutOfMemory;
    try testing.expect(jemalloc.threadAllocated() >= before + 100_000);
    try testing.expect(jemalloc.usableSize(p) >= 100_000);
    // And the other way around: what jemalloc hands out, libc can free.
    std.c.free(p);
    const q = try jemalloc.allocator.alloc(u8, 100);
    std.c.free(q.ptr);
}

test "stats" {
    const mem = try jemalloc.allocator.alloc(u8, 1 << 20);
    defer jemalloc.allocator.free(mem);
    @memset(mem, 1);
    const s = jemalloc.stats();
    try testing.expect(s.allocated >= 1 << 20);
    try testing.expect(s.active >= s.allocated);
    try testing.expect(s.resident >= s.active);
    try testing.expect(s.mapped >= s.active);
    try testing.expect(s.metadata > 0);

    jemalloc.purge();
    jemalloc.decay();
    jemalloc.refreshStats();
    try testing.expect(try jemalloc.get(usize, "stats.allocated") >= 1 << 20);
}

test "printStats" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try jemalloc.printStats(&out.writer, "J");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("jemalloc") != null);
}
