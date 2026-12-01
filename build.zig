const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options: Options = .{
        .override = b.option(bool, "override", "Replace malloc, free and the rest of the C allocator with jemalloc (not on Windows)") orelse false,
        .debug = b.option(bool, "debug", "Build jemalloc with its assertions and debug checks") orelse false,
        .safety_checks = b.option(bool, "safety-checks", "Build jemalloc with its cheap checks for double frees and sized deallocation mismatches") orelse false,
        .lg_page = b.option(u6, "lg-page", "Base 2 log of the largest page size the program will run with (default depends on the target)"),
    };

    const c_mod = b.createModule(.{
        .target = target,
        // jemalloc is built optimized even in Debug builds, as upstream builds
        // it with -O3, unless it is built for debugging itself.
        .optimize = if (optimize == .debug and !options.debug) .fast else optimize,
        .link_libc = true,
        // UBSan's checks would sit on every allocation's fast path.
        .sanitize_c = .off,
    });
    const headers = generateHeaders(b, target.result, options);
    addJemalloc(b, c_mod, headers, options);

    // An object rather than a static library, so the linker takes all of it,
    // including the constructors and, with override, the C allocator. COFF
    // cannot merge several C files into one object, and Windows has neither.
    const lib = if (target.result.os.tag == .windows)
        b.addLibrary(.{ .name = "jemalloc", .root_module = c_mod })
    else
        b.addObject(.{ .name = "jemalloc", .root_module = c_mod });

    const build_options = b.addOptions();
    build_options.addOption(bool, "override", options.override);
    build_options.addOption(bool, "debug", options.debug);

    const translate_c = b.addTranslateC(.{
        .root_source_file = headers.path(b, "jemalloc/jemalloc.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const mod = b.addModule("jemalloc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = translate_c.createModule() }},
    });
    if (target.result.os.tag == .windows) mod.linkLibrary(lib) else mod.addObject(lib);
    mod.addOptions("build_options", build_options);

    const emit_test_bin = b.option(bool, "emit-test-bin", "Build the test binary into zig-out/bin without running it, for running elsewhere") orelse false;
    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    if (emit_test_bin) {
        test_step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    } else {
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const headers_step = b.step("headers", "Install the headers generated for the target, for comparing with configure's");
    headers_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = headers,
        .install_dir = .header,
        .install_subdir = "",
    }).step);
}

const Options = struct {
    override: bool,
    debug: bool,
    safety_checks: bool,
    lg_page: ?u6,
};

fn addJemalloc(b: *std.Build, m: *std.Build.Module, headers: std.Build.LazyPath, options: Options) void {
    const t = m.resolved_target.?.result;
    m.addIncludePath(headers);
    m.addIncludePath(b.path("vendor/jemalloc/include"));
    m.addCMacro("_REENTRANT", "");
    switch (t.os.tag) {
        .linux => m.addCMacro("_GNU_SOURCE", ""),
        .freebsd => m.addCMacro("_BSD_SOURCE", ""),
        else => {},
    }
    m.addCSourceFiles(.{
        .root = b.path("vendor/jemalloc/src"),
        .files = &sources,
        .flags = &flags,
    });
    // The macOS malloc zone, which `generateHeaders` only turns on with
    // override.
    if (t.os.tag.isDarwin() and options.override) m.addCSourceFile(.{
        .file = b.path("vendor/jemalloc/src/zone.c"),
        .flags = &flags,
    });
}

// As upstream's Makefile, without its warnings.
const flags = [_][]const u8{ "-std=gnu11", "-fvisibility=hidden", "-funroll-loops", "-w" };

