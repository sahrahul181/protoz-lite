const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Runtime module (`pb_rt`)
    const pb_rt = b.addModule("pb_rt", .{
        .root_source_file = b.path("pb_rt.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Code generator CLI (`pb_gen`)
    const pb_gen = b.addExecutable(.{
        .name = "pb_gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pb_gen.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(pb_gen);

    // Generate `telemetry.pb.zig` from `example/telemetry.proto`
    const gen_cmd = b.addRunArtifact(pb_gen);
    gen_cmd.addFileArg(b.path("example/telemetry.proto"));
    gen_cmd.addArgs(&.{ "--rt", "pb_rt", "--strip-enum-prefix", "--out" });
    const telemetry_pb_zig = gen_cmd.addOutputFileArg("telemetry.pb.zig");

    const telemetry_pb = b.createModule(.{
        .root_source_file = telemetry_pb_zig,
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pb_rt", .module = pb_rt },
        },
    });

    // Example executable (`zig build run`)
    const example_exe = b.addExecutable(.{
        .name = "example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("example/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pb_rt", .module = pb_rt },
                .{ .name = "telemetry_pb", .module = telemetry_pb },
            },
        }),
    });
    b.installArtifact(example_exe);

    const run_cmd = b.addRunArtifact(example_exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the telemetry example");
    run_step.dependOn(&run_cmd.step);

    // Tests (`zig build test`)
    const example_tests = b.addTest(.{
        .root_module = example_exe.root_module,
    });
    const run_tests = b.addRunArtifact(example_tests);
    const test_step = b.step("test", "Run example tests");
    test_step.dependOn(&run_tests.step);
}
