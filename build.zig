const std = @import("std");
const builtin = @import("builtin");
const Translator = @import("translate_c").Translator;

const V8_VERSION: []const u8 = "15.5.35.13";

const LazyPath = std.Build.LazyPath;

// Shim files staged into the V8 checkout. `src` is relative to this repo,
// `dest` is relative to the V8 source tree root. Any file added here is
// automatically copied during bootstrap and watched by the freshness check.
const StagedFile = struct { src: []const u8, dest: []const u8 };
const staged_files = [_]StagedFile{
    .{ .src = "src/binding.cpp", .dest = "binding.cpp" },
    .{ .src = "src/inspector.h", .dest = "inspector.h" },
    .{ .src = "build-tools/BUILD.gn", .dest = "zig/BUILD.gn" },
    .{ .src = "build-tools/.gn", .dest = "zig/.gn" },
};

fn pathFromRoot(b: *std.Build, sub_path: []const u8) []const u8 {
    return b.root.joinString(b.allocator, sub_path) catch @panic("OOM");
}

fn getDepotToolExePath(b: *std.Build, depot_tools_dir: []const u8, executable: []const u8) []const u8 {
    return b.fmt("{s}/{s}", .{ depot_tools_dir, executable });
}

fn addDepotToolsToPath(step: *std.Build.Step.Run, depot_tools_dir: []const u8) void {
    const b = step.step.owner;
    const env_map = step.getEnvMap();
    const path = if (env_map.get("PATH")) |prev|
        b.fmt("{s}{c}{s}", .{ depot_tools_dir, std.fs.path.delimiter, prev })
    else
        depot_tools_dir;
    step.setEnvironmentVariable("PATH", path);
}

/// Content of the `.bootstrap-complete` markers. Must not be empty.
const marker_content = "ok\n";

fn addFileWrite(b: *std.Build, dir: []const u8, sub_path: []const u8, content: []const u8) *std.Build.Step.WriteFile {
    const wf = b.addMutateFiles(b.graph.cwdRelativePath(dir));
    _ = wf.add(sub_path, content);
    return wf;
}

/// Makes a step use the locally installed Visual Studio. Their default is to
/// download Google's packaged toolchain, which is not available to us. Every
/// step that runs `build/vs_toolchain.py` needs this.
fn useLocalWinToolchain(step: *std.Build.Step.Run) void {
    if (builtin.os.tag != .windows) {
        return;
    }

    step.setEnvironmentVariable("DEPOT_TOOLS_WIN_TOOLCHAIN", "0");
    // TODO: Run this once elsewhere.
    // V8 only looks for Visual Studio 2026 under %ProgramFiles%, but the Build
    // Tools edition installs under %ProgramFiles(x86)%. Point V8 at such an
    // install through `vs2026_install`, unless the caller already set it or an
    // install exists where V8 looks by itself.
    const b = step.step.owner;
    const env_map = step.getEnvMap();
    if (env_map.get("vs2026_install") != null) return;
    if (findVs2026(b, env_map.get("ProgramFiles")) != null) return;
    if (findVs2026(b, env_map.get("ProgramFiles(x86)"))) |path| {
        step.setEnvironmentVariable("vs2026_install", path);
    }
}

/// Returns the first Visual Studio 2026 edition installed under `program_files`,
/// in the same order V8's `build/vs_toolchain.py` tries them.
fn findVs2026(b: *std.Build, program_files: ?[]const u8) ?[]const u8 {
    const root = program_files orelse return null;
    const editions = [_][]const u8{ "Enterprise", "Professional", "Community", "Preview", "Insiders", "BuildTools" };
    for (editions) |edition| {
        const path = b.pathJoin(&.{ root, "Microsoft Visual Studio", "18", edition });
        std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch continue;
        return path;
    }
    return null;
}

/// Longest `cache_root` the V8 checkout fits under while Windows limits paths to
/// 259 characters: the Rust toolchain, unpacked by Python, nests 158 deep in it.
const max_win_cache_root = 86;