/// What configure would generate for `t`, as a directory to add to the
/// include path ahead of `vendor/jemalloc/include`.
fn generateHeaders(b: *std.Build, t: std.Target, options: Options) std.Build.LazyPath {
    const os = t.os.tag;
    if (os != .linux and !os.isDarwin() and os != .freebsd and os != .netbsd and os != .windows)
        std.debug.panic("jemalloc.zig does not support {t}", .{os});
    if (os == .windows and t.abi != .gnu)
        std.debug.panic("jemalloc.zig only supports the gnu ABI on Windows", .{});
    if (os == .windows and options.override) {
        // Zig links the C runtime as a DLL, whose own allocations would still
        // come from its heap and then be freed by jemalloc.
        std.debug.panic("-Doverride is not supported on Windows", .{});
    }
    if (options.override and @import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 1 }) == .lt) {
        // Zig 0.17.0 sends Zig code's calls to malloc and free to the libc
        // implementation Zig bundles (for musl, when optimizing), while C code
        // gets jemalloc's, so memory can be freed by the wrong allocator.
        std.debug.panic("-Doverride needs Zig 0.17.1 or newer", .{});
    }

    const version = std.mem.trim(u8, @embedFile("vendor/jemalloc/VERSION"), &std.ascii.whitespace);
    const wf = b.addWriteFiles();

    // Mirrors the platform checks in jemalloc's configure.ac. Functions that
    // configure looks for are taken as present where the platform's libc has
    // them, and tests configure runs on the build machine as true where the
    // compiler and platform support what they test.
    const sym = publicSymbols(b, t, version);

    const defs = b.addConfigHeader(.{
        .style = .{ .autoconf_undef = b.path("vendor/jemalloc/include/jemalloc/jemalloc_defs.h.in") },
    }, .{});
    setDefs(defs, t);
    _ = wf.addCopyFile(defs.getOutputFile(), "jemalloc/jemalloc_defs.h");

    const internal_defs = b.addConfigHeader(.{
        .style = .{ .autoconf_undef = b.path("vendor/jemalloc/include/jemalloc/internal/jemalloc_internal_defs.h.in") },
    }, .{});
    setInternalDefs(internal_defs, t, options);
    _ = wf.addCopyFile(internal_defs.getOutputFile(), "jemalloc/internal/jemalloc_internal_defs.h");

    var it = std.mem.splitScalar(u8, version, '-');
    var vit = std.mem.splitScalar(u8, it.next().?, '.');
    const major = vit.next().?;
    const minor = vit.next().?;
    const bugfix = vit.next().?;
    const nrev = it.next().?;
    const gid = it.next().?[1..];
    const macros = b.addConfigHeader(.{
        .style = .{ .autoconf_at = b.path("vendor/jemalloc/include/jemalloc/jemalloc_macros.h.in") },
    }, .{
        .jemalloc_version = version,
        .jemalloc_version_major = major,
        .jemalloc_version_minor = minor,
        .jemalloc_version_bugfix = bugfix,
        .jemalloc_version_nrev = nrev,
        .jemalloc_version_gid = gid,
    });
    _ = wf.addCopyFile(macros.getOutputFile(), "jemalloc/jemalloc_macros.h");

    const protos = b.addConfigHeader(.{
        .style = .{ .autoconf_at = b.path("vendor/jemalloc/include/jemalloc/jemalloc_protos.h.in") },
    }, .{ .je_ = "je_", .install_suffix = "" });
    _ = wf.addCopyFile(protos.getOutputFile(), "jemalloc/jemalloc_protos.h");

    _ = wf.addCopyFile(b.path("vendor/jemalloc/include/jemalloc/jemalloc_typedefs.h.in"), "jemalloc/jemalloc_typedefs.h");

    const preamble = b.addConfigHeader(.{
        .style = .{ .autoconf_at = b.path("vendor/jemalloc/include/jemalloc/internal/jemalloc_preamble.h.in") },
    }, .{ .install_suffix = "", .private_namespace = "je_" });
    _ = wf.addCopyFile(preamble.getOutputFile(), "jemalloc/internal/jemalloc_preamble.h");

    const prefix = if (options.override) "" else "je_";
    var rename: std.ArrayList(u8) = .empty;
    var mangle: std.ArrayList(u8) = .empty;
    var demangle: std.ArrayList(u8) = .empty;
    var namespace: std.ArrayList(u8) = .empty;
    var unnamespace: std.ArrayList(u8) = .empty;
    for (sym) |n| {
        rename.print(b.allocator, "#  define je_{s} {s}{s}\n", .{ n, prefix, n }) catch @panic("OOM");
        mangle.print(b.allocator, "#  define {s} je_{s}\n", .{ n, n }) catch @panic("OOM");
        demangle.print(b.allocator, "#  undef je_{s}\n", .{n}) catch @panic("OOM");
        namespace.print(b.allocator, "#define je_{s} JEMALLOC_N({s})\n", .{ n, n }) catch @panic("OOM");
        unnamespace.print(b.allocator, "#undef je_{s}\n", .{n}) catch @panic("OOM");
    }
    _ = wf.add("jemalloc/jemalloc_rename.h", b.fmt(
        \\#ifndef JEMALLOC_NO_RENAME
        \\{s}#endif
        \\
    , .{rename.items}));
    _ = wf.add("jemalloc/jemalloc_mangle.h", b.fmt(
        \\#ifdef JEMALLOC_MANGLE
        \\#  ifndef JEMALLOC_NO_DEMANGLE
        \\#    define JEMALLOC_NO_DEMANGLE
        \\#  endif
        \\{s}#endif
        \\
        \\#ifndef JEMALLOC_NO_DEMANGLE
        \\{s}#endif
        \\
    , .{ mangle.items, demangle.items }));
    _ = wf.add("jemalloc/internal/public_namespace.h", namespace.items);
    _ = wf.add("jemalloc/internal/public_unnamespace.h", unnamespace.items);
    // Configure concatenates the parts; including them does the same.
    _ = wf.add("jemalloc/jemalloc.h",
        \\#ifndef JEMALLOC_H_
        \\#define JEMALLOC_H_
        \\#pragma GCC system_header
        \\
        \\#include "jemalloc_defs.h"
        \\#include "jemalloc_rename.h"
        \\#include "jemalloc_macros.h"
        \\#include "jemalloc_protos.h"
        \\#include "jemalloc_typedefs.h"
        \\#include "jemalloc_mangle.h"
        \\
        \\#endif /* JEMALLOC_H_ */
        \\
    );
    // Generated by upstream from the symbols in its objects; see VENDORED.md.
    _ = wf.addCopyFile(b.path("vendor/private_namespace.h"), "jemalloc/internal/private_namespace.h");
    // Zig's macOS headers lack it, and jemalloc only uses it with
    // JEMALLOC_USE_SYSCALL, which macOS does not get.
    if (os.isDarwin()) _ = wf.add("sys/syscall.h", "");

    return wf.getDirectory();
}

