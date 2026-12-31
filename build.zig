const std = @import("std");

const assert = std.debug.assert;

const Artifact = struct {
    name: []const u8,
    root: []const u8,
};

const Context = struct {
    builder: *std.Build,
    filters: []const []const u8,
    optimize: std.lang.Optimize,
    steps: Steps,
    target: std.Build.ResolvedTarget,
};

const Steps = struct {
    check: *std.Build.Step,
    continuous_integration: *std.Build.Step,
    drill: *std.Build.Step,
    examples: *std.Build.Step,
    fuzz: *std.Build.Step,
    fuzz_build: *std.Build.Step,
    fuzz_smoke: *std.Build.Step,
    test_all: *std.Build.Step,
    test_fake: *std.Build.Step,
    test_format: *std.Build.Step,
    test_linux: *std.Build.Step,
    test_unit: *std.Build.Step,
    test_windows: *std.Build.Step,
};

const artifact_daemon: Artifact = .{ .name = "nimbled", .root = "src/daemon.zig" };
const artifact_drill: Artifact = .{ .name = "drill", .root = "src/drill.zig" };

const artifact_examples = [_]Artifact{
    .{ .name = "command", .root = "examples/command.zig" },
    .{ .name = "middleware", .root = "examples/middleware.zig" },
    .{ .name = "mouse", .root = "examples/mouse.zig" },
    .{ .name = "remote", .root = "examples/remote.zig" },
    .{ .name = "simple", .root = "examples/simple.zig" },
    .{ .name = "tiling", .root = "examples/tiling.zig" },
    .{ .name = "timer", .root = "examples/timer.zig" },
    .{ .name = "typer", .root = "examples/typer.zig" },
};

const artifact_examples_windows = [_]Artifact{
    .{ .name = "automation", .root = "examples/windows/automation.zig" },
    .{ .name = "chord", .root = "examples/windows/chord.zig" },
    .{ .name = "complex", .root = "examples/windows/complex.zig" },
    .{ .name = "filter", .root = "examples/windows/filter.zig" },
    .{ .name = "group", .root = "examples/windows/group.zig" },
};

const artifact_fake_tests: Artifact = .{ .name = "fake_tests", .root = "src/fake_tests.zig" };
const artifact_fuzz: Artifact = .{ .name = "fuzz", .root = "src/fuzz_tests.zig" };
const artifact_linux_tests: Artifact = .{ .name = "linux_tests", .root = "src/linux_tests.zig" };
const artifact_unit_tests: Artifact = .{ .name = "unit_tests", .root = "src/unit_tests.zig" };

const artifact_windows_tests: Artifact = .{
    .name = "windows_tests",
    .root = "src/windows_tests.zig",
};

const format_paths = [_][]const u8{ "build.zig", "examples", "src" };
const libraries_examples = [_][]const u8{ "gdi32", "shell32", "user32" };
const libraries_module = [_][]const u8{"user32"};
const module_root = "src/nimble.zig";

const supported_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
    .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
};

comptime {
    assert(artifact_examples.len == 8);
    assert(artifact_examples_windows.len == 5);
    assert(format_paths.len == 3);
    assert(supported_targets.len == 2);
}

pub fn build(builder: *std.Build) void {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const filters = builder.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};

    const context = Context{
        .builder = builder,
        .filters = filters,
        .optimize = builder.standardOptimizeOption(.{ .preferred_optimize_mode = null }),
        .steps = steps_declare(builder),
        .target = builder.standardTargetOptions(.{ .whitelist = null, .default_target = .{} }),
    };

    const nimble = builder.addModule("nimble", .{
        .root_source_file = builder.path(module_root),
        .target = context.target,
        .optimize = context.optimize,
    });

    link_platform(nimble, context.target, &libraries_module);

    add_check(&context);
    add_daemon(&context);
    add_drill(&context);
    add_examples(&context);
    add_fake_tests(&context);
    add_format(&context);
    add_fuzz(&context);
    add_linux_tests(&context);
    add_unit_tests(&context);
    add_windows_tests(&context);

    context.steps.continuous_integration.dependOn(context.steps.check);
    context.steps.continuous_integration.dependOn(context.steps.fuzz_smoke);
    context.steps.continuous_integration.dependOn(context.steps.test_all);
}

