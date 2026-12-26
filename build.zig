const std = @import("std");

pub fn build(b: *std.Build) void {
    const F = std.Target.x86.Feature;

    var query: std.Target.Query = .{
        .cpu_arch = .x86,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.i686 },
    };

    // No FPU/SIMD state anywhere: a thread context is the integer registers
    // and EFLAGS, nothing else.
    for ([_]F{ .x87, .mmx, .sse, .sse2 }) |f| query.cpu_features_sub.addFeature(@backingInt(f));
    query.cpu_features_add.addFeature(@backingInt(F.soft_float));
    const target = b.resolveTargetQuery(query);

    const optimize = b.option(std.lang.Optimize, "optimize", "Optimization mode (default: safe)") orelse .safe;
    const salt = b.option([]const u8, "salt", "Changes the build ID without changing behaviour") orelse "";
    const journal_mb = b.option(u32, "journal-mb", "Size of the history journal in MiB (default 512)") orelse 512;
    const opts = b.addOptions();
    opts.addOption([]const u8, "salt", salt);
    opts.addOption(u32, "journal_mb", journal_mb);

    const exe = b.addExecutable(.{
        .name = "kernel.elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .red_zone = false,
            .stack_protector = false,
            .omit_frame_pointer = false,
            .strip = false,
            .pic = false,
        }),
        .use_llvm = true,
        .use_lld = true,
    });

    exe.root_module.addOptions("build_options", opts);
    exe.setLinkerScript(b.path("linker.ld"));
    exe.build_id = .sha1;
    exe.link_gc_sections = true;
    b.installArtifact(exe);
}