/// The public functions, without the prefix; configure adds the ones the
/// platform's libc has an equivalent of.
fn publicSymbols(b: *std.Build, t: std.Target, version: []const u8) []const []const u8 {
    const os = t.os.tag;
    var list: std.ArrayList([]const u8) = .empty;
    list.appendSlice(b.allocator, &.{
        "aligned_alloc",    "calloc",             "dallocx",            "free",
        "free_sized",       "free_aligned_sized", "mallctl",            "mallctlbymib",
        "mallctlnametomib", "malloc",             "malloc_conf",        "malloc_conf_2_conf_harder",
        "malloc_message",   "malloc_stats_print", "malloc_usable_size", "mallocx",
    }) catch @panic("OOM");
    list.append(b.allocator, b.fmt("smallocx_{s}", .{version[std.mem.lastIndexOfScalar(u8, version, 'g').? + 1 ..]})) catch @panic("OOM");
    list.appendSlice(b.allocator, &.{ "nallocx", "posix_memalign", "rallocx", "realloc", "sallocx", "sdallocx", "xallocx" }) catch @panic("OOM");
    if (hasMemalign(t)) list.append(b.allocator, "memalign") catch @panic("OOM");
    if (os != .windows) list.append(b.allocator, "valloc") catch @panic("OOM");
    if (isGlibc(t)) list.append(b.allocator, "pvalloc") catch @panic("OOM");
    if (os.isDarwin()) list.append(b.allocator, "malloc_size") catch @panic("OOM");
    return list.items;
}

