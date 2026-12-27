const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_linux = target.result.os.tag == .linux;

    // Generate shader module embedding precompiled SPIR-V binaries
    const shader_gen = b.addWriteFiles();
    _ = shader_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/ui_sdf.vert.spv"), "ui_sdf.vert.spv");
    _ = shader_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/ui_sdf.frag.spv"), "ui_sdf.frag.spv");
    const shader_zig = shader_gen.add("shaders.zig",
        \\pub const ui_sdf_vert = @embedFile("ui_sdf.vert.spv");
        \\pub const ui_sdf_frag = @embedFile("ui_sdf.frag.spv");
    );
    const shaders_mod = b.createModule(.{
        .root_source_file = shader_zig,
    });

    // z-graphics RHI module
    const zg_mod = b.createModule(.{
        .root_source_file = b.path("../dependencies/z-graphics/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    });
    zg_mod.link_libc = true;
    zg_mod.addIncludePath(b.path("../dependencies/z-graphics/src/platform"));
    if (is_linux) {
        zg_mod.addCSourceFile(.{
            .file = b.path("../dependencies/z-graphics/src/platform/xdg-shell-protocol.c"),
            .flags = &.{},
        });
        zg_mod.linkSystemLibrary("wayland-client", .{});

        const wayland_header = b.addWriteFiles().add("wayland_all.h",
            \\#include <wayland-client.h>
            \\#include "xdg-shell-client-protocol.h"
        );
        const wayland_c = b.addTranslateC(.{
            .root_source_file = wayland_header,
            .target = target,
            .optimize = optimize,
        });
        wayland_c.addIncludePath(b.path("../dependencies/z-graphics/src/platform"));
        zg_mod.addImport("wayland_c", wayland_c.createModule());
    }

    // Shaders for z-graphics
    const zg_shaders_gen = b.addWriteFiles();
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/basic.vert.spv"), "basic.vert.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/basic.frag.spv"), "basic.frag.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/shader_test.frag.spv"), "shader_test.frag.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/instanced.vert.spv"), "instanced.vert.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/compute.comp.spv"), "compute.comp.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/ui_sdf.vert.spv"), "ui_sdf.vert.spv");
    _ = zg_shaders_gen.addCopyFile(b.path("../dependencies/z-graphics/shaders/ui_sdf.frag.spv"), "ui_sdf.frag.spv");
    const zg_shaders_zig = zg_shaders_gen.add("shaders.zig",
        \\pub const vert = @embedFile("basic.vert.spv");
        \\pub const frag = @embedFile("basic.frag.spv");
        \\pub const shader_test = @embedFile("shader_test.frag.spv");
        \\pub const instanced_vert = @embedFile("instanced.vert.spv");
        \\pub const compute = @embedFile("compute.comp.spv");
        \\pub const ui_sdf_vert = @embedFile("ui_sdf.vert.spv");
        \\pub const ui_sdf_frag = @embedFile("ui_sdf.frag.spv");
    );
    const zg_shaders_mod = b.createModule(.{
        .root_source_file = zg_shaders_zig,
    });
    zg_mod.addImport("shaders", zg_shaders_mod);
    zg_mod.addImport("lib", zg_mod);

    // z-runtime OS-agnostic runtime module
    const zrt_mod = b.createModule(.{
        .root_source_file = b.path("../dependencies/z-runtime/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .link_libc = true,
    });

    // ZUI (Zawra UI language + SoA runtime + R8_Unorm SDF batcher)
    const zui_mod = b.createModule(.{
        .root_source_file = b.path("../zui/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    });
    zui_mod.addIncludePath(b.path("../zui/render"));
    zui_mod.addCSourceFile(.{
        .file = b.path("../zui/render/stb_impl.c"),
        .flags = &.{"-O2"},
    });
    zui_mod.link_libc = true;

    // Host compiler executable to regenerate ZUI Zig sources from .zui files
    const zui_gen_exe = b.addExecutable(.{
        .name = "zui-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("../zui/compiler/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const zui_gen_pairs = [_][2][]const u8{
        .{ "../zui/experimental_ui/zawra_shell.zui", "../zui/experimental_ui/zawra_shell_gen.zig" },
        .{ "../zui/experimental_ui/pages.zui", "../zui/experimental_ui/pages_gen.zig" },
        .{ "../zui/experimental_ui/modals.zui", "../zui/experimental_ui/modals_gen.zig" },
    };

    // Single-process batch invocation with proper Zig cache input/output tracking.
    const zui_gen_step = b.step("zui-gen", "Regenerate ZUI Zig sources from .zui files");
    const run_zui_gen = b.addRunArtifact(zui_gen_exe);
    run_zui_gen.addArgs(&.{ "--types", "../types.zig" });
    const update_zui_sources = b.addUpdateSourceFiles();
    for (zui_gen_pairs) |pair| {
        run_zui_gen.addArg("--pair");
        run_zui_gen.addFileArg(b.path(pair[0]));
        const out_file = run_zui_gen.addOutputFileArg(std.fs.path.basename(pair[1]));
        update_zui_sources.addCopyFileToSource(out_file, pair[1]);
    }
    zui_gen_step.dependOn(&update_zui_sources.step);

    // Syntax + semantic validation step (no file writes) for fast CI/editor checks.
    const zui_check_step = b.step("zui-check", "Validate all .zui files without writing outputs");
    const run_zui_check = b.addRunArtifact(zui_gen_exe);
    run_zui_check.addArgs(&.{ "--check", "--types", "../types.zig" });
    for (zui_gen_pairs) |pair| {
        run_zui_check.addFileArg(b.path(pair[0]));
    }
    zui_check_step.dependOn(&run_zui_check.step);

    // Zawra UI module
    const ui_mod = b.createModule(.{
        .root_source_file = b.path("shell.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    });
    ui_mod.addImport("shaders", shaders_mod);
    ui_mod.addImport("lib", zg_mod);
    ui_mod.addImport("zrt", zrt_mod);
    ui_mod.addImport("zui", zui_mod);
    ui_mod.link_libc = true;

    // Static library libzawra-ui.a
    const ui_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zawra-ui",
        .root_module = ui_mod,
    });
    ui_lib.bundle_compiler_rt = true;
    b.installArtifact(ui_lib);

    // Unit tests
    const unit_tests = b.addTest(.{
        .root_module = ui_mod,
    });
    if (is_linux) {
        unit_tests.root_module.linkSystemLibrary("vulkan", .{});
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Black-box UI & portal specification tests
    const state_mod = b.createModule(.{
        .root_source_file = b.path("state.zig"),
        .target = target,
        .optimize = optimize,
    });
    state_mod.addImport("zrt", zrt_mod);
    state_mod.link_libc = true;

    const state_tests = b.addTest(.{
        .root_module = state_mod,
    });
    const run_state_tests = b.addRunArtifact(state_tests);

    const engine_mod = b.createModule(.{
        .root_source_file = b.path("engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    engine_mod.addImport("zrt", zrt_mod);
    engine_mod.link_libc = true;

    const engine_tests = b.addTest(.{
        .root_module = engine_mod,
    });
    const run_engine_tests = b.addRunArtifact(engine_tests);

    const blackbox_mod = b.createModule(.{
        .root_source_file = b.path("tests/blackbox.zig"),
        .target = target,
        .optimize = optimize,
    });
    blackbox_mod.addImport("state", state_mod);
    blackbox_mod.addImport("zrt", zrt_mod);
    blackbox_mod.link_libc = true;

    const blackbox_tests = b.addTest(.{
        .root_module = blackbox_mod,
    });
    const run_blackbox_tests = b.addRunArtifact(blackbox_tests);

    const renderer_tests_mod = b.createModule(.{
        .root_source_file = b.path("renderer_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    renderer_tests_mod.addImport("zrt", zrt_mod);
    renderer_tests_mod.link_libc = true;

    const renderer_tests = b.addTest(.{
        .root_module = renderer_tests_mod,
    });
    const run_renderer_tests = b.addRunArtifact(renderer_tests);

    const control_socket_mod = b.createModule(.{
        .root_source_file = b.path("control_socket.zig"),
        .target = target,
        .optimize = optimize,
    });
    control_socket_mod.addImport("zrt", zrt_mod);
    control_socket_mod.link_libc = true;

    const control_socket_tests = b.addTest(.{
        .root_module = control_socket_mod,
    });
    const run_control_socket_tests = b.addRunArtifact(control_socket_tests);

    const page_api_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/page.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_page_api_tests = b.addRunArtifact(page_api_tests);

    const frame_sink_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/frame_sink.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_frame_sink_tests = b.addRunArtifact(frame_sink_tests);

    const engine_session_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/session.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_engine_session_tests = b.addRunArtifact(engine_session_tests);

    const test_step = b.step("test", "Run UI unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_blackbox_tests.step);
    test_step.dependOn(&run_page_api_tests.step);
    test_step.dependOn(&run_frame_sink_tests.step);
    test_step.dependOn(&run_engine_session_tests.step);

    const session_tests_mod = b.createModule(.{
        .root_source_file = b.path("state/session.zig"),
        .target = target,
        .optimize = optimize,
    });
    session_tests_mod.addImport("zrt", zrt_mod);
    session_tests_mod.link_libc = true;
    const session_tests = b.addTest(.{
        .root_module = session_tests_mod,
    });
    const run_session_tests = b.addRunArtifact(session_tests);

    const context_menu_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/context_menu.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_context_menu_tests = b.addRunArtifact(context_menu_tests);

    const permissions_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/permissions.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_permissions_tests = b.addRunArtifact(permissions_tests);

    const userscripts_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/userscripts.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_userscripts_tests = b.addRunArtifact(userscripts_tests);

    const print_view_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine/print_view.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_print_view_tests = b.addRunArtifact(print_view_tests);

    const clipboard_tests_mod = b.createModule(.{
        .root_source_file = b.path("state/clipboard.zig"),
        .target = target,
        .optimize = optimize,
    });
    clipboard_tests_mod.addImport("zrt", zrt_mod);
    clipboard_tests_mod.link_libc = true;
    const clipboard_tests = b.addTest(.{
        .root_module = clipboard_tests_mod,
    });
    const run_clipboard_tests = b.addRunArtifact(clipboard_tests);

    const test_headless_step = b.step("test-headless", "Run headless UI unit & blackbox tests without Wayland/Vulkan/shaders");
    test_headless_step.dependOn(&run_state_tests.step);
    test_headless_step.dependOn(&run_engine_tests.step);
    test_headless_step.dependOn(&run_blackbox_tests.step);
    test_headless_step.dependOn(&run_renderer_tests.step);
    test_headless_step.dependOn(&run_control_socket_tests.step);
    test_headless_step.dependOn(&run_session_tests.step);
    test_headless_step.dependOn(&run_context_menu_tests.step);
    test_headless_step.dependOn(&run_permissions_tests.step);
    test_headless_step.dependOn(&run_userscripts_tests.step);
    test_headless_step.dependOn(&run_print_view_tests.step);
    test_headless_step.dependOn(&run_clipboard_tests.step);
    test_headless_step.dependOn(&run_page_api_tests.step);
    test_headless_step.dependOn(&run_frame_sink_tests.step);
    test_headless_step.dependOn(&run_engine_session_tests.step);
}
