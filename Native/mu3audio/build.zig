const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const win32 = b.dependency("win32", .{}).module("win32");

    const module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("win32", win32);
    module.linkSystemLibrary("kernel32", .{});
    module.linkSystemLibrary("ole32", .{});
    module.linkSystemLibrary("ntdll", .{});
    module.linkSystemLibrary("cfgmgr32", .{});

    const library = b.addLibrary(.{
        .name = "mu3audio",
        .linkage = .dynamic,
        .root_module = module,
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(library, .{
        .implib_dir = .disabled,
    }).step);
}