fn isGlibc(t: std.Target) bool {
    return t.os.tag == .linux and t.abi.isGnu();
}

fn hasMemalign(t: std.Target) bool {
    return t.os.tag == .linux or t.os.tag == .freebsd;
}

fn set(ch: *std.Build.Step.ConfigHeader, name: []const u8, on: bool) void {
    ch.addValue(name, ?void, if (on) {} else null);
}

fn setDefs(ch: *std.Build.Step.ConfigHeader, t: std.Target) void {
    const os = t.os.tag;
    for ([_][]const u8{
        "JEMALLOC_HAVE_ATTR",               "JEMALLOC_HAVE_ATTR_ALLOC_SIZE",
        "JEMALLOC_HAVE_ATTR_FORMAT_ARG",    "JEMALLOC_HAVE_ATTR_FORMAT_GNU_PRINTF",
        "JEMALLOC_HAVE_ATTR_FORMAT_PRINTF", "JEMALLOC_HAVE_ATTR_FALLTHROUGH",
        "JEMALLOC_HAVE_ATTR_COLD",          "JEMALLOC_HAVE_ATTR_DEPRECATED",
        "JEMALLOC_CONFIG_ENV",              "JEMALLOC_CONFIG_FILE",
    }) |name| set(ch, name, true);
    set(ch, "JEMALLOC_OVERRIDE_MEMALIGN", hasMemalign(t));
    set(ch, "JEMALLOC_OVERRIDE_VALLOC", os != .windows);
    set(ch, "JEMALLOC_OVERRIDE_PVALLOC", isGlibc(t));
    ch.addIdent("JEMALLOC_USABLE_SIZE_CONST", if (os == .linux) "" else "const");
    set(ch, "JEMALLOC_USE_CXX_THROW", isGlibc(t));
    set(ch, "JEMALLOC_INFALLIBLE_NEW", false);
    ch.addValue("LG_SIZEOF_PTR", u8, lg(t.ptrBitWidth() / 8));
}

fn lg(bytes: u16) u8 {
    return std.math.log2_int(u16, bytes);
}