/// Keeps `gclient sync` working where long paths aren't enabled system-wide,
/// which is the default on Windows. `cache_root` must be absolute.
fn allowLongPaths(step: *std.Build.Step.Run, cache_root: []const u8) void {
    if (builtin.os.tag != .windows) {
        return;
    }

    const b = step.step.owner;
    const env_map = step.getEnvMap();

    if (cache_root.len > max_win_cache_root) {
        std.debug.print("warning: cache root {s} is {d} characters long; over {d}, bootstrapping V8 fails unless " ++
            "long paths are enabled in Windows. Pass a shorter -Dcache_root otherwise.\n", .{ cache_root, cache_root.len, max_win_cache_root });
    }

    // By default, gsutil is unpacked deep inside of the V8 checkout.
    if (env_map.get("DEPOT_TOOLS_GSUTIL_BIN_DIR") == null) {
        step.setEnvironmentVariable("DEPOT_TOOLS_GSUTIL_BIN_DIR", b.pathJoin(&.{ cache_root, "gsutil" }));
    }

    // Git leaves out the files whose path is too long, and gclient carries on.
    // Goes after the entries the caller may already have.
    const count = if (env_map.get("GIT_CONFIG_COUNT")) |n| std.fmt.parseInt(u32, n, 10) catch 0 else 0;
    step.setEnvironmentVariable(b.fmt("GIT_CONFIG_KEY_{d}", .{count}), "core.longpaths");
    step.setEnvironmentVariable(b.fmt("GIT_CONFIG_VALUE_{d}", .{count}), "true");
    step.setEnvironmentVariable("GIT_CONFIG_COUNT", b.fmt("{d}", .{count + 1}));
}

/// Copies every entry of `staged_files` into the V8 checkout, creating parent
/// directories as needed.
fn addStageFiles(b: *std.Build, v8_dir: []const u8) *std.Build.Step.WriteFile {
    const wf = b.addMutateFiles(b.graph.cwdRelativePath(v8_dir));
    for (staged_files) |f| _ = wf.addCopyFile(b.path(f.src), f.dest);
    return wf;
}

fn addNoop(b: *std.Build) *std.Build.Step.Run {
    return switch (builtin.os.tag) {
        // Windows doesn't have `true`, simply run cmd and exit with 0.
        .windows => b.addSystemCommand(&.{ "cmd", "/c", "exit", "0" }),
        else => b.addSystemCommand(&.{"true"}),
    };
}

const GnArgs = struct {
    is_asan: bool,
    is_tsan: bool,
    is_debug: bool,
    symbol_level: u8,
    v8_enable_sandbox: bool,
    musl_sysroot: ?[]const u8,

    fn asString(self: GnArgs, b: *std.Build, target: std.Build.ResolvedTarget) ![]const u8 {
        const tag = target.result.os.tag;
        const arch = target.result.cpu.arch;

        var args: std.ArrayList(u8) = .empty;
        const gpa = b.allocator;

        // Use modern siso instead of outdated ninja to speed up the build.
        try args.appendSlice(gpa, "use_siso=true\n");

        // official builds depend on pgo
        try args.appendSlice(gpa, "is_official_build=false\n");
        try args.appendSlice(gpa, b.fmt("is_debug={}\n", .{self.is_debug}));
        try args.appendSlice(gpa, b.fmt("symbol_level={d}\n", .{self.symbol_level}));
        try args.appendSlice(gpa, b.fmt("is_asan={}\n", .{self.is_asan}));
        try args.appendSlice(gpa, b.fmt("is_tsan={}\n", .{self.is_tsan}));
        try args.appendSlice(gpa, b.fmt("v8_enable_sandbox={}\n", .{self.v8_enable_sandbox}));

        // V8_TLS_USED_IN_LIBRARY gives the isolate thread-locals a TLS model
        // that is legal inside a .so (the default local-exec model is
        // exe-only); executables relax back to local-exec at link time.
        try args.appendSlice(gpa, "v8_monolithic=true\n");
        try args.appendSlice(gpa, "v8_monolithic_for_shared_library=true\n");
        // No malloc interposition: inside a version-scripted .so the shim
        // binds locally, so libc-allocated memory freed through it crashes —
        // and a library must not hijack the host's malloc anyway.
        try args.appendSlice(gpa, "use_allocator_shim=false\n");

        switch (tag) {
            .ios => {
                try args.appendSlice(gpa, "v8_enable_pointer_compression=false\n");
                try args.appendSlice(gpa, "v8_enable_webassembly=false\n");
            },
            .linux => {
                const is_musl = isMuslRequested(target);
                if (is_musl) {
                    const sysroot = self.musl_sysroot orelse {
                        std.debug.print("Building V8 for musl needs -Dmusl_sysroot, or -Dprebuilt_v8_path\n", .{});
                        return error.MuslSysrootRequired;
                    };
                    if (!std.fs.path.isAbsolute(sysroot)) {
                        std.debug.print("-Dmusl_sysroot must be an absolute path (got {s})\n", .{sysroot});
                        return error.MuslSysrootNotAbsolute;
                    }
                    try args.appendSlice(gpa, "use_sysroot=false\n");
                    try args.appendSlice(gpa, b.fmt("target_sysroot=\"{s}\"\n", .{sysroot}));
                    try args.appendSlice(gpa, b.fmt("lp_musl_target=\"{t}-alpine-linux-musl\"\n", .{arch}));
                    try args.appendSlice(gpa, "use_glib=false\n");
                    // PartitionAlloc picks its arm64 BTI and MTE code through
                    // ifuncs, which musl does not support. An embedder's V8
                    // only uses it for DefaultPlatform::GetZeroSegmentSize.
                    if (arch == .aarch64) {
                        try args.appendSlice(gpa, "v8_enable_partition_alloc=false\n");
                    }
                }
                const host_arch = b.graph.host.result.cpu.arch;
                if (arch != host_arch) {
                    const cpu = switch (arch) {
                        .x86_64 => "x64",
                        .aarch64 => "arm64",
                        else => {
                            std.debug.print("Cross-building V8 supports x86_64 and aarch64 targets (got {t})\n", .{arch});
                            return error.UnsupportedCrossTarget;
                        },
                    };
                    try args.appendSlice(gpa, b.fmt("target_cpu=\"{s}\"\n", .{cpu}));
                }
                // No prebuilt Chromium clang runs on an aarch64 host.
                if (host_arch == .aarch64) {
                    try args.appendSlice(gpa, "clang_base_path=\"/usr/lib/llvm-23\"\n");
                    // Must match clang_base_path; V8's default tracks its bundled clang.
                    try args.appendSlice(gpa, "clang_version=\"23\"\n");
                    try args.appendSlice(gpa, "clang_use_chrome_plugins=false\n");
                }
                // On musl, V8's glibc-only helpers trip -Wunused-function.
                if (is_musl or arch == .aarch64) {
                    try args.appendSlice(gpa, "treat_warnings_as_errors=false\n");
                }
            },
            else => {},
        }

        return gpa.dupe(u8, args.items);
    }
};