fn steps_declare(builder: *std.Build) Steps {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const result = Steps{
        .check = builder.step("check", "Compile every artifact for Linux and Windows"),
        .continuous_integration = builder.step("ci", "Run every check, test, and fuzz smoke"),
        .drill = builder.step(
            "drill",
            "Check a Linux host: zig build drill -- <probe|scan|synthesis|observe|grab>",
        ),
        .examples = builder.step("examples", "Build every example"),
        .fuzz = builder.step("fuzz", "Run a fuzzer: zig build fuzz -- <fuzzer> [seed] [events]"),
        .fuzz_build = builder.step("fuzz:build", "Compile the fuzzers without running them"),
        .fuzz_smoke = builder.step("fuzz:smoke", "Run every fuzzer briefly with a fixed seed"),
        .test_all = builder.step("test", "Run every test suite and the format check"),
        .test_fake = builder.step("test:fake", "Run the end to end tests against the fake backend"),
        .test_format = builder.step("test:fmt", "Check that every source file is formatted"),
        .test_linux = builder.step("test:linux", "Run the Linux backend tests on a Linux host"),
        .test_unit = builder.step("test:unit", "Run the unit tests and the tidy check"),
        .test_windows = builder.step(
            "test:windows",
            "Run the Windows backend tests on a Windows host",
        ),
    };

    assert(result.check != result.test_all);
    assert(result.fuzz != result.fuzz_smoke);

    return result;
}

fn module(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    root: []const u8,
) *std.Build.Module {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.endsWith(u8, root, ".zig"));

    const result = context.builder.createModule(.{
        .root_source_file = context.builder.path(root),
        .target = target,
        .optimize = context.optimize,
    });

    link_platform(result, target, &libraries_module);

    return result;
}

fn link_platform(
    root_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    libraries: []const []const u8,
) void {
    assert(libraries.len > 0);
    assert(root_module.resolved_target != null);
    assert(root_module.resolved_target.?.result.os.tag == target.result.os.tag);

    if (target.result.os.tag != .windows) return;

    for (libraries) |library| {
        root_module.linkSystemLibrary(library, .{ .use_pkg_config = .no });
    }
}

fn executable(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact.root, "src/"));

    return context.builder.addExecutable(.{
        .name = artifact.name,
        .root_module = module(context, target, artifact.root),
    });
}

fn example(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact.root, "examples/"));

    const root_module = context.builder.createModule(.{
        .root_source_file = context.builder.path(artifact.root),
        .target = target,
        .optimize = context.optimize,
        .imports = &.{.{ .name = "nimble", .module = module(context, target, module_root) }},
    });

    link_platform(root_module, target, &libraries_examples);

    return context.builder.addExecutable(.{ .name = artifact.name, .root_module = root_module });
}

fn tests(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(context.filters.len < 64);
    assert(std.mem.endsWith(u8, artifact.root, "_tests.zig"));

    return context.builder.addTest(.{
        .name = artifact.name,
        .root_module = module(context, target, artifact.root),
        .filters = context.filters,
    });
}

fn add_check(context: *const Context) void {
    assert(supported_targets.len > 0);
    assert(context.steps.check != context.steps.test_all);

    for (supported_targets) |query| {
        const resolved = context.builder.resolveTargetQuery(query);

        for (&artifact_examples) |*artifact| {
            context.steps.check.dependOn(&example(context, resolved, artifact).step);
        }

        context.steps.check.dependOn(&executable(context, resolved, &artifact_fuzz).step);
        context.steps.check.dependOn(&tests(context, resolved, &artifact_fake_tests).step);
        context.steps.check.dependOn(&tests(context, resolved, &artifact_unit_tests).step);

        if (resolved.result.os.tag == .windows) {
            context.steps.check.dependOn(&tests(context, resolved, &artifact_windows_tests).step);

            for (&artifact_examples_windows) |*artifact| {
                context.steps.check.dependOn(&example(context, resolved, artifact).step);
            }
        } else {
            context.steps.check.dependOn(&executable(context, resolved, &artifact_daemon).step);
            context.steps.check.dependOn(&executable(context, resolved, &artifact_drill).step);
            context.steps.check.dependOn(&tests(context, resolved, &artifact_linux_tests).step);
        }
    }
}