fn setInternalDefs(ch: *std.Build.Step.ConfigHeader, t: std.Target, options: Options) void {
    const os = t.os.tag;
    const arch = t.cpu.arch;
    const linux = os == .linux;
    const darwin = os.isDarwin();
    const freebsd = os == .freebsd;
    const netbsd = os == .netbsd;
    const windows = os == .windows;
    const glibc = isGlibc(t);
    const posix = !windows;
    const ptr_bits = t.ptrBitWidth();

    if (options.override) {
        set(ch, "JEMALLOC_PREFIX", false);
        set(ch, "JEMALLOC_CPREFIX", false);
    } else {
        ch.addValue("JEMALLOC_PREFIX", []const u8, "je_");
        ch.addValue("JEMALLOC_CPREFIX", []const u8, "JE_");
    }
    set(ch, "JEMALLOC_IS_MALLOC", options.override);
    // glibc calls these internally, and with them jemalloc takes over all of
    // glibc's allocations.
    for ([_][]const u8{ "CALLOC", "FREE", "MALLOC", "MEMALIGN", "REALLOC", "VALLOC", "PVALLOC" }) |f| {
        set(ch, ch.step.owner.fmt("JEMALLOC_OVERRIDE___LIBC_{s}", .{f}), options.override and glibc);
    }
    set(ch, "JEMALLOC_OVERRIDE___LIBC_FREE_SIZED", false);
    set(ch, "JEMALLOC_OVERRIDE___LIBC_FREE_ALIGNED_SIZED", false);
    set(ch, "JEMALLOC_OVERRIDE___POSIX_MEMALIGN", options.override and freebsd);
    set(ch, "JEMALLOC_GLIBC_MALLOC_HOOK", options.override and glibc);
    set(ch, "JEMALLOC_GLIBC_MEMALIGN_HOOK", options.override and glibc);
    ch.addIdent("JEMALLOC_PRIVATE_NAMESPACE", "je_");

    const spinwait: ?[]const u8 = switch (arch) {
        .x86, .x86_64 => "__asm__ volatile(\"pause\")",
        .aarch64, .aarch64_be, .arm, .armeb, .thumb, .thumbeb => "__asm__ volatile(\"isb\")",
        else => null,
    };
    ch.addIdent("CPU_SPINWAIT", spinwait orelse "");
    ch.addValue("HAVE_CPU_SPINWAIT", u1, @intFromBool(spinwait != null));
    // Configure asks the CPU on x86_64; 48 is what it answers without
    // 5-level paging, which only hands out higher addresses on request.
    ch.addValue("LG_VADDR", u8, switch (arch) {
        .x86_64, .aarch64, .aarch64_be => if (ptr_bits == 64) 48 else 32,
        else => @intCast(ptr_bits),
    });

    for ([_][]const u8{
        "JEMALLOC_C11_ATOMICS",         "JEMALLOC_GCC_ATOMIC_ATOMICS",  "JEMALLOC_GCC_U8_ATOMIC_ATOMICS",
        "JEMALLOC_GCC_SYNC_ATOMICS",    "JEMALLOC_GCC_U8_SYNC_ATOMICS", "JEMALLOC_HAVE_BUILTIN_CLZ",
        "JEMALLOC_HAVE_CLOCK_REALTIME", "JEMALLOC_STATS",               "JEMALLOC_FILL",
        "JEMALLOC_CACHE_OBLIVIOUS",     "JEMALLOC_HAS_RESTRICT",        "JEMALLOC_HAVE_ASM_VOLATILE",
    }) |name| set(ch, name, true);
    for ([_][]const u8{
        "JEMALLOC_MUTEX_INIT_CB",                      "JEMALLOC_EXPERIMENTAL_FIBER_SAFE_TLS", "JEMALLOC_EXPERIMENTAL_SMALLOCX_API",
        "JEMALLOC_PROF",                               "JEMALLOC_PROF_LIBUNWIND",              "JEMALLOC_PROF_LIBGCC",
        "JEMALLOC_PROF_GCC",                           "JEMALLOC_PAGEID",                      "JEMALLOC_UTRACE",
        "JEMALLOC_UTRACE_LABEL",                       "JEMALLOC_XMALLOC",                     "LG_QUANTUM",
        "CONFIG_LG_SLAB_MAXREGS",                      "JEMALLOC_LOG",                         "JEMALLOC_READLINKAT",
        "JEMALLOC_FORCE_GETENV",                       "JEMALLOC_DEFINE_MADVISE_FREE",         "JEMALLOC_HAVE_PROCESS_MADVISE",
        "EXPERIMENTAL_SYS_PROCESS_MADVISE_NR",         "JEMALLOC_EXPERIMENTAL_USDT_STAP",      "JEMALLOC_EXPERIMENTAL_USDT_CUSTOM",
        "JEMALLOC_THP",                                "JEMALLOC_HAVE_POSIX_MADVISE",          "JEMALLOC_PURGE_POSIX_MADVISE_DONTNEED",
        "JEMALLOC_PURGE_POSIX_MADVISE_DONTNEED_ZEROS", "JEMALLOC_HAVE_MEMCNTL",                "JEMALLOC_EXPORT",
        "JEMALLOC_ENABLE_CXX",                         "JEMALLOC_HAVE_CXX_EXCEPTIONS",         "JEMALLOC_INFALLIBLE_NEW",
        "JEMALLOC_OPT_SIZE_CHECKS",                    "JEMALLOC_UAF_DETECTION",
    }) |name| set(ch, name, false);
    set(ch, "JEMALLOC_DEBUG", options.debug);
    set(ch, "JEMALLOC_OPT_SAFETY_CHECKS", options.safety_checks);
    ch.addIdent("JEMALLOC_CONFIG_MALLOC_CONF", "\"\"");
    ch.addIdent("JEMALLOC_TLS_MODEL", "__attribute__((tls_model(\"initial-exec\")))");
    ch.addIdent("JEMALLOC_INTERNAL_UNREACHABLE", "__builtin_unreachable");
    ch.addIdent("JEMALLOC_INTERNAL_FFSLL", "__builtin_ffsll");
    ch.addIdent("JEMALLOC_INTERNAL_FFSL", "__builtin_ffsl");
    ch.addIdent("JEMALLOC_INTERNAL_FFS", "__builtin_ffs");
    ch.addIdent("JEMALLOC_INTERNAL_POPCOUNTL", "__builtin_popcountl");
    ch.addIdent("JEMALLOC_INTERNAL_POPCOUNT", "__builtin_popcount");

    // Platform.
    set(ch, "JEMALLOC_OS_UNFAIR_LOCK", darwin);
    set(ch, "JEMALLOC_HAVE_MACH_ABSOLUTE_TIME", darwin);
    set(ch, "JEMALLOC_HAVE_CLOCK_GETTIME_NSEC_NP", darwin);
    set(ch, "JEMALLOC_HAVE_VM_MAKE_TAG", darwin);
    set(ch, "JEMALLOC_HAVE_MALLOC_SIZE", darwin);
    // The zone makes jemalloc the allocator of everything in the process,
    // so only with override.
    set(ch, "JEMALLOC_ZONE", darwin and options.override);
    set(ch, "JEMALLOC_HAVE_CLOCK_MONOTONIC", !darwin);
    set(ch, "JEMALLOC_HAVE_CLOCK_MONOTONIC_COARSE", linux or freebsd);
    set(ch, "JEMALLOC_USE_SYSCALL", posix and !darwin);
    set(ch, "JEMALLOC_TLS", posix and !darwin);
    set(ch, "JEMALLOC_DSS", posix and !darwin);
    set(ch, "JEMALLOC_BACKGROUND_THREAD", posix and !darwin);
    set(ch, "JEMALLOC_HAVE_SECURE_GETENV", linux or freebsd);
    set(ch, "JEMALLOC_HAVE_ISSETUGID", posix and !glibc);
    set(ch, "JEMALLOC_HAVE_PTHREAD", posix);
    set(ch, "JEMALLOC_HAVE_PTHREAD_ATFORK", posix);
    set(ch, "JEMALLOC_HAVE_PTHREAD_GETNAME_NP", posix);
    set(ch, "JEMALLOC_HAVE_PTHREAD_SETNAME_NP", linux or freebsd);
    set(ch, "JEMALLOC_HAVE_PTHREAD_SET_NAME_NP", freebsd);
    set(ch, "JEMALLOC_HAVE_PTHREAD_GET_NAME_NP", freebsd);
    set(ch, "JEMALLOC_HAVE_PTHREAD_COND_TIMEDWAIT_MONOTONIC", linux);
    set(ch, "JEMALLOC_HAVE_PTHREAD_MUTEX_ADAPTIVE_NP", glibc or freebsd or windows);
    set(ch, "JEMALLOC_HAVE_PTHREAD_SETAFFINITY_NP", linux or freebsd or netbsd);
    set(ch, "JEMALLOC_HAVE_SCHED_GETCPU", linux or freebsd);
    set(ch, "JEMALLOC_HAVE_SCHED_SETAFFINITY", linux or freebsd);
    set(ch, "JEMALLOC_HAVE_GETTID", linux);
    set(ch, "JEMALLOC_HAVE_PRCTL", linux);
    set(ch, "JEMALLOC_HAVE_DLSYM", posix);
    set(ch, "JEMALLOC_HAVE_MPROTECT", posix);
    set(ch, "JEMALLOC_HAS_ALLOCA_H", linux);
    set(ch, "JEMALLOC_MALLOC_THREAD_CLEANUP", netbsd);
    set(ch, "JEMALLOC_THREADED_INIT", linux);
    set(ch, "JEMALLOC_LAZY_LOCK", freebsd);
    set(ch, "JEMALLOC_STRERROR_R_RETURNS_CHAR_WITH_GNU_SOURCE", glibc);
    set(ch, "JEMALLOC_MAPS_COALESCE", posix);
    set(ch, "JEMALLOC_RETAIN", ptr_bits == 64 and (linux or darwin or windows));
    set(ch, "JEMALLOC_ZERO_REALLOC_DEFAULT_FREE", linux or windows);
    set(ch, "JEMALLOC_HAVE_MADVISE", posix);
    set(ch, "JEMALLOC_PURGE_MADVISE_FREE", posix);
    set(ch, "JEMALLOC_PURGE_MADVISE_DONTNEED", posix);
    set(ch, "JEMALLOC_PURGE_MADVISE_DONTNEED_ZEROS", linux);
    set(ch, "JEMALLOC_HAVE_MADVISE_HUGE", linux and !arch.isArm());
    // musl's headers lack MADV_COLLAPSE.
    set(ch, "JEMALLOC_HAVE_MADVISE_COLLAPSE", glibc);
    set(ch, "JEMALLOC_MADVISE_DONTDUMP", linux);
    set(ch, "JEMALLOC_MADVISE_NOCORE", freebsd);
    set(ch, "JEMALLOC_BIG_ENDIAN", arch.endian() == .big);
    set(ch, "JEMALLOC_HAVE_RDTSCP", arch == .x86_64);
    set(ch, "JEMALLOC_HAVE_INT128", ptr_bits == 64);

    // Sizes.
    ch.addValue("LG_PAGE", u8, options.lg_page orelse defaultLgPage(t));
    ch.addValue("LG_HUGEPAGE", u8, 21);
    ch.addValue("LG_SIZEOF_INT", u8, lg(t.cTypeByteSize(.int).?));
    ch.addValue("LG_SIZEOF_LONG", u8, lg(t.cTypeByteSize(.long).?));
    ch.addValue("LG_SIZEOF_LONG_LONG", u8, lg(t.cTypeByteSize(.longlong).?));
    ch.addValue("LG_SIZEOF_INTMAX_T", u8, 3);
}