/// Zig resolves a Linux target without an ABI, such as `x86_64-linux`, to
/// musl, but GN still builds V8 for the host's glibc. Only an explicit
/// `-musl` means a musl V8.
fn isMuslRequested(target: std.Build.ResolvedTarget) bool {
    const abi = target.query.abi orelse return false;
    return abi.isMusl();
}

pub fn build(b: *std.Build) !void {
    const io = b.graph.io;
    const target = b.standardTargetOptions(.{
        // Windows is MSVC-ABI only.
        .default_target = if (builtin.os.tag == .windows) .{ .abi = .msvc } else .{},
    });
    const optimize = b.standardOptimizeOption(.{});

    // V8 on Windows is built with clang-cl against the MSVC ABI; the library
    // cannot be linked into a MinGW (gnu ABI) binary.
    if (target.result.os.tag == .windows and target.result.abi != .msvc) {
        std.process.fatal("unsupported target {s}; Windows is only supported with the MSVC ABI " ++
            "(x86_64-windows-msvc)", .{try target.result.zigTriple(b.allocator)});
    }

    const shared_v8 = b.option(bool, "shared_v8", "Link V8 as a shared library") orelse false;

    const gn_args = GnArgs{
        .is_debug = optimize == .debug,
        .symbol_level = b.option(u8, "symbol_level", "Symbol level") orelse if (optimize == .debug) 1 else 0,
        .is_asan = b.option(bool, "is_asan", "Address sanitizer") orelse false,
        .is_tsan = b.option(bool, "is_tsan", "Thread sanitizer") orelse false,
        .v8_enable_sandbox = b.option(bool, "v8_enable_sandbox", "V8 lightable sandbox") orelse false,
        .musl_sysroot = b.option([]const u8, "musl_sysroot", "Absolute path to a musl sysroot (libc headers and libc.a, linux headers, libgcc), for building V8 for a musl target"),
    };

    var build_opts = b.addOptions();
    build_opts.addOption(
        bool,
        "inspector_subtype",
        b.option(bool, "inspector_subtype", "Export default valueSubtype and descriptionForValueSubtype") orelse true,
    );

    // Absolute, as the tools run from inside of the checkout while the root of
    // a dependency can be a relative path.
    const cache_root = try std.fs.path.resolveAlloc(b.allocator, &.{
        try std.process.currentPathAlloc(io, b.allocator),
        b.option([]const u8, "cache_root", "Root directory for the V8 and depot_tools cache") orelse pathFromRoot(b, ".lp-cache"),
    });

    const prebuilt_v8_path = b.option(LazyPath, "prebuilt_v8_path", "Path to a prebuilt libc_v8.a or libc_v8.so; may be a generated file");

    const v8_dir = b.fmt("{s}/v8-{s}", .{ cache_root, V8_VERSION });
    const depot_tools_dir = b.fmt("{s}/depot_tools-{s}", .{ cache_root, V8_VERSION });

    const built_v8 = if (prebuilt_v8_path) |lazy| blk: {
        const name: []const u8 = switch (lazy) {
            .cwd_relative => |p| std.fs.path.basename(p),
            .relative => |r| std.fs.path.basename(r.sub_path),
            .src_path => |sp| std.fs.path.basename(sp.sub_path),
            .dependency => |d| std.fs.path.basename(d.sub_path),
            .generated => "(generated archive)",
        };
        const is_shared_lib = std.mem.endsWith(u8, name, ".so");
        if (is_shared_lib and !std.mem.eql(u8, name, "libc_v8.so")) {
            std.debug.print("prebuilt_v8_path: a shared V8 must be named libc_v8.so (got {s})\n", .{name});
            return error.PrebuiltV8BadName;
        }
        if (shared_v8 and !is_shared_lib) {
            std.debug.print("-Dshared_v8 needs a libc_v8.so, but prebuilt_v8_path points at an archive ({s})\n", .{name});
            return error.PrebuiltV8NotShared;
        }
        var libc_v8_path = lazy;
        if (is_shared_lib) {
            const raw_path = switch (lazy) {
                .cwd_relative => |p| p,
                .relative => |r| if (r.base == .cwd) r.sub_path else {
                    std.debug.print("prebuilt_v8_path: a shared V8 must be a plain path\n", .{});
                    return error.PrebuiltV8NotShared;
                },
                .src_path => |sp| pathFromRoot(sp.owner, sp.sub_path),
                .dependency, .generated => {
                    std.debug.print("prebuilt_v8_path: a shared V8 must be a plain path\n", .{});
                    return error.PrebuiltV8NotShared;
                },
            };
            const path = std.Io.Dir.cwd().realPathFileAlloc(io, raw_path, b.allocator) catch |err| {
                std.debug.print("prebuilt_v8_path: cannot resolve {s}: {t}\n", .{ raw_path, err });
                return err;
            };
            // The resolved path is baked into the configuration; re-run
            // configure if the library is replaced.
            b.dependOnFileMetadata(lazy);
            libc_v8_path = b.graph.cwdRelativePath(path);
        }
        break :blk BuiltV8{
            .step = b.step("prebuilt_v8", "Use prebuilt v8"),
            .libc_v8_path = libc_v8_path,
            .shared_dir = if (is_shared_lib) libc_v8_path.dirname() else null,
        };
    } else blk: {
        // Building from source decides what to do by inspecting the V8 checkout
        // (marker files, mtimes) at configure time, which the configuration
        // cache cannot track.
        b.graph.poisonCache();

        std.Io.Dir.cwd().access(io, cache_root, .{}) catch {
            try std.Io.Dir.cwd().createDirPath(io, cache_root);
        };

        const bootstrapped_depot_tools = try bootstrapDepotTools(b, depot_tools_dir);
        const bootstrapped_v8 = try bootstrapV8(b, bootstrapped_depot_tools, v8_dir, depot_tools_dir);

        const prepare_step = b.step("prepare-v8", "Prepare V8 source code");
        prepare_step.dependOn(bootstrapped_v8.step);

        // libc++ headers, for C++ dependencies that would like to share V8's
        // collection of C++ headers.
        // These come out of a step so that their users wait for the checkout:
        // compilers silently skip an include directory that doesn't exist yet,
        // and pick up another C++ standard library instead.
        const v8_checkout = b.addMutateFiles(b.graph.cwdRelativePath(v8_dir));
        v8_checkout.step.name = "V8 checkout";
        v8_checkout.step.dependOn(bootstrapped_v8.step);
        const v8_root = v8_checkout.getDirectory();
        // `__config_site` and `__assertion_handler`.
        b.addNamedLazyPath("libcxx_config", v8_root.path(b, "buildtools/third_party/libc++"));
        b.addNamedLazyPath("libcxx_include", v8_root.path(b, "third_party/libc++/src/include"));
        // Export `lld-link` V8 use; Windows-only.
        if (builtin.os.tag == .windows) {
            b.addNamedLazyPath("lld_link", v8_root.path(b, "third_party/llvm-build/Release+Asserts/bin/lld-link.exe"));
        }

        // Otherwise, go through build process.
        break :blk try buildV8(b, v8_dir, depot_tools_dir, bootstrapped_v8, target, gn_args, shared_v8);
    };

    // Fix dependency graph: build_opts generating options.zig must wait for V8 to finish.
    // This ensures any executable depending on the v8 module will wait for libc_v8.a to be built.
    build_opts.step.dependOn(built_v8.step);

    const build_step = b.step("build-v8", "Build v8");
    build_step.dependOn(built_v8.step);

    b.getInstallStep().dependOn(build_step);

    const binding: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/binding.h"),
        .target = target,
        .optimize = optimize,
        // Zig 0.16's built-in translate-c defaulted to this; callers rely on
        // zero-initialized fields when filling V8 config structs.
        .default_init = true,
    });
    const binding_module = binding.mod;

    // V8 bundles its own libc++, but on Linux it needs the unwinder that Zig
    // links along with libc++. Zig cannot build its libc++ for the MSVC ABI.
    const link_libcpp = target.result.abi != .msvc;

    // the module we export as a library
    const v8_module = b.addModule("v8", .{
        .root_source_file = b.path("src/v8.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = link_libcpp,
    });
    v8_module.addImport("binding", binding_module);
    v8_module.addImport("default_exports", build_opts.createModule());

    linkBuiltV8(v8_module, built_v8);

    switch (target.result.os.tag) {
        .macos => {
            v8_module.addSystemFrameworkPath(b.graph.cwdRelativePath("/System/Library/Frameworks"));
            v8_module.linkFramework("CoreFoundation", .{});
            v8_module.linkFramework("Security", .{});
        },
        else => {},
    }

    {
        const test_module = b.createModule(.{
            .root_source_file = b.path("src/v8.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = link_libcpp,
        });

        // test
        const tests = b.addTest(.{
            .root_module = test_module,
        });
        test_module.addImport("binding", binding_module);
        test_module.addImport("default_exports", build_opts.createModule());

        linkBuiltV8(test_module, built_v8);

        switch (target.result.os.tag) {
            .macos => {
                // v8 has a dependency, abseil-cpp, which, on Mac, uses CoreFoundation
                test_module.addSystemFrameworkPath(b.graph.cwdRelativePath("/System/Library/Frameworks"));
                test_module.linkFramework("CoreFoundation", .{});
            },
            else => {},
        }

        const run_tests = b.addRunArtifact(tests);
        const tests_step = b.step("test", "Run unit tests");
        tests_step.dependOn(&run_tests.step);
    }
}

fn linkBuiltV8(mod: *std.Build.Module, built_v8: BuiltV8) void {
    const shared_dir = built_v8.shared_dir orelse {
        mod.addObjectFile(built_v8.libc_v8_path);
        if (mod.resolved_target.?.result.os.tag == .windows) {
            mod.linkSystemLibrary("winmm", .{});
            // This is for stack-walking, needed on release builds also(?).
            mod.linkSystemLibrary("dbghelp", .{});
            // Chrome also links ws2_32 here, which is only for WebAssembly
            // GDB remote debugging server. Our build already turns that off,
            // hence we don't need it.
        }
        return;
    };
    mod.addLibraryPath(shared_dir);
    mod.addRPath(shared_dir);
    mod.linkSystemLibrary("c_v8", .{});
}

const V8BootstrapResult = struct {
    step: *std.Build.Step,
    needs_build: bool,
};

fn bootstrapDepotTools(b: *std.Build, depot_tools_dir: []const u8) !*std.Build.Step {
    const io = b.graph.io;
    const depot_tools = b.dependency("depot_tools", .{});
    const marker_file = b.fmt("{s}/.bootstrap-complete", .{depot_tools_dir});

    const needs_full_bootstrap = blk: {
        std.Io.Dir.cwd().access(io, marker_file, .{}) catch break :blk true;
        break :blk false;
    };

    if (!needs_full_bootstrap) {
        std.debug.print("Using cached depot_tools bootstrap from {s}\n", .{depot_tools_dir});
        const noop = addNoop(b);
        return &noop.step;
    }

    std.debug.print("Bootstrapping depot_tools {s} in {s} (this will take a while)...\n", .{ V8_VERSION, depot_tools_dir });

    const copy_depot_tools = blk: switch (builtin.os.tag) {
        .windows => {
            // xcopy parses `/` as a switch prefix, so the destination must
            // use backslashes only.
            const dest = try std.mem.replaceOwned(u8, b.allocator, depot_tools_dir, "/", "\\");
            const run = b.addSystemCommand(&.{"xcopy"});
            run.addDirectoryArg2(depot_tools.path(""), .{});
            // /E recurse include empty dirs,
            // /I destination is a directory,
            // /H include hidden files,
            // /Y overwrite,
            // /Q quiet.
            run.addArgs(&.{ dest, "/E", "/I", "/H", "/Y", "/Q" });
            break :blk run;
        },
        else => {
            const run = b.addSystemCommand(&.{ "cp", "-r" });
            run.addDirectoryArg2(depot_tools.path(""), .{});
            run.addArg(depot_tools_dir);
            break :blk run;
        },
    };

    const build_telemetry_config_content =
        \\ {
        \\   "user": "lightpanda",
        \\   "status": "opt-out",
        \\   "countdown": 20,
        \\   "version": 1
        \\ }
    ;

    // The directory must not exist before the copy above, or `cp -r` would nest
    // the copy inside it.
    const write_telemetry_config = addFileWrite(b, depot_tools_dir, "build_telemetry.cfg", build_telemetry_config_content);
    write_telemetry_config.step.dependOn(&copy_depot_tools.step);

    const ensure_bootstrap = b.addSystemCommand(&.{switch (builtin.os.tag) {
        .windows => b.pathJoin(&.{ depot_tools_dir, "bootstrap", "win_tools.bat" }),
        else => getDepotToolExePath(b, depot_tools_dir, "ensure_bootstrap"),
    }});
    ensure_bootstrap.setCwd(b.graph.cwdRelativePath(depot_tools_dir));
    addDepotToolsToPath(ensure_bootstrap, depot_tools_dir);
    ensure_bootstrap.step.dependOn(&write_telemetry_config.step);

    const create_marker = addFileWrite(b, depot_tools_dir, ".bootstrap-complete", marker_content);
    create_marker.step.dependOn(&ensure_bootstrap.step);

    return &create_marker.step;
}

fn bootstrapV8(
    b: *std.Build,
    bootstrapped_depot_tools: *std.Build.Step,
    v8_dir: []const u8,
    depot_tools_dir: []const u8,
) !V8BootstrapResult {
    const io = b.graph.io;
    const marker_file = b.fmt("{s}/.bootstrap-complete", .{v8_dir});

    // Check if already bootstrapped
    const needs_full_bootstrap = blk: {
        std.Io.Dir.cwd().access(io, marker_file, .{}) catch break :blk true;
        break :blk false;
    };

    if (!needs_full_bootstrap) {
        const needs_source_update = blk: {
            const marker_stat = std.Io.Dir.cwd().statFile(io, marker_file, .{}) catch break :blk true;
            const marker_mtime = marker_stat.mtime;

            // Check if build.zig itself changed
            if (std.Io.Dir.cwd().statFile(io, pathFromRoot(b, "build.zig"), .{})) |stat| {
                if (stat.mtime.nanoseconds > marker_mtime.nanoseconds) {
                    std.debug.print("Source file build.zig changed, updating bootstrap\n", .{});
                    break :blk true;
                }
            } else |_| {}

            const source_dirs = [_][]const u8{
                pathFromRoot(b, "src"),
                pathFromRoot(b, "build-tools"),
            };

            for (source_dirs) |dir_path| {
                var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
                defer dir.close(io);

                var walker = try dir.walk(b.allocator);
                while (try walker.next(io)) |entry| {
                    switch (entry.kind) {
                        .file => {
                            const file = try entry.dir.openFile(io, entry.basename, .{});
                            defer file.close(io);
                            const stat = try file.stat(io);
                            const mtime = stat.mtime;

                            if (mtime.nanoseconds > marker_mtime.nanoseconds) {
                                std.debug.print("Source file {s} changed, updating bootstrap\n", .{entry.path});
                                break :blk true;
                            }
                        },
                        // Doesn't currently search into subfolders.
                        else => {},
                    }
                }
            }

            break :blk false;
        };

        if (needs_source_update) {
            std.debug.print("Updating source files in V8 bootstrap\n", .{});

            const stage_files = addStageFiles(b, v8_dir);

            const update_marker = addFileWrite(b, v8_dir, ".bootstrap-complete", marker_content);
            update_marker.step.dependOn(&stage_files.step);

            return .{ .step = &update_marker.step, .needs_build = true };
        } else {
            // Cached V8 is still valid.
            std.debug.print("Using cached V8 bootstrap from {s}\n", .{v8_dir});
            const noop = addNoop(b);
            return .{ .step = &noop.step, .needs_build = false };
        }
    }

    std.debug.print("Bootstrapping V8 {s} in {s} (this will take a while)...\n", .{ V8_VERSION, v8_dir });

    // Stick to this instead of `mkdir`; works on Windows too.
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, v8_dir);
    try cwd.createDirPath(io, b.fmt("{s}/build/config", .{v8_dir}));

    // Write .gclient file
    const gclient_content = b.fmt(
        \\solutions = [
        \\  {{
        \\    "name": ".",
        \\    "url": "https://chromium.googlesource.com/v8/v8.git@{s}",
        \\    "deps_file": "DEPS",
        \\    "managed": False,
        \\    "custom_deps": {{}},
        \\  }},
        \\]
        \\
    , .{V8_VERSION});

    // Neither file depends on an earlier step, so both are written right away.
    try cwd.writeFile(io, .{
        .sub_path = b.fmt("{s}/.gclient", .{v8_dir}),
        .data = gclient_content,
    });
    try cwd.writeFile(io, .{
        .sub_path = b.fmt("{s}/build/config/gclient_args.gni", .{v8_dir}),
        .data = "# Generated by Zig build system\n",
    });

    const stage_files = addStageFiles(b, v8_dir);
    stage_files.step.dependOn(bootstrapped_depot_tools);

    // Run gclient sync
    const gclient_sync = b.addSystemCommand(&.{
        getDepotToolExePath(b, depot_tools_dir, "gclient"),
        "sync",
    });
    gclient_sync.setCwd(b.graph.cwdRelativePath(v8_dir));
    addDepotToolsToPath(gclient_sync, depot_tools_dir);
    useLocalWinToolchain(gclient_sync);
    allowLongPaths(gclient_sync, std.fs.path.dirname(v8_dir).?);
    if (builtin.os.tag == .windows) {
        // Our tarball copy isn't a git repository.
        gclient_sync.setEnvironmentVariable("DEPOT_TOOLS_UPDATE", "0");
    }
    gclient_sync.step.dependOn(&stage_files.step);

    // Run clang update
    const clang_update = b.addSystemCommand(&.{
        getDepotToolExePath(b, depot_tools_dir, "python-bin/python3"),
        "tools/clang/scripts/update.py",
    });
    clang_update.setCwd(b.graph.cwdRelativePath(v8_dir));
    addDepotToolsToPath(clang_update, depot_tools_dir);
    useLocalWinToolchain(clang_update);
    clang_update.step.dependOn(&gclient_sync.step);

    // Create marker file
    const create_marker = addFileWrite(b, v8_dir, ".bootstrap-complete", marker_content);
    create_marker.step.dependOn(&clang_update.step);

    return .{ .step = &create_marker.step, .needs_build = true };
}

