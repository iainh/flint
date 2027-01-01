const std = @import("std");

pub fn build(b: *std.Build) void {
    if (!std.mem.eql(u8, @import("builtin").zig_version_string, std.mem.trim(u8, @embedFile(".zigversion"), "\r\n")))
        @panic("Flint requires the Zig version in .zigversion");
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const compiler = b.addModule("flint", .{ .root_source_file = b.path("src/compiler.zig"), .target = target, .optimize = optimize, .link_libc = true });
    // Embed matching objects so a copied CLI keeps its value layout (DESIGN §13).
    // The static ARM64 link needs musl even on a glibc host (ROADMAP 0.6).
    const arm64 = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl });
    inline for (.{ "runtime", "runtime-aarch64" }, .{ target, arm64 }) |name, runtime_target| {
        // Separate objects keep filesystem and process dependencies out of
        // programs that only need in-memory operations.
        inline for (.{"runtime"} ++ @import("src/model.zig").runtime_modules) |part| {
            const object = if (comptime std.mem.eql(u8, part, "runtime")) name else name ++ "-" ++ part;
            const runtime = b.addObject(.{ .name = object, .root_module = b.createModule(.{
                .target = runtime_target,
                .optimize = .ReleaseFast,
                .pic = true,
                .link_libc = true,
            }) });
            // Give the release linker's --gc-sections a unit smaller than
            // runtime.c. See De Sutter et al., doi:10.1145/1086642.1086645.
            runtime.link_function_sections = true;
            runtime.link_data_sections = true;
            runtime.root_module.addCSourceFile(.{ .file = b.path(runtimeSource(part)) });
            compiler.addAnonymousImport(object ++ ".o", .{ .root_source_file = runtime.getEmittedBin() });
        }
        // DESIGN §18: serial programs don't link a scheduler or need any
        // of the typed callback entry points emitted for flint/task.
        const tasks = b.addObject(.{ .name = name ++ "-tasks", .root_module = b.createModule(.{
            .target = runtime_target,
            .optimize = .ReleaseFast,
            .pic = true,
            .link_libc = true,
        }) });
        tasks.root_module.addCSourceFiles(.{ .files = &.{ "src/pool.c", "src/task_map.c", "src/task_scope.c", "src/actor.c", "src/native_owner.c", "src/supervisor.c", "src/channel.c", "src/batch.c", "src/reactor.c", "src/timer_service.c", "src/task_race.c", "src/blocking_pool.c" } });
        compiler.addAnonymousImport(name ++ "-tasks.o", .{ .root_source_file = tasks.getEmittedBin() });
    }
    const library_runtime = b.addObject(.{ .name = "library-runtime", .root_module = b.createModule(.{
        .target = target,
        .optimize = .ReleaseFast,
        .pic = true,
        .link_libc = true,
    }) });
    library_runtime.root_module.addCSourceFile(.{ .file = b.path("src/runtime.c"), .flags = &.{"-DFLINT_NO_MAIN"} });
    compiler.addAnonymousImport("library-runtime.o", .{ .root_source_file = library_runtime.getEmittedBin() });
    // Scalar-only libraries keep their existing ABI and need no thread state.
    const host = b.addObject(.{ .name = "host", .root_module = b.createModule(.{
        .target = target,
        .optimize = .ReleaseFast,
        .pic = true,
        .link_libc = true,
    }) });
    host.root_module.addCSourceFile(.{ .file = b.path("src/host.c") });
    compiler.addAnonymousImport("host.o", .{ .root_source_file = host.getEmittedBin() });
    compiler.addCSourceFiles(.{ .files = &.{ "src/runtime.c", "src/bytes.c", "src/bit_array.c", "src/string.c", "src/path.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    cli.addImport("flint", compiler);
    const exe = b.addExecutable(.{ .name = "flint", .root_module = cli });
    b.installArtifact(exe);
    // Keep the explicit thinlto step strict. A normal native install must
    // still work with missing or incompatible LLVM development packages.
    const cxx = b.graph.environ_map.get("CXX") orelse "c++";
    const compile_helper =
        \\"${1:-c++}" $(llvm-config --cxxflags) -O2 "$2" -o "$3" $(llvm-config --ldflags --libs --system-libs)
    ;
    const helper = b.addSystemCommand(&.{ "sh", "-ec", compile_helper, "flint-thinlto", cxx });
    helper.addFileArg(b.path("compiler/thinlto.cpp"));
    const install_helper = b.addInstallBinFile(helper.addOutputFileArg("flint-thinlto"), "flint-thinlto");
    b.step("thinlto", "Install the optional native LLVM partition helper").dependOn(&install_helper.step);
    if (target.query.isNative() and b.findProgram(.{ .names = &.{"llvm-config"} }) != null) {
        const try_helper =
            \\mkdir -p "$3"
            \\set -- "$1" "$2" "$3/flint-thinlto"
            \\
        ++ compile_helper ++
            \\ || { rm -f "$3"; echo 'Skipping optional flint-thinlto helper' >&2; }
        ;
        const optional = b.addSystemCommand(&.{ "sh", "-ec", try_helper, "flint-thinlto", cxx });
        optional.addFileArg(b.path("compiler/thinlto.cpp"));
        b.installDirectory(.{
            .source_dir = optional.addOutputDirectoryArg2("thinlto", .{}),
            .install_dir = .bin,
            .install_subdir = "",
        });
    }
    const compile_emit =
        \\exec "${CXX:-c++}" $(llvm-config --cxxflags) -O2 "$1" -o "$2" -Wl,--gc-sections -s $(llvm-config --link-static --ldflags --libs native passes irreader --system-libs)
    ;
    const emit = b.addSystemCommand(&.{ "sh", "-ec", compile_emit, "flint-llvm" });
    emit.addFileArg(b.path("compiler/emit.cpp"));
    const emitted = emit.addOutputFileArg("flint-llvm");
    const install_emit = b.addInstallBinFile(emitted, "flint-llvm");
    b.step("llvm", "Install the optional static native LLVM object emitter").dependOn(&install_emit.step);
    const emit_tests = b.addSystemCommand(&.{ "python3", "tests/llvm_emit.py" });
    emit_tests.addFileArg(emitted);
    b.step("test-llvm", "Test the optional native LLVM object emitter").dependOn(&emit_tests.step);
    b.installDirectory(.{
        .source_dir = b.path("src"),
        .install_dir = .lib,
        .install_subdir = "flint",
        .include_extensions = &.{".fl"},
    });
    const tests = b.step("test", "Run compiler, runtime and integration tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = compiler })).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/lsp_wire.zig"),
        .target = target,
        .optimize = optimize,
    }) })).step);
    const runtime_tests = b.addExecutable(.{ .name = "runtime-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    runtime_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/runtime.c", "src/runtime.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
    tests.dependOn(&b.addRunArtifact(runtime_tests).step);
    inline for (.{ "bytes", "bit_array", "string", "fs", "process" }) |name| {
        const suite = b.addExecutable(.{ .name = name ++ "-tests", .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        suite.root_module.addCSourceFiles(.{ .files = &.{ "tests/" ++ name ++ ".c", runtimeSource(name), "src/runtime.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
        if (comptime std.mem.eql(u8, name, "fs")) suite.root_module.addCSourceFile(.{ .file = b.path("src/path.c") });
        tests.dependOn(&b.addRunArtifact(suite).step);
    }
    const host_tests = b.addExecutable(.{ .name = "host-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    host_tests.root_module.addIncludePath(b.path("src"));
    host_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/host.c", "src/host.c", "src/runtime.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
    tests.dependOn(&b.addRunArtifact(host_tests).step);
    inline for (.{ "pool", "task_map", "task_scope", "actor", "native_owner", "channel" }) |name| {
        const suite = b.addExecutable(.{ .name = name ++ "-tests", .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        suite.root_module.addIncludePath(b.path("src"));
        suite.root_module.addCSourceFiles(.{ .files = &.{ "tests/" ++ name ++ ".c", "src/pool.c" } });
        if (comptime !std.mem.eql(u8, name, "pool"))
            suite.root_module.addCSourceFiles(.{ .files = &.{ "src/" ++ name ++ ".c", "src/runtime.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
        // Map and actor callbacks enter through the checked shim in task_scope.c,
        // and cancelled channel waits leave through its fl_task_abandon.
        const owner = comptime std.mem.eql(u8, name, "native_owner");
        if (comptime std.mem.eql(u8, name, "task_map") or std.mem.eql(u8, name, "actor") or owner or std.mem.eql(u8, name, "channel"))
            suite.root_module.addCSourceFiles(.{ .files = &.{"src/task_scope.c"} });
        // Native owners join scopes through the actor link.
        if (owner) suite.root_module.addCSourceFiles(.{ .files = &.{"src/actor.c"} });
        if (comptime std.mem.eql(u8, name, "task_scope"))
            suite.root_module.addCSourceFiles(.{ .files = &.{"src/task_race.c"} });
        if (comptime std.mem.eql(u8, name, "actor") or owner)
            suite.root_module.addCSourceFiles(.{ .files = &.{"src/channel.c"} });
        if (comptime std.mem.eql(u8, name, "channel") or std.mem.eql(u8, name, "task_scope") or std.mem.eql(u8, name, "actor") or owner)
            suite.root_module.addCSourceFiles(.{ .files = &.{ "src/reactor.c", "src/timer_service.c" } });
        const run = b.addRunArtifact(suite);
        run.setEnvironmentVariable("FLINT_WORKERS", "4");
        tests.dependOn(&run.step);
        if (owner) {
            const single = b.addRunArtifact(suite);
            single.setEnvironmentVariable("FLINT_WORKERS", "1");
            tests.dependOn(&single.step);
        }
    }
    const blocking_tests = b.addExecutable(.{ .name = "blocking-pool-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    blocking_tests.root_module.addIncludePath(b.path("src"));
    blocking_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/blocking_pool.c", "src/blocking_pool.c", "src/pool.c", "src/task_scope.c", "src/runtime.c" }, .flags = &.{"-DFLINT_NO_MAIN"} });
    tests.dependOn(&b.addRunArtifact(blocking_tests).step);
    const timer_tests = b.addExecutable(.{ .name = "timer-service-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    timer_tests.root_module.addIncludePath(b.path("src"));
    timer_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/timer_service.c", "src/timer_service.c", "src/reactor.c" } });
    tests.dependOn(&b.addRunArtifact(timer_tests).step);
    inline for (.{ "loopback", "reactor", "owner" }) |name| {
        const suite = b.addExecutable(.{ .name = name ++ "-tests", .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        suite.root_module.addIncludePath(b.path("examples/lookup/c"));
        const source = if (comptime std.mem.eql(u8, name, "reactor")) "src/reactor.c" else if (comptime std.mem.eql(u8, name, "owner")) "examples/lookup/c/connection.c" else "examples/lookup/c/" ++ name ++ ".c";
        suite.root_module.addCSourceFiles(.{ .files = &.{ "tests/" ++ name ++ ".c", source } });
        if (comptime std.mem.eql(u8, name, "owner")) {
            suite.root_module.addCSourceFiles(.{ .files = &.{ "src/reactor.c", "examples/directory/c/sqlite_shim.c" } });
            suite.root_module.addCSourceFiles(.{ .files = &.{"tests/sqlite.c"}, .flags = &.{"-DFLINT_SQL_OWNER"} });
            suite.root_module.linkSystemLibrary("sqlite3", .{});
            suite.root_module.linkSystemLibrary("dl", .{});
        }
        tests.dependOn(&b.addRunArtifact(suite).step);
    }
    const sqlite_shim_tests = b.addExecutable(.{ .name = "sqlite-shim-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    sqlite_shim_tests.root_module.addIncludePath(b.path("examples/directory/c"));
    sqlite_shim_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/sqlite_shim_test.c", "examples/directory/c/sqlite_shim.c" } });
    sqlite_shim_tests.root_module.linkSystemLibrary("sqlite3", .{});
    sqlite_shim_tests.root_module.linkSystemLibrary("dl", .{});
    tests.dependOn(&b.addRunArtifact(sqlite_shim_tests).step);
    const lookup_shim_tests = b.addExecutable(.{ .name = "lookup-shim-tests", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    lookup_shim_tests.root_module.addIncludePath(b.path("examples/lookup/c"));
    lookup_shim_tests.root_module.addCSourceFiles(.{ .files = &.{ "tests/lookup_shim_test.c", "examples/lookup/c/lookup_shim.c", "examples/lookup/c/connection.c", "examples/lookup/c/loopback.c", "src/reactor.c" } });
    lookup_shim_tests.root_module.linkSystemLibrary("sqlite3", .{});
    tests.dependOn(&b.addRunArtifact(lookup_shim_tests).step);
    for ([_][]const u8{
        "tests/integration.py",   "tests/incremental.py",   "tests/exports.py",
        "tests/directory.py",     "tests/sales.py",         "tests/persistent.py",
        "tests/identities.py",    "tests/parser_limits.py", "tests/batch.py",
        "tests/tasks.py",         "tests/args.py",          "tests/lookup.py",
        "tests/clock.py",         "tests/projects.py",      "tests/clean.py",
        "tests/relink.py",        "tests/ranges.py",        "tests/generic_types.py",
        "tests/generic_tasks.py", "tests/stdlib.py",        "tests/doctest.py",
        "tests/format.py",        "tests/diagnostics.py",   "tests/gleam.py",
        "tests/c_deps.py",        "tests/channels.py",      "tests/actor_state.py",
        "tests/supervisor.py",
    }) |script| {
        const integration = b.addSystemCommand(&.{ "python3", script });
        integration.addArtifactArg(exe);
        tests.dependOn(&integration.step);
    }
    // Exercise the installed layout without depending on the install prefix.
    const layout = b.addWriteFiles();
    _ = layout.addCopyDirectory(b.path("src"), "lib/flint", .{ .include_extensions = &.{".fl"} });
    const lsp = b.addSystemCommand(&.{ "python3", "tests/lsp.py" });
    lsp.addFileArg(layout.addCopyFile(exe.getEmittedBin(), "bin/flint"));
    tests.dependOn(&lsp.step);
    const reference = b.addExecutable(.{ .name = "frontend-reference", .root_module = b.createModule(.{
        .root_source_file = b.path("src/frontend_reference.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const parity = b.addSystemCommand(&.{ "python3", "tests/frontend.py" });
    parity.addArtifactArg(exe);
    parity.addArtifactArg(reference);
    tests.dependOn(&parity.step);
    const cross = b.step("test-arm64", "Check static ARM64 programs and switch back to the host ABI");
    for ([_][]const u8{ "tests/arm64.py", "tests/target_switch.py", "tests/generic_tasks.py", "tests/stdlib.py", "tests/gleam.py" }) |script| {
        const check = b.addSystemCommand(&.{ "python3", script });
        check.addArtifactArg(exe);
        if (std.mem.eql(u8, script, "tests/generic_tasks.py") or std.mem.eql(u8, script, "tests/stdlib.py") or std.mem.eql(u8, script, "tests/gleam.py")) check.addArg("--arm64");
        cross.dependOn(&check.step);
    }
    // Keep display dependencies out of the compiler-only suite. The release
    // gate uses a real X11 window with software OpenGL, even on headless CI.
    const tiles = b.addSystemCommand(&.{ "xvfb-run", "-a", "python3", "tests/tiles.py" });
    tiles.addArtifactArg(exe);
    b.step("test-tiles", "Exercise the native raylib window on Xvfb").dependOn(&tiles.step);
}

// The Zig compiler targets Linux only. fs_win.c and process_win.c serve the
// self-hosted compiler on Windows (compiler/build-runtime.ps1).
fn runtimeSource(comptime part: []const u8) []const u8 {
    if (comptime std.mem.eql(u8, part, "fs") or std.mem.eql(u8, part, "process")) return "src/" ++ part ++ "_posix.c";
    return "src/" ++ part ++ ".c";
}