fn add_daemon(context: *const Context) void {
    assert(context.steps.check != context.steps.drill);
    assert(artifact_daemon.root.len > 0);

    if (context.target.result.os.tag != .linux) return;

    context.builder.installArtifact(executable(context, context.target, &artifact_daemon));
}

fn add_drill(context: *const Context) void {
    assert(context.steps.drill != context.steps.check);
    assert(artifact_drill.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .linux) return;

    const run = context.builder.addRunArtifact(executable(context, host, &artifact_drill));

    run.setCwd(context.builder.path("."));
    run.addPassthruArgs();

    context.steps.drill.dependOn(&run.step);
}

fn add_example(context: *const Context, artifact: *const Artifact) void {
    assert(context.steps.examples != context.steps.check);
    assert(artifact.name.len > 0);

    const builder = context.builder;
    const program = example(context, context.target, artifact);
    const install = builder.addInstallArtifact(program, .{});
    const run = builder.addRunArtifact(program);
    const description = builder.fmt("Run the {s} example", .{artifact.name});
    const step = builder.step(builder.fmt("run-{s}", .{artifact.name}), description);

    run.step.dependOn(&install.step);
    step.dependOn(&run.step);

    context.steps.examples.dependOn(&install.step);
}

fn add_examples(context: *const Context) void {
    assert(context.steps.examples != context.steps.check);
    assert(artifact_examples.len > artifact_examples_windows.len);

    for (&artifact_examples) |*artifact| {
        add_example(context, artifact);
    }

    if (context.target.result.os.tag != .windows) return;

    for (&artifact_examples_windows) |*artifact| {
        add_example(context, artifact);
    }
}

fn add_fake_tests(context: *const Context) void {
    assert(context.steps.test_fake != context.steps.test_all);
    assert(artifact_fake_tests.root.len > 0);

    const suite = tests(context, context.builder.graph.host, &artifact_fake_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));

    context.steps.test_fake.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_format(context: *const Context) void {
    assert(format_paths.len > 0);
    assert(context.steps.test_format != context.steps.test_all);

    const format = context.builder.addFmt(.{
        .paths = context.builder.pathList(&format_paths),
        .check = true,
    });

    context.steps.test_format.dependOn(&format.step);
    context.steps.test_all.dependOn(&format.step);
}

fn add_fuzz(context: *const Context) void {
    assert(context.steps.fuzz != context.steps.fuzz_smoke);
    assert(artifact_fuzz.root.len > 0);

    const fuzz = executable(context, context.builder.graph.host, &artifact_fuzz);
    const fuzz_run = context.builder.addRunArtifact(fuzz);
    const fuzz_smoke = context.builder.addRunArtifact(fuzz);

    const fuzz_install = context.builder.addInstallArtifact(fuzz, .{
        .dest_dir = .default,
        .pdb_dir = .default,
        .compiler_rt_dyn_lib_dir = .default,
        .h_dir = .default,
        .implib_dir = .default,
        .dylib_symlinks = null,
        .dest_sub_path = null,
    });

    fuzz_run.setCwd(context.builder.path("."));
    fuzz_run.addPassthruArgs();
    fuzz_smoke.setCwd(context.builder.path("."));
    fuzz_smoke.addArg("smoke");

    context.steps.fuzz.dependOn(&fuzz_run.step);
    context.steps.fuzz_build.dependOn(&fuzz_install.step);
    context.steps.fuzz_smoke.dependOn(&fuzz_smoke.step);
}

fn add_linux_tests(context: *const Context) void {
    assert(context.steps.test_linux != context.steps.test_all);
    assert(artifact_linux_tests.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .linux) return;

    const suite = tests(context, host, &artifact_linux_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_linux.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_unit_tests(context: *const Context) void {
    assert(context.steps.test_unit != context.steps.test_all);
    assert(artifact_unit_tests.root.len > 0);

    const suite = tests(context, context.builder.graph.host, &artifact_unit_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_unit.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_windows_tests(context: *const Context) void {
    assert(context.steps.test_windows != context.steps.test_all);
    assert(artifact_windows_tests.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .windows) return;

    const suite = tests(context, host, &artifact_windows_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_windows.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}
