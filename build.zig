const std = @import("std");

const SourceLists = struct {
    srcs: [][]const u8,
    srcs_cxx: [][]const u8,
};

const LibspdmConfig = struct {
    includes: [][]const u8,
    defines: [][]const u8,
};

const TargetConfig = struct {
    os_define: []const u8,
    is_unix: bool,
    arch_name: []const u8,
    arch_define: []const u8,
    arch_bits: []const u8,
    arch_flags: []const []const u8,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const source_root = b.option(
        std.Build.LazyPath,
        "sources",
        "NVIDIA open-gpu-kernel-module sources path",
    ) orelse @panic("Specify the sources path using the `-Dsources` option");
    const include_build_stamp = b.option(
        bool,
        "build-stamp",
        "Include a volatile timestamp in generated NVRM_ID (disabled by default to preserve cache hits)",
    ) orelse false;

    const target_cfg = getTargetConfig(target.result) orelse
        @panic("Unsupported target for nv-kernel.o build");
    const sources = parseSourcesMk(b, source_root) catch @panic("Failed to parse src/nvidia/srcs.mk");
    const libspdm = parseLibspdmMk(b, source_root) catch @panic("Failed to parse openspdm.mk");
    const exports = parseExportsLinkCommand(b, source_root) catch @panic("Failed to parse exports_link_command.txt");
    const ver_mk_path = source_root.path(b, "version.mk").getPath(b);
    const version = readMakeVar(b, ver_mk_path, "NVIDIA_NVID_VERSION") catch
        @panic("Failed to read NVIDIA_NVID_VERSION");
    const extra = readMakeVar(b, ver_mk_path, "NVIDIA_NVID_EXTRA") catch "";

    const write_files = b.addWriteFiles();
    const version_h = write_files.add("version.h", b.fmt("#define NVIDIA_VERSION \"{s}\"\n", .{version}));
    const nvid_string = write_files.add(
        "g_nvid_string.c",
        makeNvidString(b, target_cfg.arch_name, version, extra, optimize, include_build_stamp),
    );
    const generated_dir = version_h.dirname();

    const nv_kernel_raw = compileNvKernel(
        b,
        target,
        optimize,
        target_cfg,
        source_root,
        sources,
        libspdm,
        exports,
        generated_dir,
        nvid_string,
    );
    const objcopy_output = objcopyProcessing(b, nv_kernel_raw, "nv-kernel.o");
    const install_obj = b.addInstallBinFile(objcopy_output, "nv-kernel.o");

    b.addNamedLazyPath("nv-kernel.o", objcopy_output);
    b.getInstallStep().dependOn(&install_obj.step);
}

fn compileNvKernel(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    target_cfg: TargetConfig,
    source_root: std.Build.LazyPath,
    sources: SourceLists,
    libspdm: LibspdmConfig,
    exports: [][]const u8,
    generated_dir: std.Build.LazyPath,
    nvid_string: std.Build.LazyPath,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = false,
        .pic = false,
        .red_zone = false,
        .omit_frame_pointer = false,
        .error_tracing = false,
        .code_model = .kernel,
    });
    addIncludePathsToModule(mod, b, source_root, generated_dir, libspdm.includes);

    const c_flags = makeCFlags(b, source_root, optimize, target_cfg, libspdm.defines, false);
    mod.addCSourceFiles(.{
        .root = source_root.path(b, "src/nvidia"),
        .files = sources.srcs,
        .flags = c_flags,
        .language = .c,
    });
    if (sources.srcs_cxx.len != 0) {
        const cxx_flags = makeCFlags(b, source_root, optimize, target_cfg, libspdm.defines, true);
        mod.addCSourceFiles(.{
            .root = source_root.path(b, "src/nvidia"),
            .files = sources.srcs_cxx,
            .flags = cxx_flags,
            .language = .cpp,
        });
    }
    mod.addCSourceFile(.{
        .file = nvid_string,
        .flags = &.{"--std=gnu11"},
        .language = .c,
    });

    const obj = b.addObject(.{
        .name = "nv-kernel",
        .root_module = mod,
        .use_llvm = true,
    });
    obj.link_function_sections = true;
    obj.link_data_sections = true;
    obj.link_gc_sections = true;
    obj.setLinkerScript(source_root.path(b, "src/nvidia/nv-kernel.ld"));

    for (exports) |symbol| obj.forceUndefinedSymbol(symbol);

    return obj;
}

