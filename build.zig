const std = @import("std");
const AppVersion = @import("src/build/AppVersion.zig");
const app_zon_version = @import("build.zig.zon").version;

// An .app is only a directory tree with an Info.plist, so the build system
// assembles it directly and no Xcode project is involved.
const bundle_name = "Bobrwm.app";
const bundle_contents = bundle_name ++ "/Contents";
const bundle_macos = bundle_contents ++ "/MacOS";

// The window manager and the client ship side by side in Contents/MacOS, so
// their names have to differ by more than case: APFS is case-insensitive by
// default and `Bobrwm` would collide with `bobrwm`. The Homebrew cask
// symlinks the client into PATH as plain `bobrwm`.
const server_exe_name = "Bobrwm";
const cli_exe_name = "bobrwm-cli";

// launchd requires Label to match the plist's basename. src/loginitem.zig
// registers this same name through SMAppService.
const launchd_label = "com.bobrwm.bobrwm";

fn parseLogLevelEnv(raw: []const u8) ?std.log.Level {
    const trimmed = std.mem.trim(u8, raw, &.{ ' ', '\t', '\r', '\n' });
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "trace")) return .debug;

    inline for (comptime std.enums.values(std.log.Level)) |level| {
        if (std.ascii.eqlIgnoreCase(trimmed, @tagName(level))) {
            return level;
        }
    }
    return null;
}