/// jemalloc refuses to run with pages larger than it was built for, so this
/// is the largest page size in common use on the target, as configure picks.
fn defaultLgPage(t: std.Target) u8 {
    return switch (t.cpu.arch) {
        .aarch64, .aarch64_be => if (t.os.tag.isDarwin()) 14 else if (t.os.tag == .linux) 16 else 12,
        .powerpc64, .powerpc64le => 16,
        else => 12,
    };
}

/// The C files upstream's Makefile builds into libjemalloc, without the C++
/// operators.
const sources = [_][]const u8{
    "jemalloc.c",
    "jemalloc_fork.c",
    "jemalloc_init.c",
    "arena.c",
    "arenas_management.c",
    "background_thread.c",
    "base.c",
    "bin.c",
    "bin_info.c",
    "bitmap.c",
    "buf_writer.c",
    "cache_bin.c",
    "ckh.c",
    "counter.c",
    "ctl.c",
    "decay.c",
    "div.c",
    "ecache.c",
    "edata.c",
    "edata_cache.c",
    "ehooks.c",
    "emap.c",
    "eset.c",
    "exp_grow.c",
    "extent.c",
    "extent_dss.c",
    "extent_mmap.c",
    "fxp.c",
    "san.c",
    "san_bump.c",
    "hpa.c",
    "hpa_central.c",
    "hpa_hooks.c",
    "hpa_utils.c",
    "hpdata.c",
    "inspect.c",
    "large.c",
    "log.c",
    "malloc_dispatch.c",
    "malloc_io.c",
    "conf.c",
    "mutex.c",
    "nstime.c",
    "pa.c",
    "pa_extra.c",
    "pac.c",
    "pages.c",
    "peak_event.c",
    "prof.c",
    "prof_data.c",
    "prof_log.c",
    "prof_recent.c",
    "prof_stats.c",
    "prof_sys.c",
    "psset.c",
    "rtree.c",
    "safety_check.c",
    "sc.c",
    "sec.c",
    "stats.c",
    "sz.c",
    "tcache.c",
    "test_hooks.c",
    "thread_event.c",
    "thread_event_registry.c",
    "ticker.c",
    "tsd.c",
    "util.c",
    "witness.c",
};