fn objcopyProcessing(b: *std.Build, obj: *std.Build.Step.Compile, output: []const u8) std.Build.LazyPath {
    // 'zig objcopy' don't support such options, so use system 'objcopy'
    const run = b.addSystemCommand(&.{
        "objcopy",
        "--localize-symbol=memset",
        "--localize-symbol=memcpy",
        "--remove-section=.note.gnu.property",
    });
    run.addArtifactArg(obj);
    run.setName("objcopy");

    return run.addOutputFileArg(output);
}

fn addIncludePathsToModule(
    mod: *std.Build.Module,
    b: *std.Build,
    source_root: std.Build.LazyPath,
    generated_dir: std.Build.LazyPath,
    libspdm_includes: [][]const u8,
) void {
    const static_includes = [_][]const u8{
        "src/nvidia/kernel/inc",
        "src/nvidia/interface",
        "src/common/sdk/nvidia/inc",
        "src/common/sdk/nvidia/inc/hw",
        "src/nvidia/arch/nvalloc/common/inc",
        "src/nvidia/arch/nvalloc/common/inc/gsp",
        "src/nvidia/arch/nvalloc/common/inc/deprecated",
        "src/nvidia/arch/nvalloc/unix/include",
        "src/nvidia/inc",
        "src/nvidia/inc/os",
        "src/common/shared/inc",
        "src/common/inc",
        "src/common/uproc/os/libos-v2.0.0/include",
        "src/common/uproc/os/common/include",
        "src/common/inc/swref",
        "src/common/inc/swref/published",
        "src/nvidia/generated",
        "src/common/nvswitch/kernel/inc",
        "src/common/nvswitch/interface",
        "src/common/nvswitch/common/inc",
        "src/common/inc/displayport",
        "src/common/nvlink/interface",
        "src/common/nvlink/inband/interface",
        "src/nvidia/src/mm/uvm/interface",
        "src/nvidia/inc/libraries",
        "src/nvidia/src/libraries",
        "src/nvidia/inc/kernel",
        "src/common/mbedtls/3.6.2/include",
        "src/common/mbedtls/3.6.2/nvidia",
    };

    for (static_includes) |include_path| {
        mod.addIncludePath(source_root.path(b, include_path));
    }
    for (libspdm_includes) |include_path| {
        mod.addIncludePath(source_root.path(b, "src/nvidia").path(b, include_path));
    }
    mod.addIncludePath(generated_dir);
}

fn makeCFlags(
    b: *std.Build,
    source_root: std.Build.LazyPath,
    optimize: std.builtin.OptimizeMode,
    target_cfg: TargetConfig,
    libspdm_defines: [][]const u8,
    is_cpp: bool,
) []const []const u8 {
    var flags = std.ArrayList([]const u8).empty;
    flags.appendSlice(b.allocator, &.{
        "-Wall",
        "-fno-strict-aliasing",
        "-Wformat=2",
        "-Wno-unused-parameter",
        "-include",
        source_root.path(b, "src/common/sdk/nvidia/inc/cpuopsys.h").getPath(b),
        "-Werror-implicit-function-declaration",
        "-Wwrite-strings",
        "-Wundef",
        "-fno-common",
        "-ffreestanding",
        "-D_LANGUAGE_C",
        "-D__NO_CTYPE",
        "-DNVRM",
        "-DLOCK_VAL_ENABLED=0",
        "-DPORT_ATOMIC_64_BIT_SUPPORTED=1",
        "-DPORT_IS_KERNEL_BUILD=1",
        "-DPORT_IS_CHECKED_BUILD=0",
        "-DPORT_MODULE_atomic=1",
        "-DPORT_MODULE_core=1",
        "-DPORT_MODULE_cpu=1",
        "-DPORT_MODULE_crypto=1",
        "-DPORT_MODULE_debug=1",
        "-DPORT_MODULE_memory=1",
        "-DPORT_MODULE_safe=1",
        "-DPORT_MODULE_string=1",
        "-DPORT_MODULE_sync=1",
        "-DPORT_MODULE_thread=1",
        "-DPORT_MODULE_time=1",
        "-DPORT_MODULE_util=1",
        "-DPORT_MODULE_example=0",
        "-DPORT_MODULE_mmio=0",
        "-DRS_STANDALONE=0",
        "-DRS_STANDALONE_TEST=0",
        "-DRS_COMPATABILITY_MODE=1",
        "-DRS_PROVIDES_API_STATE=0",
        "-DNV_CONTAINERS_NO_TEMPLATES",
        "-DINCLUDE_NVLINK_LIB",
        "-DINCLUDE_NVSWITCH_LIB",
        "-DNV_PRINTF_STRINGS_ALLOWED=1",
        "-DNV_ASSERT_FAILED_USES_STRINGS=1",
        "-DPORT_ASSERT_FAILED_USES_STRINGS=1",
        "-DMBEDTLS_USER_CONFIG_FILE=<nvrm_mbedtls_config.h>",
        b.fmt("-D{s}", .{target_cfg.os_define}),
        b.fmt("-D{s}", .{target_cfg.arch_define}),
        b.fmt("-DNV_ARCH_BITS={s}", .{target_cfg.arch_bits}),
        if (is_cpp) "--std=gnu++11" else "--std=gnu11",
    }) catch @panic("OOM");

    if (target_cfg.is_unix) {
        flags.append(b.allocator, "-DNV_UNIX") catch @panic("OOM");
    }

    if (optimize == .Debug) {
        flags.appendSlice(b.allocator, &.{ "-DDEBUG=1", "-gsplit-dwarf" }) catch @panic("OOM");
    }

    for (target_cfg.arch_flags) |flag| flags.append(b.allocator, flag) catch @panic("OOM");
    for (libspdm_defines) |define| flags.append(b.allocator, b.fmt("-D{s}", .{define})) catch @panic("OOM");

    return flags.toOwnedSlice(b.allocator) catch @panic("OOM");
}