const BuiltV8 = struct {
    step: *std.Build.Step,
    libc_v8_path: LazyPath,
    // Directory holding libc_v8.so, set only for shared builds.
    shared_dir: ?LazyPath = null,
};

fn buildV8(
    b: *std.Build,
    v8_dir: []const u8,
    depot_tools_dir: []const u8,
    bootstrapped_v8: V8BootstrapResult,
    target: std.Build.ResolvedTarget,
    gn_args: GnArgs,
    shared_v8: bool,
) !BuiltV8 {
    const io = b.graph.io;
    const v8_dir_lazy_path = b.graph.cwdRelativePath(v8_dir);

    const args_string = try gn_args.asString(b, target);
    // Simple string hashing (djb2 by Dan Bernstein) to ensure unique output directories for different GN args.
    // We use wrapping operators (*% and +%) to avoid overflow panics during hashing.
    var args_hash: u32 = 5381;
    for (args_string) |c| {
        args_hash = args_hash *% 33 +% c;
    }
    const out_dir = b.fmt("out/{s}/{s}_{x}", .{ @tagName(target.result.os.tag), if (gn_args.is_debug) "debug" else "release", args_hash });
    const libc_v8_name = if (target.result.os.tag == .windows) "c_v8.lib" else "libc_v8.a";
    const libc_v8_path = b.fmt("{s}/obj/zig/{s}", .{ out_dir, libc_v8_name });
    const full_libc_v8_lazy_path = v8_dir_lazy_path.path(b, libc_v8_path);

    // Bootstrap marker is shared across profiles, so compare staged sources
    // directly against this profile's libc_v8.a to track freshness per-profile.
    const libc_v8_so_path = b.fmt("{s}/obj/zig/libc_v8.so", .{out_dir});

    const needs_build = bootstrapped_v8.needs_build or blk: {
        const lib_stat = std.Io.Dir.cwd().statFile(io, b.fmt("{s}/{s}", .{ v8_dir, libc_v8_path }), .{}) catch break :blk true;
        for (staged_files) |f| {
            const src_stat = std.Io.Dir.cwd().statFile(io, b.fmt("{s}/{s}", .{ v8_dir, f.dest }), .{}) catch break :blk true;
            if (src_stat.mtime.nanoseconds > lib_stat.mtime.nanoseconds) break :blk true;
        }
        break :blk false;
    };

    // The shared object is relinked whenever the archive it wraps is rebuilt,
    // and whenever it is missing (the archive can be up to date on its own).
    const needs_shared_link = shared_v8 and (needs_build or blk: {
        const so_stat = std.Io.Dir.cwd().statFile(io, b.fmt("{s}/{s}", .{ v8_dir, libc_v8_so_path }), .{}) catch break :blk true;
        const lib_stat = std.Io.Dir.cwd().statFile(io, b.fmt("{s}/{s}", .{ v8_dir, libc_v8_path }), .{}) catch break :blk true;
        break :blk lib_stat.mtime.nanoseconds > so_stat.mtime.nanoseconds;
    });

    const final_step = b.step("build_v8_core", "Build V8 core");
    var last_step: *std.Build.Step = undefined;

    if (needs_build) {
        const gn_run = b.addSystemCommand(&.{
            getDepotToolExePath(b, depot_tools_dir, "gn"),
            "--root=.",
            "--root-target=//zig",
            "--dotfile=zig/.gn",
            "gen",
            out_dir,
        });
        gn_run.setCwd(v8_dir_lazy_path);
        addDepotToolsToPath(gn_run, depot_tools_dir);
        useLocalWinToolchain(gn_run);
        if (builtin.os.tag == .windows) {
            // The arguments span several lines, which cannot be passed through
            // the `gn.bat` wrapper. GN also reads them from `args.gn` in the
            // output directory, so write them there instead.
            const write_gn_args = addFileWrite(b, v8_dir, b.fmt("{s}/args.gn", .{out_dir}), args_string);
            write_gn_args.step.dependOn(bootstrapped_v8.step);
            gn_run.step.dependOn(&write_gn_args.step);
        } else {
            // Windows doesn't have concept of symbol visibility.
            const patch_visibility = b.addSystemCommand(&.{
                "sh", "-c",
                \\f=gni/v8.gni
                \\sed 's/(v8_enable_backtrace || v8_monolithic)/v8_enable_backtrace/' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
                \\grep -q '(is_posix || is_fuchsia) && v8_enable_backtrace)' "$f" || { echo "$f: visibility patch did not apply" >&2; exit 1; }
            });
            patch_visibility.setCwd(v8_dir_lazy_path);
            patch_visibility.step.dependOn(bootstrapped_v8.step);

            var patched: *std.Build.Step = &patch_visibility.step;
            if (target.result.os.tag == .linux and isMuslRequested(target)) {
                // GN has no musl target. Only the default (target) toolchain gets
                // it. In a native build, host tools such as mksnapshot share that
                // toolchain and must run on the glibc build machine, so executables
                // link statically. ANDROID_HOST_MUSL is the only switch for musl in
                // Chromium's libc++ __config_site. The arg defaults to empty, so
                // glibc builds from this checkout are unaffected.
                const patch_musl = b.addSystemCommand(&.{
                    "sh", "-c",
                    \\f=build/config/compiler/BUILD.gn
                    \\grep -q lp_musl_target "$f" && exit 0
                    \\sed -e '/^config("compiler_cpu_abi") {$/,/^}$/s|^  asmflags = cflags$|  if (lp_musl_target != "" \&\& current_toolchain == default_toolchain) {\n    _musl_target = "--target=" + lp_musl_target\n    cflags += [ _musl_target ]\n    ldflags += [ _musl_target, "-static" ]\n    defines += [ "ANDROID_HOST_MUSL" ]\n  }\n  asmflags = cflags|' \
                    \\    -e 's|^config("compiler_cpu_abi") {$|declare_args() {\n  lp_musl_target = ""\n}\n\nconfig("compiler_cpu_abi") {|' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
                    \\grep -q 'defines += \[ "ANDROID_HOST_MUSL" \]' "$f" || { echo "$f: musl patch did not apply" >&2; exit 1; }
                });
                patch_musl.setCwd(v8_dir_lazy_path);
                patch_musl.step.dependOn(patched);
                patched = &patch_musl.step;
            }

            gn_run.addArg(b.fmt("--args={s}", .{args_string}));
            gn_run.step.dependOn(patched);
        }

        const ninja_run = b.addSystemCommand(&.{
            getDepotToolExePath(b, depot_tools_dir, "autoninja"),
            "-C",
            out_dir,
            "c_v8",
        });
        ninja_run.setCwd(v8_dir_lazy_path);
        addDepotToolsToPath(ninja_run, depot_tools_dir);
        useLocalWinToolchain(ninja_run);
        ninja_run.step.dependOn(&gn_run.step);
        final_step.dependOn(&ninja_run.step);
        last_step = &ninja_run.step;
    } else {
        final_step.dependOn(bootstrapped_v8.step);
        last_step = bootstrapped_v8.step;
    }

    if (needs_shared_link) {
        // Chromium's bundled lld is the only linker here that understands the
        // CREL relocations in the archive; resolving them into a shared object
        // is the whole point of this path.
        const link_shared = b.addSystemCommand(&.{
            b.fmt("{s}/third_party/llvm-build/Release+Asserts/bin/clang++", .{v8_dir}),
            "-shared",
            "-fuse-ld=lld",
            "-nostdlib++",
            "-o",
            libc_v8_so_path,
            "-Wl,-soname,libc_v8.so",
        });
        // A LazyPath, not pathFromRoot: a dependency's root is cwd-relative
        // (zig-pkg/...), which doesn't resolve from the v8_dir cwd.
        link_shared.addPrefixedFileArg("-Wl,--version-script=", b.path("build-tools/v8_exports.map"));
        link_shared.addArgs(&.{
            "-Wl,--whole-archive",
            libc_v8_path,
            "-Wl,--no-whole-archive",
            "-lpthread",
            "-ldl",
            "-lm",
        });
        link_shared.setCwd(v8_dir_lazy_path);
        link_shared.step.dependOn(last_step);
        final_step.dependOn(&link_shared.step);
    }

    return BuiltV8{
        .step = final_step,
        .libc_v8_path = full_libc_v8_lazy_path,
        .shared_dir = if (shared_v8) v8_dir_lazy_path.path(b, b.fmt("{s}/obj/zig", .{out_dir})) else null,
    };
}
