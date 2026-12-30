const std = @import("std");
const zeldi_build = @import("zeldi");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // the host the cells run on, always as prod builds it, so the e2e times
    // what serves the feeds.
    const zeldi = b.dependency("zeldi", .{ .target = target, .optimize = .ReleaseSafe });
    b.installArtifact(zeldi.artifact("zeldi"));

    const spongebob = buildFeed(b, zeldi, "spongebob", "cells/main.zig");
    const porch = buildFeed(b, zeldi, "porch", "cells/porch.zig");
    const front = zeldi_build.addCell(b, zeldi, "feeds-front", b.path("cells/front.zig"));
    const cells_step = b.step("cells", "build the cells");
    for ([_]struct { []const u8, std.Build.LazyPath }{ .{ "spongebob", spongebob }, .{ "feeds-front", front }, .{ "porch", porch } }) |cell| {
        const install = b.addInstallFileWithDir(cell[1], .{ .custom = "cells" }, b.fmt("{s}.wasm", .{cell[0]}));
        cells_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }

    const test_step = b.step("test", "run the unit tests and the e2e test");
    test_step.dependOn(cells_step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("cells/tests.zig"),
        .target = target,
        .optimize = optimize,
    }) })).step);

    const e2e = b.addExecutable(.{ .name = "feeds-e2e", .root_module = b.createModule(.{
        .root_source_file = b.path("test/e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "harness", .module = b.createModule(.{ .root_source_file = b.path("test/harness.zig") }) }},
    }) });
    const run_e2e = b.addRunArtifact(e2e);
    run_e2e.addArtifactArg(zeldi.artifact("zeldi"));
    run_e2e.addFileArg(spongebob);
    run_e2e.addFileArg(b.path("testdata/jetstream.ndjson"));
    run_e2e.addFileArg(front);
    test_step.dependOn(&run_e2e.step);
    b.step("e2e", "boot zeldi with the feeds on the jetstream fixture").dependOn(&run_e2e.step);
}
fn buildFeed(b: *std.Build, zeldi: *std.Build.Dependency, name: []const u8, source: []const u8) std.Build.LazyPath {
    const cell = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .mutable_globals, .nontrapping_fptoint }),
            }),
            .optimize = .ReleaseFast,
            .strip = true,
            .imports = &.{.{ .name = "zeldi", .module = zeldi.module("zeldi") }},
        }),
    });
    if (std.mem.eql(u8, name, "porch")) {
        const zat = b.dependency("zat", .{ .target = cell.root_module.resolved_target.?, .optimize = .ReleaseFast });
        cell.root_module.addImport("zat", zat.module("zat"));
    }
    cell.entry = .disabled;
    cell.rdynamic = true;
    cell.stack_size = if (std.mem.eql(u8, name, "porch")) 256 * 1024 else 64 * 1024;
    const stamp = b.addRunArtifact(zeldi.artifact("stamp"));
    stamp.addFileArg(cell.getEmittedBin());
    return stamp.addOutputFileArg(b.fmt("{s}.wasm", .{name}));
}