fn makeNvidString(
    b: *std.Build,
    arch_name: []const u8,
    version: []const u8,
    extra: []const u8,
    optimize: std.builtin.OptimizeMode,
    include_build_stamp: bool,
) []const u8 {
    const build_type = switch (optimize) {
        .Debug => "Debug Build",
        else => "Release Build",
    };
    const user = b.graph.env_map.get("USER") orelse "unknown";
    const host = b.graph.env_map.get("HOSTNAME") orelse "unknown";
    const extra_suffix = if (std.mem.trim(u8, extra, " \t").len == 0)
        ""
    else
        b.fmt("  {s}", .{std.mem.trim(u8, extra, " \t")});
    const build_stamp = if (include_build_stamp)
        b.fmt("  {d}", .{std.time.timestamp()})
    else
        "";

    return b.fmt(
        \\const char NVRM_ID[] = "nvidia id: NVIDIA UNIX Open Kernel Module for {s}  {s}  {s}{s}  ({s}@{s}){s}";
        \\const char *const pNVRM_ID = NVRM_ID + 11;
        \\
    , .{ arch_name, version, build_type, extra_suffix, user, host, build_stamp });
}

fn parseSourcesMk(b: *std.Build, source_root: std.Build.LazyPath) !SourceLists {
    const allocator = b.allocator;
    const file_path = source_root.path(b, "src/nvidia/srcs.mk");
    const contents = try std.fs.cwd().readFileAlloc(allocator, file_path.getPath(b), 2 * 1024 * 1024);

    var srcs = std.ArrayList([]const u8).empty;
    var srcs_cxx = std.ArrayList([]const u8).empty;

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (parseAppendLine(line, "SRCS")) |value| {
            try srcs.append(allocator, value);
            continue;
        }
        if (parseAppendLine(line, "SRCS_CXX")) |value| {
            try srcs_cxx.append(allocator, value);
        }
    }

    return .{
        .srcs = try srcs.toOwnedSlice(allocator),
        .srcs_cxx = try srcs_cxx.toOwnedSlice(allocator),
    };
}

fn parseLibspdmMk(b: *std.Build, source_root: std.Build.LazyPath) !LibspdmConfig {
    const allocator = b.allocator;
    const file_path = source_root.path(b, "src/nvidia/src/libraries/libspdm/nvidia/openspdm.mk");
    const contents = try std.fs.cwd().readFileAlloc(
        allocator,
        file_path.getPath(b),
        512 * 1024,
    );
    var includes = std.ArrayList([]const u8).empty;
    var defines = std.ArrayList([]const u8).empty;

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (parseAppendLine(line, "LIBSPDM_INCLUDES")) |value| {
            try includes.append(allocator, expandLibspdmVars(b, value));
            continue;
        }
        if (parseAppendLine(line, "LIBSPDM_DEFINES")) |value| {
            try defines.append(allocator, stripQuotes(expandLibspdmVars(b, value)));
        }
    }

    return .{
        .includes = try includes.toOwnedSlice(allocator),
        .defines = try defines.toOwnedSlice(allocator),
    };
}