pub fn build(b: *std.Build) !void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
        .os_version_min = .{ .semver = .{ .major = 15, .minor = 0, .patch = 0 } },
    });
    const optimize = b.standardOptimizeOption(.{});
    const app_version = try AppVersion.resolve(b, app_zon_version);
    const version_string = b.fmt("{f}", .{app_version});
    // Process environment is already captured by the build graph; query
    // it directly rather than re-fetching.
    const env = &b.graph.environ_map;

    // Prefer an explicit SDKROOT so Nix sandbox builds can use the SDK path
    // provided by the derivation instead of probing host Xcode via xcrun.
    const sdk_root = if (env.get("SDKROOT")) |raw| blk: {
        const trimmed = std.mem.trim(u8, raw, &.{ ' ', '\t', '\r', '\n' });
        if (trimmed.len == 0) @panic("SDKROOT is empty");
        break :blk trimmed;
    } else blk: {
        // Resolve macOS SDK paths via xcrun (wrapped by Zig stdlib). Hard-fail
        // if the SDK isn't installed; bobrwm is macOS-only so we can't proceed.
        const libc = try std.zig.LibCInstallation.findNative(b.allocator, b.graph.io, .{
            .target = &target.result,
            .environ_map = env,
            .verbose = false,
        });
        const sdk_include_native = libc.sys_include_dir orelse
            @panic("macOS SDK sys_include_dir missing from LibCInstallation");
        // sys_include_dir is `<SDK>/usr/include`.
        break :blk std.fs.path.dirname(std.fs.path.dirname(sdk_include_native) orelse
            @panic("unexpected SDK layout")) orelse
            @panic("unexpected SDK layout");
    };
    const sdk_include = b.fmt("{s}/usr/include", .{sdk_root});
    const sdk_lib = b.fmt("{s}/usr/lib", .{sdk_root});
    const sdk_frameworks = b.fmt("{s}/System/Library/Frameworks", .{sdk_root});
    const sdk_private_frameworks = b.fmt("{s}/System/Library/PrivateFrameworks", .{sdk_root});
    // Nix's SDK is sufficient for Zig and C, but Apple's swiftc needs the SDK
    // from its own selected developer toolchain to locate Swift overlays.
    const swift_sdk_root = env.get("SWIFT_SDKROOT") orelse sdk_root;
    const swift_developer_dir = env.get("SWIFT_DEVELOPER_DIR");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Log level: -Dlog_level=debug, or LOG_LEVEL=debug zig build
    const log_level: ?std.log.Level = b.option(
        std.log.Level,
        "log_level",
        "Log level (debug, info, warn, err)",
    ) orelse if (env.get("LOG_LEVEL")) |raw|
        parseLogLevelEnv(raw)
    else
        null;

    // macOS keys Accessibility grants to a binary's designated requirement.
    // Unsigned builds derive one from the code hash, so each rebuild reads as
    // a new application and drops the grant. Signing against a fixed identity
    // holds the requirement steady. See script/dev-identity.sh.
    const codesign_identity = b.option(
        []const u8,
        "codesign-identity",
        "Code-signing identity to sign installed binaries with",
    );

    const build_options = b.addOptions();
    // std.log.Level can't be serialized directly; pass as backing int.
    const log_level_int: ?u3 = if (log_level) |l| @backingInt(l) else null;
    build_options.addOption(?u3, "log_level_int", log_level_int);
    build_options.addOption([]const u8, "version", version_string);
    const build_options_mod = build_options.createModule();

    const objc_dep = b.dependency("zig_objc", .{ .target = target, .optimize = optimize });
    const objc_mod = objc_dep.module("objc");

    // Pin the Lua version so script semantics don't follow ziglua's default.
    const zlua_dep = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize,
        .lang = .lua55,
    });
    const zlua_mod = zlua_dep.module("zlua");
    const lua_lib = linkedLibrary(zlua_mod);

    // Translate the aggregated C header surface (ApplicationServices,
    // dispatch, pthread, os/lock) once via the build system, replacing
    // the per-file `@cImport` blocks deprecated in Zig 0.16.
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate_c.addSystemIncludePath(.{ .cwd_relative = sdk_include });
    translate_c.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    // macOS umbrella frameworks (ApplicationServices, CoreServices, Carbon)
    // expose their sub-frameworks via nested `Frameworks/` directories.
    // Aro's translate-c does not traverse umbrellas implicitly, so add
    // the relevant nested paths so e.g. `<HIServices/AXUIElement.h>`
    // resolves.
    for ([_][]const u8{
        "ApplicationServices.framework/Frameworks",
        "CoreServices.framework/Frameworks",
        "Carbon.framework/Frameworks",
    }) |sub| {
        translate_c.addSystemFrameworkPath(.{
            .cwd_relative = b.fmt("{s}/{s}", .{ sdk_frameworks, sub }),
        });
    }
    // Aro rejects Apple's nullability annotations on array parameters
    // (e.g. `CGFloat whitePoint[_Nonnull 3]`). These attributes are
    // optimization hints with no semantic effect on translation, so
    // defining them away is safe.
    for ([_][]const u8{
        "-D_Nullable=",
        "-D_Nonnull=",
        "-D_Null_unspecified=",
        "-D__nullable=",
        "-D__nonnull=",
        "-D__null_unspecified=",
    }) |flag| {
        translate_c.defineCMacroRaw(flag[2..]);
    }
    const c_mod = translate_c.createModule();

    // Hand-written extern decls for CGEvent/CGWindow symbols Aro can't
    // translate. Needs `c` itself in scope to reference shared types.
    const cg_extra_mod = b.createModule(.{
        .root_source_file = b.path("src/c/cg_extra.zig"),
        .target = target,
        .optimize = optimize,
    });
    cg_extra_mod.addImport("c", c_mod);

    const app_module_dependencies: AppModuleDependencies = .{
        .build_options = build_options_mod,
        .objc = objc_mod,
        .zlua = zlua_mod,
        .c_mod = c_mod,
        .cg_extra = cg_extra_mod,
        .sdk_include = sdk_include,
        .sdk_lib = sdk_lib,
        .sdk_frameworks = sdk_frameworks,
        .sdk_private_frameworks = sdk_private_frameworks,
    };
    configureAppModule(exe_mod, app_module_dependencies);

    // Match Ghostty's embedding model: Zig emits a static core and Swift owns
    // the final Apple-linker invocation and NSApplication lifecycle.
    const app_lib = b.addLibrary(.{
        .name = "bobrwm-core",
        .linkage = .static,
        .root_module = exe_mod,
        .use_llvm = true,
    });
    app_lib.bundle_compiler_rt = true;
    app_lib.bundle_ubsan_rt = true;

    // Normalize Zig's archive before libtool. Newer Apple tools otherwise drop
    // members whose archive offsets are not aligned to eight bytes.
    const normalize_core = b.addSystemCommand(&.{
        "/bin/sh",
        "-c",
        "/bin/cp \"$1\" \"$2\" && /usr/bin/ranlib \"$2\"",
        "_",
    });
    normalize_core.addFileArg(app_lib.getEmittedBin());
    const normalized_archive = normalize_core.addOutputFileArg("libbobrwm-core-normalized.a");

    // Repack with Apple's libtool, as Ghostty does for its embedded library.
    const repack_core = b.addSystemCommand(&.{ "xcrun", "libtool", "-static" });
    repack_core.addFileArg(normalized_archive);
    repack_core.addArg("-o");
    const app_archive = repack_core.addOutputFileArg("libbobrwm-core.a");

    // Keep the bundled compiler-rt intrinsics Zig needs, but make its libc and
    // libm fallbacks local so the app binds to Apple's optimized libSystem.
    const prefer_libsystem = b.addSystemCommand(&.{"/bin/sh"});
    prefer_libsystem.addFileArg(b.path("script/libsystem-override.sh"));
    prefer_libsystem.addFileArg(app_archive);
    const linked_archive = prefer_libsystem.addOutputFileArg("libbobrwm-core.a");

    // Clang must compile the os_log macro so its __oslogstring metadata reaches
    // Apple's linker unchanged. The object is linked directly into the app.
    const oslog_compile = b.addSystemCommand(&.{
        "clang",
        "-c",
        "-target",
        "arm64-apple-macos15.0",
        "-isysroot",
        sdk_root,
    });
    const oslog_object = oslog_compile.addPrefixedOutputFileArg("-o", "oslog.o");
    oslog_compile.addFileArg(b.path("src/c/oslog.c"));

    const swift_app = b.addSystemCommand(&.{
        "swiftc",
        "-swift-version",
        "5",
        "-target",
        "arm64-apple-macos15.0",
        "-module-name",
        "Bobrwm",
        "-sdk",
        swift_sdk_root,
    });
    if (swift_developer_dir) |developer_dir| {
        swift_app.setEnvironmentVariable("DEVELOPER_DIR", developer_dir);
    }
    if (optimize != .debug) swift_app.addArg("-O");
    // Include paths do not track their contents in the Run cache. Track the
    // ABI files explicitly so header-only edits rebuild the Swift shell.
    swift_app.addPrefixedDirectoryArg("-I", b.path("macos/include"));
    swift_app.addFileInput(b.path("macos/include/bobrwm_ui.h"));
    swift_app.addFileInput(b.path("macos/include/module.modulemap"));
    const app_exe = swift_app.addPrefixedOutputFileArg("-o", server_exe_name);
    swift_app.addFileArg(b.path("macos/src/main.swift"));
    swift_app.addFileArg(b.path("macos/src/Settings.swift"));
    swift_app.addFileArg(b.path("macos/src/MenuBar.swift"));
    swift_app.addFileArg(b.path("macos/src/StatusMenu.swift"));
    swift_app.addFileArg(linked_archive);
    // Not folded into the core archive.
    if (lua_lib) |lib| swift_app.addFileArg(lib.getEmittedBin());
    swift_app.addFileArg(oslog_object);
    for ([_][]const u8{
        "ApplicationServices",
        "CoreGraphics",
        "Carbon",
        "AppKit",
        "CoreFoundation",
        "ServiceManagement",
    }) |framework| {
        swift_app.addArgs(&.{ "-framework", framework });
    }

    installBundleFile(b, app_exe, "Contents/MacOS", server_exe_name);

    // Doc comments on config fields, keybind actions, and client commands are
    // the source of truth for user-facing docs. helpgen extracts them into a
    // generated Zig module that the client prints and webgen exports.
    const help_strings = helpStrings(b);

    // The client links no frameworks at all: it only parses arguments and
    // talks to the daemon over a unix socket. Loading AppKit and friends here
    // would cost every `bobrwm query ...` invocation for nothing.
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_mod.addImport("build_options", build_options_mod);
    cli_mod.addImport("help_strings", help_strings.module);
    cli_mod.addImport("zlua", zlua_mod);

    const cli_exe = b.addExecutable(.{
        .name = cli_exe_name,
        .root_module = cli_mod,
    });

    installBundleArtifact(b, cli_exe);

    installBundleFile(b, bundleInfoPlist(b, app_version), "Contents", "Info.plist");
    // Classic-era type/creator record. LaunchServices no longer needs it, but
    // some tooling still probes for it and it costs eight bytes.
    installBundleFile(b, b.addWriteFiles().add("PkgInfo", "APPL????"), "Contents", "PkgInfo");
    installBundleFile(
        b,
        bundleLaunchAgentPlist(b),
        "Contents/Library/LaunchAgents",
        launchd_label ++ ".plist",
    );

    const sign_step: ?*std.Build.Step = if (codesign_identity) |identity| blk: {
        const step = b.step("codesign", "Code-sign the app bundle");

        // The app takes its identifier from CFBundleIdentifier.
        const sign_app = devCodesign(b, identity);
        sign_app.addFileArg(installBundlePath(b, bundle_name));

        // Nested code must be sealed before the enclosing bundle, otherwise
        // the outer signature covers a helper that is about to change.
        for ([_][3][]const u8{
            .{ bundle_macos, cli_exe_name, "com.bobrwm.cli" },
        }) |entry| {
            const sign_helper = devCodesign(b, identity);
            sign_helper.addArgs(&.{ "--identifier", entry[2] });
            sign_helper.addFileArg(installBundlePath(b, b.fmt("{s}/{s}", .{ entry[0], entry[1] })));
            sign_helper.step.dependOn(b.getInstallStep());
            sign_app.step.dependOn(&sign_helper.step);
        }

        step.dependOn(&sign_app.step);
        b.default_step = step;
        break :blk step;
    } else null;

    // Run the installed bundle rather than the cache artifacts: only the
    // installed copy carries both the signature TCC matches against and the
    // surrounding bundle that gives the process its identity. Exec'ing the
    // binary directly instead of `open`ing the app keeps stdio on the
    // terminal, which the log-driven debugging workflow depends on.
    const run_cmd = std.Build.Step.Run.create(b, "run bobrwm");
    run_cmd.addFileArg(installBundlePath(b, bundle_macos ++ "/" ++ server_exe_name));
    run_cmd.addPassthruArgs();
    run_cmd.has_side_effects = true;
    run_cmd.step.dependOn(sign_step orelse b.getInstallStep());

    const run_step = b.step("run", "Run bobrwm");
    run_step.dependOn(&run_cmd.step);

    // Renders the UI to PNGs without the core, so it can be iterated on without
    // restarting the running window manager.
    const preview_build = b.addSystemCommand(&.{
        "swiftc",
        "-swift-version",
        "5",
        "-target",
        "arm64-apple-macos15.0",
        "-sdk",
        swift_sdk_root,
    });
    if (swift_developer_dir) |developer_dir| {
        preview_build.setEnvironmentVariable("DEVELOPER_DIR", developer_dir);
    }
    const preview_exe = preview_build.addPrefixedOutputFileArg("-o", "bobrwm-ui-preview");
    preview_build.addPrefixedDirectoryArg("-I", b.path("macos/include"));
    preview_build.addFileInput(b.path("macos/include/bobrwm_ui.h"));
    preview_build.addFileInput(b.path("macos/include/module.modulemap"));
    preview_build.addFileArg(b.path("macos/src/StatusMenu.swift"));
    preview_build.addFileArg(b.path("macos/src/Settings.swift"));
    preview_build.addFileArg(b.path("macos/preview/main.swift"));

    const preview_run = std.Build.Step.Run.create(b, "render ui preview");
    preview_run.has_side_effects = true;
    preview_run.addFileArg(preview_exe);
    preview_run.addDirectoryArg(b.path("zig-out/ui-preview"));

    const preview_step = b.step("ui-preview", "Render the menu bar UI to PNGs");
    preview_step.dependOn(&preview_run.step);

    // webgen renders the generated help strings as MDX pages for the
    // website, one generator per page, the way ghostty emits its webdata.
    const docs_step = b.step("docs", "Generate website docs into share/bobrwm/webdata");
    for ([_][]const u8{ "config", "actions", "commands" }) |page| {
        const webgen = b.addExecutable(.{
            .name = b.fmt("webgen_{s}", .{page}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/build/webgen/main_{s}.zig", .{page})),
                .target = b.graph.host,
            }),
        });
        webgen.root_module.addImport("help_strings", help_strings.module);
        const webgen_out = b.addRunArtifact(webgen).captureStdOut(.{});
        docs_step.dependOn(&b.addInstallFile(
            webgen_out,
            b.fmt("share/bobrwm/webdata/{s}.mdx", .{page}),
        ).step);
    }

    // config.zig imports only Zig declarations, so the test module needs
    // no SDK or include wiring.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{
        .name = "config-tests",
        .root_module = test_mod,
    });

    const run_tests = b.addRunArtifact(tests);

    const ipc_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ipc.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const ipc_tests = b.addTest(.{
        .name = "ipc-tests",
        .root_module = ipc_test_mod,
    });

    const run_ipc_tests = b.addRunArtifact(ipc_tests);

    const queue_test_mod = b.createModule(.{
        .root_source_file = b.path("src/spsc_queue.zig"),
        .target = target,
        .optimize = optimize,
    });

    const queue_tests = b.addTest(.{
        .name = "spsc-queue-tests",
        .root_module = queue_test_mod,
    });

    const run_queue_tests = b.addRunArtifact(queue_tests);

    const focus_follows_mouse_test_mod = b.createModule(.{
        .root_source_file = b.path("src/focus_follows_mouse.zig"),
        .target = target,
        .optimize = optimize,
    });

    const focus_follows_mouse_tests = b.addTest(.{
        .name = "focus-follows-mouse-tests",
        .root_module = focus_follows_mouse_test_mod,
    });

    const run_focus_follows_mouse_tests = b.addRunArtifact(focus_follows_mouse_tests);

    const geometry_test_mod = b.createModule(.{
        .root_source_file = b.path("src/geometry.zig"),
        .target = target,
        .optimize = optimize,
    });

    const geometry_tests = b.addTest(.{
        .name = "geometry-tests",
        .root_module = geometry_test_mod,
    });

    const run_geometry_tests = b.addRunArtifact(geometry_tests);

    // Tab detection and tiling are pure Zig (window.zig types only),
    // so their test modules need no SDK or include wiring either.
    const tabgroup_test_mod = b.createModule(.{
        .root_source_file = b.path("src/tabgroup.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tabgroup_tests = b.addTest(.{
        .name = "tabgroup-tests",
        .root_module = tabgroup_test_mod,
    });

    const run_tabgroup_tests = b.addRunArtifact(tabgroup_tests);

    const tiling_test_mod = b.createModule(.{
        .root_source_file = b.path("src/tiling.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tiling_tests = b.addTest(.{
        .name = "tiling-tests",
        .root_module = tiling_test_mod,
    });

    const run_tiling_tests = b.addRunArtifact(tiling_tests);

    const niri_layout_test_mod = b.createModule(.{
        .root_source_file = b.path("src/niri_layout.zig"),
        .target = target,
        .optimize = optimize,
    });

    const niri_layout_tests = b.addTest(.{
        .name = "niri-layout-tests",
        .root_module = niri_layout_test_mod,
    });

    const run_niri_layout_tests = b.addRunArtifact(niri_layout_tests);

    const niri_scroll_test_mod = b.createModule(.{
        .root_source_file = b.path("src/niri_scroll.zig"),
        .target = target,
        .optimize = optimize,
    });

    const niri_scroll_tests = b.addTest(.{
        .name = "niri-scroll-tests",
        .root_module = niri_scroll_test_mod,
    });

    const run_niri_scroll_tests = b.addRunArtifact(niri_scroll_tests);

    const multitouch_test_mod = b.createModule(.{
        .root_source_file = b.path("src/multitouch.zig"),
        .target = target,
        .optimize = optimize,
    });
    multitouch_test_mod.addImport("c", c_mod);

    const multitouch_tests = b.addTest(.{
        .name = "multitouch-tests",
        .root_module = multitouch_test_mod,
    });

    const run_multitouch_tests = b.addRunArtifact(multitouch_tests);

    const state_test_mod = b.createModule(.{
        .root_source_file = b.path("src/state.zig"),
        .target = target,
        .optimize = optimize,
    });

    const state_tests = b.addTest(.{
        .name = "state-tests",
        .root_module = state_test_mod,
    });

    const run_state_tests = b.addRunArtifact(state_tests);

    const statusbar_test_mod = b.createModule(.{
        .root_source_file = b.path("src/statusbar.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureAppModule(statusbar_test_mod, app_module_dependencies);

    const statusbar_tests = b.addTest(.{
        .name = "statusbar-tests",
        .root_module = statusbar_test_mod,
    });

    const run_statusbar_tests = b.addRunArtifact(statusbar_tests);

    // dim.zig draws overlay panels via zig-objc and imports config.zig (needs
    // libc via osutil), so its test module needs the objc import plus AppKit /
    // CoreGraphics linkage and SDK paths, like the swipe test module.
    const dim_test_mod = b.createModule(.{
        .root_source_file = b.path("src/dim.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dim_test_mod.addImport("objc", objc_mod);
    dim_test_mod.linkFramework("AppKit", .{});
    dim_test_mod.linkFramework("CoreGraphics", .{});
    dim_test_mod.linkFramework("CoreFoundation", .{});
    dim_test_mod.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    dim_test_mod.addSystemIncludePath(.{ .cwd_relative = sdk_include });
    dim_test_mod.addLibraryPath(.{ .cwd_relative = sdk_lib });

    const dim_tests = b.addTest(.{
        .name = "dim-tests",
        .root_module = dim_test_mod,
    });

    const run_dim_tests = b.addRunArtifact(dim_tests);

    const logging_test_mod = b.createModule(.{
        .root_source_file = b.path("src/logging.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    logging_test_mod.addCSourceFile(.{ .file = b.path("src/c/oslog.c"), .flags = &.{} });
    logging_test_mod.addSystemIncludePath(.{ .cwd_relative = sdk_include });

    const logging_tests = b.addTest(.{
        .name = "logging-tests",
        .root_module = logging_test_mod,
    });

    const run_logging_tests = b.addRunArtifact(logging_tests);

    // trace.zig is pure Zig over libc (osutil's clock), so no SDK wiring.
    const trace_test_mod = b.createModule(.{
        .root_source_file = b.path("src/trace.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const trace_tests = b.addTest(.{
        .name = "trace-tests",
        .root_module = trace_test_mod,
    });

    const run_trace_tests = b.addRunArtifact(trace_tests);

    // watchdog.zig is pure Zig over libc like trace.zig.
    const watchdog_test_mod = b.createModule(.{
        .root_source_file = b.path("src/watchdog.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const watchdog_tests = b.addTest(.{
        .name = "watchdog-tests",
        .root_module = watchdog_test_mod,
    });

    const run_watchdog_tests = b.addRunArtifact(watchdog_tests);

    // app_queue.zig runs jobs on libdispatch queues; libSystem provides it.
    const app_queue_test_mod = b.createModule(.{
        .root_source_file = b.path("src/app_queue.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app_queue_test_mod.addImport("c", c_mod);
    app_queue_test_mod.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    app_queue_test_mod.addLibraryPath(.{ .cwd_relative = sdk_lib });

    const app_queue_tests = b.addTest(.{
        .name = "app-queue-tests",
        .root_module = app_queue_test_mod,
    });

    const run_app_queue_tests = b.addRunArtifact(app_queue_tests);

    // ipc_transport.zig monitors the listening socket via a libdispatch read source.
    const ipc_transport_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ipc_transport.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ipc_transport_test_mod.addImport("c", c_mod);
    ipc_transport_test_mod.addImport("cg_extra", cg_extra_mod);
    ipc_transport_test_mod.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    ipc_transport_test_mod.addLibraryPath(.{ .cwd_relative = sdk_lib });

    const ipc_transport_tests = b.addTest(.{
        .name = "ipc-transport-tests",
        .root_module = ipc_transport_test_mod,
    });

    const run_ipc_transport_tests = b.addRunArtifact(ipc_transport_tests);

    // The fixture supplies AX entry points; CF ownership uses the real framework.
    const ax_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ax.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ax_test_mod.addImport("c", c_mod);
    ax_test_mod.linkFramework("CoreFoundation", .{});
    ax_test_mod.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    ax_test_mod.addLibraryPath(.{ .cwd_relative = sdk_lib });
    const ax_tests = b.addTest(.{ .name = "ax-tests", .root_module = ax_test_mod });
    const run_ax_tests = b.addRunArtifact(ax_tests);

    // window_server.zig queries the live WindowServer through CoreGraphics;
    // its test skips when no session is available.
    const window_server_test_mod = b.createModule(.{
        .root_source_file = b.path("src/window_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    window_server_test_mod.addImport("c", c_mod);
    window_server_test_mod.addImport("cg_extra", cg_extra_mod);
    window_server_test_mod.linkFramework("CoreGraphics", .{});
    window_server_test_mod.linkFramework("CoreFoundation", .{});
    window_server_test_mod.addSystemFrameworkPath(.{ .cwd_relative = sdk_frameworks });
    window_server_test_mod.addLibraryPath(.{ .cwd_relative = sdk_lib });

    const window_server_tests = b.addTest(.{
        .name = "window-server-tests",
        .root_module = window_server_test_mod,
    });

    const run_window_server_tests = b.addRunArtifact(window_server_tests);

    const swipe_test_mod = b.createModule(.{
        .root_source_file = b.path("src/swipe.zig"),
        .target = target,
        .optimize = optimize,
    });

    const swipe_tests = b.addTest(.{
        .name = "swipe-tests",
        .root_module = swipe_test_mod,
    });

    const run_swipe_tests = b.addRunArtifact(swipe_tests);

    const osutil_tests = b.addTest(.{
        .name = "osutil-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/osutil.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const run_osutil_tests = b.addRunArtifact(osutil_tests);

    const helpgen_tests = b.addTest(.{
        .name = "helpgen-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/helpgen.zig"),
            .target = b.graph.host,
            .link_libc = true,
        }),
    });

    const run_helpgen_tests = b.addRunArtifact(helpgen_tests);

    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_test_mod.addImport("build_options", build_options_mod);
    cli_test_mod.addImport("help_strings", help_strings.module);
    cli_test_mod.addImport("zlua", zlua_mod);

    const cli_tests = b.addTest(.{
        .name = "cli-tests",
        .root_module = cli_test_mod,
    });

    const run_cli_tests = b.addRunArtifact(cli_tests);

    const config_layer_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_layer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const config_layer_tests = b.addTest(.{
        .name = "config-layer-tests",
        .root_module = config_layer_test_mod,
    });

    const run_config_layer_tests = b.addRunArtifact(config_layer_tests);

    const config_apply_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_apply.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const config_apply_tests = b.addTest(.{
        .name = "config-apply-tests",
        .root_module = config_apply_test_mod,
    });

    const run_config_apply_tests = b.addRunArtifact(config_apply_tests);

    const config_lua_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_lua.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    config_lua_test_mod.addImport("zlua", zlua_mod);

    const config_lua_tests = b.addTest(.{
        .name = "config-lua-tests",
        .root_module = config_lua_test_mod,
    });

    const run_config_lua_tests = b.addRunArtifact(config_lua_tests);

    const config_json_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_json.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const config_json_tests = b.addTest(.{
        .name = "config-json-tests",
        .root_module = config_json_test_mod,
    });

    const run_config_json_tests = b.addRunArtifact(config_json_tests);

    const config_load_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_load.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    config_load_test_mod.addImport("zlua", zlua_mod);
    config_load_test_mod.addImport("help_strings", help_strings.module);

    const config_load_tests = b.addTest(.{
        .name = "config-load-tests",
        .root_module = config_load_test_mod,
    });

    const run_config_load_tests = b.addRunArtifact(config_load_tests);

    const animation_test_mod = b.createModule(.{
        .root_source_file = b.path("src/animation.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureAppModule(animation_test_mod, app_module_dependencies);
    const animation_tests = b.addTest(.{ .name = "animation-tests", .root_module = animation_test_mod });
    const run_animation_tests = b.addRunArtifact(animation_tests);

    const ax_writer_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ax_writer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureAppModule(ax_writer_test_mod, app_module_dependencies);
    const ax_writer_tests = b.addTest(.{ .name = "ax-writer-tests", .root_module = ax_writer_test_mod });
    const run_ax_writer_tests = b.addRunArtifact(ax_writer_tests);

    const display_link_test_mod = b.createModule(.{
        .root_source_file = b.path("src/display_link.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureAppModule(display_link_test_mod, app_module_dependencies);
    const display_link_tests = b.addTest(.{ .name = "display-link-tests", .root_module = display_link_test_mod });
    const run_display_link_tests = b.addRunArtifact(display_link_tests);

    const config_watch_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_watch.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureAppModule(config_watch_test_mod, app_module_dependencies);
    const config_watch_tests = b.addTest(.{ .name = "config-watch-tests", .root_module = config_watch_test_mod });
    const run_config_watch_tests = b.addRunArtifact(config_watch_tests);

    const lua_sandbox_test_mod = b.createModule(.{
        .root_source_file = b.path("src/lua_sandbox.zig"),
        .target = target,
        .optimize = optimize,
    });
    lua_sandbox_test_mod.addImport("zlua", zlua_mod);

    const lua_sandbox_tests = b.addTest(.{
        .name = "lua-sandbox-tests",
        .root_module = lua_sandbox_test_mod,
    });

    const run_lua_sandbox_tests = b.addRunArtifact(lua_sandbox_tests);

    const config_format_test_mod = b.createModule(.{
        .root_source_file = b.path("src/config_format.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    config_format_test_mod.addImport("help_strings", help_strings.module);
    config_format_test_mod.addImport("zlua", zlua_mod);

    const config_format_tests = b.addTest(.{
        .name = "config-format-tests",
        .root_module = config_format_test_mod,
    });

    const run_config_format_tests = b.addRunArtifact(config_format_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_ipc_tests.step);
    test_step.dependOn(&run_queue_tests.step);
    test_step.dependOn(&run_focus_follows_mouse_tests.step);
    test_step.dependOn(&run_geometry_tests.step);
    test_step.dependOn(&run_tabgroup_tests.step);
    test_step.dependOn(&run_tiling_tests.step);
    test_step.dependOn(&run_niri_layout_tests.step);
    test_step.dependOn(&run_niri_scroll_tests.step);
    test_step.dependOn(&run_multitouch_tests.step);
    test_step.dependOn(&run_state_tests.step);
    test_step.dependOn(&run_statusbar_tests.step);
    test_step.dependOn(&run_dim_tests.step);
    test_step.dependOn(&run_logging_tests.step);
    test_step.dependOn(&run_trace_tests.step);
    test_step.dependOn(&run_watchdog_tests.step);
    test_step.dependOn(&run_app_queue_tests.step);
    test_step.dependOn(&run_ipc_transport_tests.step);
    test_step.dependOn(&run_ax_tests.step);
    test_step.dependOn(&run_window_server_tests.step);
    test_step.dependOn(&run_swipe_tests.step);
    test_step.dependOn(&run_osutil_tests.step);
    test_step.dependOn(&run_helpgen_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_config_format_tests.step);
    test_step.dependOn(&run_lua_sandbox_tests.step);
    test_step.dependOn(&run_config_layer_tests.step);
    test_step.dependOn(&run_config_apply_tests.step);
    test_step.dependOn(&run_config_lua_tests.step);
    test_step.dependOn(&run_config_json_tests.step);
    test_step.dependOn(&run_config_load_tests.step);
    test_step.dependOn(&run_animation_tests.step);
    test_step.dependOn(&run_ax_writer_tests.step);
    test_step.dependOn(&run_display_link_tests.step);
    test_step.dependOn(&run_config_watch_tests.step);
    // Running the generator itself catches doc lookups broken by renamed
    // containers or fields, which the unit tests cannot see.
    test_step.dependOn(&help_strings.run.step);
}

/// Run helpgen and expose its output as the `help_strings` module.
///
/// Adapted from ghostty-org/ghostty `src/build/HelpStrings.zig` @ b1c264163.
/// Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors.
/// MIT License, see LICENSES/ghostty.txt.
fn helpStrings(b: *std.Build) HelpStrings {
    const exe = b.addExecutable(.{
        .name = "helpgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/helpgen.zig"),
            .target = b.graph.host,
            // config.zig links against libc through its osutil import.
            .link_libc = true,
        }),
    });
    const help_run = b.addRunArtifact(exe);

    // Generated Zig files have to end with .zig
    const wf = b.addWriteFiles();
    const output = wf.addCopyFile(help_run.captureStdOut(.{}), "help_strings.zig");
    return .{
        .module = b.createModule(.{ .root_source_file = output }),
        .run = help_run,
    };
}

const HelpStrings = struct {
    module: *std.Build.Module,
    run: *std.Build.Step.Run,
};

/// The library `module` links, or null before ziglua's lazy fetch completes
/// (where `Dependency.artifact` would panic).
fn linkedLibrary(module: *std.Build.Module) ?*std.Build.Step.Compile {
    for (module.link_objects.items) |link_object| switch (link_object) {
        .other_step => |compile| return compile,
        else => {},
    };
    return null;
}

const AppModuleDependencies = struct {
    build_options: *std.Build.Module,
    objc: *std.Build.Module,
    zlua: *std.Build.Module,
    c_mod: *std.Build.Module,
    cg_extra: *std.Build.Module,
    sdk_include: []const u8,
    sdk_lib: []const u8,
    sdk_frameworks: []const u8,
    sdk_private_frameworks: []const u8,
};

/// Wire modules that compile the Zig core to the same platform imports and
/// frameworks. Swift remains in the final app link, so Zig tests do not need
/// to compile the native application shell.
fn configureAppModule(module: *std.Build.Module, dependencies: AppModuleDependencies) void {
    module.addImport("build_options", dependencies.build_options);
    module.addImport("objc", dependencies.objc);
    module.addImport("zlua", dependencies.zlua);
    module.addImport("c", dependencies.c_mod);
    module.addImport("cg_extra", dependencies.cg_extra);

    module.linkFramework("ApplicationServices", .{});
    module.linkFramework("CoreGraphics", .{});
    module.linkFramework("Carbon", .{});
    module.linkFramework("AppKit", .{});
    module.linkFramework("CoreFoundation", .{});
    module.linkFramework("ServiceManagement", .{});

    module.addSystemFrameworkPath(.{ .cwd_relative = dependencies.sdk_frameworks });
    module.addSystemFrameworkPath(.{ .cwd_relative = dependencies.sdk_private_frameworks });
    module.addSystemIncludePath(.{ .cwd_relative = dependencies.sdk_include });
    module.addLibraryPath(.{ .cwd_relative = dependencies.sdk_lib });
}

fn installBundleArtifact(b: *std.Build, artifact: *std.Build.Step.Compile) void {
    b.getInstallStep().dependOn(&b.addInstallArtifact(artifact, .{
        .dest_dir = .{ .override = .{ .custom = bundle_macos } },
    }).step);
}

fn installBundleFile(
    b: *std.Build,
    source: std.Build.LazyPath,
    sub_dir: []const u8,
    dest_name: []const u8,
) void {
    const dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/{s}", .{ bundle_name, sub_dir }) };
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(source, dir, dest_name).step);
}

fn installBundlePath(b: *std.Build, sub_path: []const u8) std.Build.LazyPath {
    const install_prefix: std.Build.LazyPath = .{
        .relative = .{ .base = .install_prefix },
    };
    return install_prefix.path(b, sub_path);
}

fn bundleInfoPlist(b: *std.Build, version: std.SemanticVersion) std.Build.LazyPath {
    // Both version keys must be dotted integers. The pre-release and build
    // metadata that AppVersion carries for `--version` would make
    // LaunchServices reject them, so they get the numeric triple only.
    const short_version = b.fmt("{d}.{d}.{d}", .{ version.major, version.minor, version.patch });

    return b.addWriteFiles().add("Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
        \\  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleDevelopmentRegion</key>
        \\    <string>en</string>
        \\    <key>CFBundleExecutable</key>
        \\    <string>{[server]s}</string>
        \\    <key>CFBundleIdentifier</key>
        \\    <string>com.bobrwm.bobrwm</string>
        \\    <key>CFBundleInfoDictionaryVersion</key>
        \\    <string>6.0</string>
        \\    <key>CFBundleName</key>
        \\    <string>BobrWM</string>
        \\    <key>CFBundleDisplayName</key>
        \\    <string>BobrWM</string>
        \\    <key>CFBundlePackageType</key>
        \\    <string>APPL</string>
        \\    <key>CFBundleShortVersionString</key>
        \\    <string>{[version]s}</string>
        \\    <key>CFBundleVersion</key>
        \\    <string>{[version]s}</string>
        \\    <key>LSMinimumSystemVersion</key>
        \\    <string>15.0</string>
        \\    <key>LSUIElement</key>
        \\    <true/>
        \\</dict>
        \\</plist>
        \\
    , .{ .server = server_exe_name, .version = short_version }));
}

/// LaunchAgent registered via SMAppService, which is what keeps launchd
/// supervising the process so a crash gets restarted.
fn bundleLaunchAgentPlist(b: *std.Build) std.Build.LazyPath {
    return b.addWriteFiles().add(launchd_label ++ ".plist", std.fmt.comptimePrint(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
        \\  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>Label</key>
        \\    <string>{[label]s}</string>
        \\    <!-- Bundle-relative, so registration survives the app moving.
        \\         Only honoured for plists installed via SMAppService. -->
        \\    <key>BundleProgram</key>
        \\    <string>Contents/MacOS/{[server]s}</string>
        \\    <key>RunAtLoad</key>
        \\    <true/>
        \\    <!-- Come back from a crash, but stay down after the user quits
        \\         from the menu bar. -->
        \\    <key>KeepAlive</key>
        \\    <dict>
        \\        <key>SuccessfulExit</key>
        \\        <false/>
        \\        <key>Crashed</key>
        \\        <true/>
        \\    </dict>
        \\    <key>LimitLoadToSessionType</key>
        \\    <string>Aqua</string>
        \\    <key>ProcessType</key>
        \\    <string>Interactive</string>
        \\</dict>
        \\</plist>
        \\
    , .{ .label = launchd_label, .server = server_exe_name }));
}

fn devCodesign(b: *std.Build, identity: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{
        "codesign",
        "--force",
        "--sign",
        identity,
        // A self-signed identity has no timestamp authority, and the hardened
        // runtime blocks lldb without get-task-allow. Both are release-only
        // concerns.
        "--timestamp=none",
    });
    // The argument list never changes, but its input does.
    run.has_side_effects = true;
    return run;
}
