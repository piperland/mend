const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("mend", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "mend",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mend", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the mend CLI");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run all unit, integration, compatibility, property, and regression tests");

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    const test_files = [_][]const u8{
        "tests/integration.zig",
        "tests/compatibility.zig",
        "tests/property.zig",
        "tests/regression.zig",
        "tests/fuzz.zig",
    };

    for (test_files) |tf| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(tf),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "mend", .module = mod },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const fuzz_exe = b.addExecutable(.{
        .name = "mend-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mend", .module = mod },
            },
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    run_fuzz.addPassthruArgs();
    const fuzz_step = b.step("fuzz", "Run reproducible seeded fuzzing campaign");
    fuzz_step.dependOn(&run_fuzz.step);

    const bench_exe = b.addExecutable(.{
        .name = "mend-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mend", .module = mod },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run native Zig benchmarks");
    bench_step.dependOn(&run_bench.step);

    const examples_step = b.step("examples", "Build and run documentation examples");
    const example_files = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "example-quickstart", .path = "examples/quickstart.zig" },
        .{ .name = "example-streaming", .path = "examples/streaming.zig" },
    };
    for (example_files) |ex| {
        const ex_exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(ex.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "mend", .module = mod },
                },
            }),
        });
        examples_step.dependOn(&b.addRunArtifact(ex_exe).step);
    }
}