fn parseExportsLinkCommand(b: *std.Build, source_root: std.Build.LazyPath) ![][]const u8 {
    const allocator = b.allocator;
    const file_path = source_root.path(b, "src/nvidia/exports_link_command.txt");
    const contents = try std.fs.cwd().readFileAlloc(
        allocator,
        file_path.getPath(b),
        128 * 1024,
    );
    var args = std.ArrayList([]const u8).empty;

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        const prefix = "--undefined=";
        if (!std.mem.startsWith(u8, line, prefix)) {
            return error.InvalidExportsLinkCommand;
        }
        try args.append(allocator, line[prefix.len..]);
    }
    return args.toOwnedSlice(allocator);
}

fn expandLibspdmVars(b: *std.Build, input: []const u8) []const u8 {
    const with_source_dir = replaceVar(b, input, "$(LIBSPDM_SOURCE_DIR)", "src/libraries/libspdm");
    return replaceVar(b, with_source_dir, "$(LIBSPDM_VERSION)", "3.5.0");
}

fn replaceVar(b: *std.Build, haystack: []const u8, needle: []const u8, replacement: []const u8) []const u8 {
    return std.mem.replaceOwned(u8, b.allocator, haystack, needle, replacement) catch
        @panic("Out of memory while expanding variables");
}

fn stripQuotes(input: []const u8) []const u8 {
    return std.mem.trim(u8, input, "\"");
}

fn parseAppendLine(line: []const u8, variable: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, variable)) return null;
    var rest = line[variable.len..];
    rest = std.mem.trimLeft(u8, rest, " \t");
    if (!std.mem.startsWith(u8, rest, "+=")) return null;
    rest = std.mem.trimLeft(u8, rest[2..], " \t");
    if (rest.len == 0) return null;
    return rest;
}

fn readMakeVar(b: *std.Build, path: []const u8, key: []const u8) ![]const u8 {
    const allocator = b.allocator;
    const contents = try std.fs.cwd().readFileAlloc(allocator, path, 16 * 1024);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = line[key.len..];
        rest = std.mem.trimLeft(u8, rest, " \t");
        if (!std.mem.startsWith(u8, rest, "=")) continue;
        return std.mem.trim(u8, rest[1..], " \t");
    }
    return error.NotFound;
}

fn getTargetConfig(target: std.Target) ?TargetConfig {
    const os_define, const needs_unix_personality = switch (target.os.tag) {
        .freestanding => .{ "NV_LINUX", true },
        .linux => .{ "NV_LINUX", false },
        .freebsd => .{ "NV_BSD", false },
        .solaris => .{ "NV_SUNOS", false },
        else => return null,
    };

    return switch (target.cpu.arch) {
        .x86_64 => .{
            .os_define = os_define,
            .is_unix = needs_unix_personality,
            .arch_name = "x86_64",
            .arch_define = "NV_X86_64",
            .arch_bits = "64",
            .arch_flags = &.{
                "-msoft-float",
                "-mno-red-zone",
                "-mcmodel=kernel",
                "-mno-mmx",
                "-mno-sse",
                "-mno-sse2",
                "-mno-3dnow",
                "-fno-jump-tables",
            },
        },
        .aarch64 => .{
            .os_define = os_define,
            .is_unix = needs_unix_personality,
            .arch_name = "aarch64",
            .arch_define = "NV_AARCH64",
            .arch_bits = "64",
            .arch_flags = &.{
                "-mgeneral-regs-only",
                "-march=armv8-a",
                "-mstrict-align",
                "-ffixed-x18",
            },
        },
        .riscv64 => .{
            .os_define = os_define,
            .is_unix = needs_unix_personality,
            .arch_name = "riscv64",
            .arch_define = "NV_RISCV64",
            .arch_bits = "64",
            .arch_flags = &.{
                "-march=rv64imac_zicsr_zifencei",
                "-mabi=lp64",
                "-mcmodel=medany",
                "-mno-relax",
            },
        },
        else => null,
    };
}

fn pathExists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

fn assertPathExists(path: []const u8) !void {
    try std.fs.cwd().access(path, .{});
}

fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    const term = try child.spawnAndWait();
    switch (term) {
        .Exited => |code| if (code != 0) return error.CommandFailed,
        else => return error.CommandFailed,
    }
}
