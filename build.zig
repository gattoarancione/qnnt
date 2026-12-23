const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The C and C++ examples keep _Atomic uint64_t counters. On a target with no lock-free
    // 8-byte atomic -- riscv32, where x86-32 and arm32 both have one -- clang still emits
    // correct code, as a libatomic call, but warns about the cost, and -Werror turns that
    // warning into a build failure. The counters are meant to count past four billion, so
    // the answer is to accept the libatomic call rather than narrow them.
    const wide_atomics_lock_free = target.result.ptrBitWidth() >= 64;
    const c_flags: []const []const u8 = if (wide_atomics_lock_free)
        &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" }
    else
        &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-atomic-alignment" };
    const cpp_flags: []const []const u8 = if (wide_atomics_lock_free)
        &.{ "-std=c++20", "-Wall", "-Wextra", "-Werror" }
    else
        &.{ "-std=c++20", "-Wall", "-Wextra", "-Werror", "-Wno-atomic-alignment" };

    // Public, so a package depending on qnnt gets the library with its TOLD import and
    // version already wired: b.dependency("qnnt", .{ ... }).module("qnnt").
    const qnnt_lib_mod = b.addModule("qnnt", .{
        .root_source_file = b.path("lib/qnnt.zig"),
        .target = target,
        .optimize = optimize,
            // libc is required, not incidental. Two things depend on it and both failed
            // silently on Linux without it, while macOS masked the problem by always
            // linking libSystem:
            //   * `configureFromEnvironment` uses getenv, and `builtin.link_libc` is a
            //     property of the MODULE being compiled -- a C program linking libc does
            //     not make it true inside this library;
            //   * std.Thread uses pthreads with libc and a raw-clone path without it, and
            //     that path tripped an alignment assert on aarch64-linux at the first
            //     spawnWorker, aborting qnnt_init outright.
            .link_libc = true,
    });

    // The TOLD codec, a git submodule at deps/told (`git submodule update --init`). It began
    // as qnnt's TLD and is a project of its own now; qnnt uses its Zig module directly, its
    // frame layout for the C callbacks, and its C library for everything else.
    const told_dep = b.dependency("told", .{ .target = target, .optimize = optimize });
    const told_include = told_dep.path("include");
    qnnt_lib_mod.addImport("told", told_dep.module("told"));

    // qnnt's version, read from build.zig.zon so it is declared once.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    qnnt_lib_mod.addOptions("build_options", build_options);

    // Glob matching and the '/'-segment tree, shared by the console tools so qnnt-ls and
    // qnnt-cat cannot disagree about what a pattern means -- what one lists must be what
    // the other subscribes to.

    // Buffered stdout for the tools: their output is data for a pipe, and std.debug.print
    // goes to stderr.
    const stdout_mod = b.createModule(.{
        .root_source_file = b.path("src/stdout.zig"),
        .target = target,
        .optimize = optimize,
    });

    const qnnt_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "qnnt",
        .root_module = qnnt_lib_mod,
    });

    b.installArtifact(qnnt_lib);

    // Speaking HTTP over a socket, minus anything device-specific: a connect with a real
    // deadline, and decoding a chunked response. Shared by the UGV and DIRIGERA examples,
    // which talk to two different small embedded web servers and need the same three
    // things.
    const wire_mod = b.createModule(.{
        .root_source_file = b.path("examples/net/wire.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // socket, connect, fcntl, getsockopt
    });

    // -- the IKEA DIRIGERA chain ------------------------------------------------------
    //
    // No fake here either, and for the same reason as the UGV: the risk in this example is
    // a command reaching a real light in someone's home, which a simulator cannot
    // exercise. What IS offline-testable is every parser, and those carry the tests.

    // TLS through OpenSSL, because Zig 0.16's std client cannot talk to this hub: the hub
    // is TLS 1.2 with an ECDSA certificate, and std offers only ECDHE_RSA suites for 1.2.
    // See the header of examples/dirigera/tls_openssl.zig. Path-provided, the same way the
    // Qt examples take -Dqt=.
    const openssl_path = b.option(
        []const u8,
        "dirigera-openssl",
        "Path to an OpenSSL installation, e.g. /opt/homebrew/opt/openssl@3 (needed for the dirigera step)",
    );

    const dirigera_tls_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/tls_openssl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dirigera_tls_mod.addImport("wire", wire_mod);
    if (openssl_path) |prefix| {
        dirigera_tls_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include" }) });
        dirigera_tls_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        dirigera_tls_mod.linkSystemLibrary("ssl", .{});
        dirigera_tls_mod.linkSystemLibrary("crypto", .{});
    }

    // HTTPS to the hub, with the chain verified against IKEA's embedded root.
    const dirigera_https_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/https.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dirigera_https_mod.addImport("wire", wire_mod);
    dirigera_https_mod.addImport("tls_openssl", dirigera_tls_mod);

    // The hub's vocabulary: device types, attributes, and what it will accept.
    const dirigera_hub_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/hub.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Enough of RFC 6455 to listen to the hub's push stream.
    const dirigera_ws_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/ws.zig"),
        .target = target,
        .optimize = optimize,
    });

    const dirigera_step = b.step("dirigera", "Build the IKEA DIRIGERA bridge");

    // The topic payload types, shared with the C++ station through a golden frame.
    const dirigera_frames_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/frames.zig"),
        .target = target,
        .optimize = optimize,
    });
    dirigera_frames_mod.addImport("qnnt", qnnt_lib_mod);

    // The pairing exchange. No imports of its own -- it drives HTTP through a function the
    // caller supplies -- which is what lets its whole state machine be tested without
    // OpenSSL, a hub, or a finger on the hub's button.
    const dirigera_pair_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/pair.zig"),
        .target = target,
        .optimize = optimize,
    });

    const dirigera_bridge_mod = b.createModule(.{
        .root_source_file = b.path("examples/dirigera/bridge.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dirigera_bridge_mod.addImport("https", dirigera_https_mod);
    dirigera_bridge_mod.addImport("hub", dirigera_hub_mod);
    dirigera_bridge_mod.addImport("ws", dirigera_ws_mod);
    dirigera_bridge_mod.addImport("frames", dirigera_frames_mod);
    dirigera_bridge_mod.addImport("pair", dirigera_pair_mod);
    dirigera_bridge_mod.addImport("qnnt", qnnt_lib_mod);
    dirigera_bridge_mod.linkLibrary(qnnt_lib);

    if (openssl_path) |prefix| {
        dirigera_bridge_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        dirigera_bridge_mod.linkSystemLibrary("ssl", .{});
        dirigera_bridge_mod.linkSystemLibrary("crypto", .{});
    }

    const dirigera_bridge = b.addExecutable(.{
        .name = "dirigera-bridge",
        .root_module = dirigera_bridge_mod,
    });

    if (openssl_path == null) {
        // A clear message rather than a wall of linker errors.
        const explain = b.addFail(
            "the dirigera example needs OpenSSL: pass -Ddirigera-openssl=/path " ++
                "(e.g. /opt/homebrew/opt/openssl@3). Zig 0.16's std TLS client cannot " ++
                "handshake with the hub -- see examples/dirigera/tls_openssl.zig.",
        );
        dirigera_step.dependOn(&explain.step);
    } else {
        b.installArtifact(dirigera_bridge);
        dirigera_step.dependOn(&b.addInstallArtifact(dirigera_bridge, .{}).step);
    }

    // -- the UGV Beast chain ----------------------------------------------------------
    //
    // No fake here, unlike the LiDAR and camera chains: the robot is the only thing that
    // can be driven, and a fake that accepted drive commands and did nothing would be a
    // worse test than none. The bridge talks to the real robot over HTTP.

    // Socket.IO over its long-polling transport. Separate from the protocol module because
    // it knows nothing about robots -- it would serve any Socket.IO server.
    const ugv_sio_mod = b.createModule(.{
        .root_source_file = b.path("examples/ugv/sio.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ugv_sio_mod.addImport("wire", wire_mod);

    // The robot's own command and telemetry vocabulary, read from GET /config.
    const ugv_beast_mod = b.createModule(.{
        .root_source_file = b.path("examples/ugv/beast.zig"),
        .target = target,
        .optimize = optimize,
    });
    ugv_beast_mod.addImport("sio", ugv_sio_mod);

    const ugv_step = b.step("ugv", "Build the UGV Beast bridge, and the GUI with -Dqt=...");

    const ugv_mjpeg_mod = b.createModule(.{
        .root_source_file = b.path("examples/ugv/mjpeg.zig"),
        .target = target,
        .optimize = optimize,
    });

    const ugv_bridge_mod = b.createModule(.{
        .root_source_file = b.path("examples/ugv/bridge.zig"),
        .target = target,
        .optimize = optimize,
    });
    ugv_bridge_mod.addImport("sio", ugv_sio_mod);
    ugv_bridge_mod.addImport("beast", ugv_beast_mod);
    ugv_bridge_mod.addImport("qnnt", qnnt_lib_mod);
    ugv_bridge_mod.addImport("wire", wire_mod);
    // The MJPEG reader: its own module because it is pure byte handling with tests of its
    // own, and the bridge is the only thing here that does network I/O for video.
    ugv_bridge_mod.addImport("mjpeg", ugv_mjpeg_mod);
    ugv_bridge_mod.linkLibrary(qnnt_lib);

    const ugv_bridge = b.addExecutable(.{ .name = "ugv-bridge", .root_module = ugv_bridge_mod });
    b.installArtifact(ugv_bridge);
    ugv_step.dependOn(&b.addInstallArtifact(ugv_bridge, .{}).step);

    // The ZED example is 64-bit only, and unlike the rest of the tree that is not an
    // oversight. Its shared-memory region places 64-bit atomics at fixed offsets so two
    // processes can agree on them, and a 32-bit CPU has no lock-free 64-bit atomic -- the
    // Atomic64 used everywhere else cannot stand in, because its fallback carries a lock
    // byte and so changes the layout both ends have to agree on. Fixing it properly means
    // redesigning the handoff (a seqlock over two 32-bit halves, say), which is a decision
    // about that protocol rather than part of making the library portable. The ZED SDK it
    // bridges ships for x86-64 and aarch64 only in any case.
    const zed_supported = target.result.ptrBitWidth() >= 64;

    // The camera-to-driver handoff. Its own module because both ends use it and neither
    // owns it: the fake writes, the driver reads.
    const zed_shm_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/shm.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // open, ftruncate, mmap
    });

    // The depth-camera chain's shared vocabulary, the analogue of examples/lidar/scan.zig.
    const zed_frame_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/frame.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const zed_driver_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/zed.zig"),
        .target = target,
        .optimize = optimize,
    });
    zed_driver_mod.addImport("frame", zed_frame_mod);
    zed_frame_mod.addImport("shm", zed_shm_mod);

    const zed_world_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/world.zig"),
        .target = target,
        .optimize = optimize,
    });
    zed_world_mod.addImport("frame", zed_frame_mod);

    const zed_step = b.step("zed", "Build the fake ZED camera, the bridge, and the viewer with -Dqt=...");

    // The fake camera: no qnnt at all, exactly like the LiDAR fakes. It speaks the framing
    // in zed.zig and nothing else.
    const fake_zed_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/fake_zed.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fake_zed_mod.addImport("frame", zed_frame_mod);
    fake_zed_mod.addImport("zed", zed_driver_mod);
    fake_zed_mod.addImport("world", zed_world_mod);
    fake_zed_mod.addImport("shm", zed_shm_mod);

    const fake_zed = b.addExecutable(.{ .name = "fake-zed", .root_module = fake_zed_mod });
    if (zed_supported) {
        b.installArtifact(fake_zed);
        zed_step.dependOn(&b.addInstallArtifact(fake_zed, .{}).step);
    }

    // The bridge: the driver on one side, qnnt topics on the other.
    const camera_mod = b.createModule(.{
        .root_source_file = b.path("examples/zed/camera.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    camera_mod.addImport("frame", zed_frame_mod);
    camera_mod.addImport("zed", zed_driver_mod);
    camera_mod.addImport("shm", zed_shm_mod);
    camera_mod.addImport("qnnt", qnnt_lib_mod);
    camera_mod.linkLibrary(qnnt_lib);

    const camera_sensor = b.addExecutable(.{ .name = "camera-sensor", .root_module = camera_mod });
    if (zed_supported) {
        b.installArtifact(camera_sensor);
        zed_step.dependOn(&b.addInstallArtifact(camera_sensor, .{}).step);
    }

    // The REAL camera's producer, in place of the fake: reads a ZED over UVC and fills the
    // same shared region. Objective-C against AVFoundation, so macOS only and opt-in --
    // and it produces no depth, because depth is the ZED SDK's and there is no ZED SDK for
    // macOS. See the header of examples/zed/zed_uvc.m.
    // The REAL camera's producer, in place of the fake: reads a ZED and fills the same
    // shared region. One flag, because which API to use is not the caller's business --
    // AVFoundation on macOS, V4L2 on Linux, and neither produces depth, because depth is the
    // ZED SDK's and the SDK needs an NVIDIA GPU. See the headers of zed_uvc.m and zed_v4l2.c.
    if (b.option(bool, "camera", "Build the real-camera producer for this platform (macOS or Linux)") orelse false) {
        const Producer = struct { name: []const u8, src: []const u8, frameworks: bool };
        const producer: ?Producer = switch (target.result.os.tag) {
            .macos => .{ .name = "zed-uvc", .src = "examples/zed/zed_uvc.m", .frameworks = true },
            .linux => .{ .name = "zed-v4l2", .src = "examples/zed/zed_v4l2.c", .frameworks = false },
            else => null,
        };

        if (producer) |prod| {
            const mod = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            mod.addCSourceFile(.{
                .file = b.path(prod.src),
                .flags = if (prod.frameworks)
                    &.{ "-fobjc-arc", "-Wall", "-Wextra" }
                else
                    &.{ "-std=c11", "-Wall", "-Wextra" },
            });
            if (prod.frameworks) {
                for ([_][]const u8{ "AVFoundation", "Foundation", "CoreMedia", "CoreVideo" }) |fw| {
                    mod.linkFramework(fw, .{});
                }
            }

            const exe = b.addExecutable(.{ .name = prod.name, .root_module = mod });
            b.installArtifact(exe);
            zed_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
        } else {
            std.debug.print(
                "-Dcamera: no real-camera producer for {s}. macOS captures with AVFoundation\n" ++
                    "and Linux with V4L2; on anything else the producer would be the ZED SDK,\n" ++
                    "which is also where depth comes from.\n",
                .{@tagName(target.result.os.tag)},
            );
        }
    }


    // TOLD's C ABI, built here from the submodule's source, both ways: static for C/C++
    // callers that link, shared for anything that loads it at runtime -- Python's `told`
    // package does. qnnt's own C library leaves these exports to it (see below), as TOLD's
    // build intends for a library that hands TOLD frames to its callers.
    const told_c_mod = b.createModule(.{
        .root_source_file = told_dep.path("src/told_c.zig"),
        .target = target,
        .optimize = optimize,
    });

    var told_static: *Build.Step.Compile = undefined;
    var told_dynamic: *Build.Step.Compile = undefined;
    for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
        const lib = b.addLibrary(.{
            .linkage = linkage,
            .name = "told",
            .root_module = told_c_mod,
        });
        lib.installHeader(told_dep.path("include/told.h"), "told.h");
        lib.installHeader(told_dep.path("include/told.hpp"), "told.hpp");
        b.installArtifact(lib);
        if (linkage == .static) told_static = lib else told_dynamic = lib;
    }

    // The full node C ABI: lifecycle, publishing and both subscription modes. A frame
    // callback hands out a told_frame, so this takes TOLD's frame layout (`told_abi`) and
    // nothing more: the told_* functions are libtold's, and C callers link both.
    const qnnt_c_mod = b.createModule(.{
        .root_source_file = b.path("lib/qnnt_c.zig"),
        .target = target,
        .optimize = optimize,
        // Same reason as qnnt_lib_mod above: getenv and pthreads.
        .link_libc = true,
    });
    qnnt_c_mod.addImport("told_abi", told_dep.module("told_abi"));
    qnnt_c_mod.addImport("told", told_dep.module("told"));
    qnnt_c_mod.addOptions("build_options", build_options);

    var qnnt_c_static: *Build.Step.Compile = undefined;
    var qnnt_c_dynamic: *Build.Step.Compile = undefined;
    for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
        const lib = b.addLibrary(.{
            .linkage = linkage,
            .name = "qnnt_c",
            .root_module = qnnt_c_mod,
        });
        lib.installHeader(b.path("include/qnnt.h"), "qnnt.h");
        lib.installHeader(told_dep.path("include/told.h"), "told.h");
        lib.installHeader(told_dep.path("include/told.hpp"), "told.hpp");
        b.installArtifact(lib);
        if (linkage == .static) qnnt_c_static = lib else qnnt_c_dynamic = lib;
    }

    // ---------------------------------------------------------------- the lidar example
    //
    // A fake RS-LiDAR-16 in Zig publishing at the rate the real one transmits, and a
    // Qt/QML viewer that renders the point cloud. `zig build lidar` builds the sensor; add
    // -Dqt=... and it builds the viewer too, which needs Qt Quick rather than only Core.
    const lidar_step = b.step("lidar", "Build the fake LiDAR sensor, and the viewer with -Dqt=...");

    // The driver is its own module, imported by both the fake sensor and the bridge, so
    // the MSOP layout has exactly one definition. It depends on nothing from qnnt: a
    // sensor driver has no business knowing about the transport that carries its output.
    // Shared vocabulary first: both drivers produce these types, so a consumer written
    // against one works with the other.
    const scan_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/scan.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // The synthetic room, shared by both fakes so the two sensors are comparable.
    const scene_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/scene.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const rs16_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/rs16.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    rs16_mod.addImport("scan", scan_mod);

    const helios_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/helios32.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    helios_mod.addImport("scan", scan_mod);
    // Only for the test that proves the two formats are not interchangeable.
    helios_mod.addImport("rs16", rs16_mod);

    // The fake sensor: no qnnt at all, just UDP. It pretends to be hardware.
    const fake_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/fake_rs16.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fake_mod.addImport("rs16", rs16_mod);
    fake_mod.addImport("scan", scan_mod);
    fake_mod.addImport("scene", scene_mod);
    const fake_rs16 = b.addExecutable(.{ .name = "fake-rs16", .root_module = fake_mod });
    b.installArtifact(fake_rs16);
    lidar_step.dependOn(&b.addInstallArtifact(fake_rs16, .{}).step);

    // The second device: twice the packet rate through the same pipeline.
    const fake_helios_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/fake_helios32.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fake_helios_mod.addImport("helios32", helios_mod);
    fake_helios_mod.addImport("scan", scan_mod);
    fake_helios_mod.addImport("scene", scene_mod);
    const fake_helios = b.addExecutable(.{ .name = "fake-helios32", .root_module = fake_helios_mod });
    b.installArtifact(fake_helios);
    lidar_step.dependOn(&b.addInstallArtifact(fake_helios, .{}).step);

    // The bridge: driver in, TOLD topic out.
    const lidar_mod = b.createModule(.{
        .root_source_file = b.path("examples/lidar/sensor.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lidar_mod.addImport("qnnt", qnnt_lib_mod);
    lidar_mod.addImport("rs16", rs16_mod);
    lidar_mod.addImport("helios32", helios_mod);
    lidar_mod.addImport("scan", scan_mod);
    const lidar_sensor = b.addExecutable(.{ .name = "lidar-sensor", .root_module = lidar_mod });
    lidar_sensor.root_module.linkLibrary(qnnt_lib);
    b.installArtifact(lidar_sensor);
    lidar_step.dependOn(&b.addInstallArtifact(lidar_sensor, .{}).step);

    const mesh_step = b.step("mesh", "Build the interop mesh nodes (examples/mesh/)");

    // The Qt interface proposal, built only when told where Qt is. Qt is not a dependency
    // of qnnt and `zig build test` must work without it, so this is opt-in rather than
    // detected: -Dqt=/path/to/Qt/6.10.3/macos (a kit directory containing lib/ and
    // libexec/moc). moc runs over the header, since it declares QObject classes.
    if (b.option([]const u8, "qt", "Path to a Qt kit, enabling the qt-demo step")) |qt_path| {
        const moc = b.addSystemCommand(&.{b.pathJoin(&.{ qt_path, "libexec", "moc" })});
        moc.addArgs(&.{"-I"});
        moc.addDirectoryArg(b.path("include"));
        moc.addArgs(&.{"-I"});
        moc.addDirectoryArg(told_include);
        moc.addFileArg(b.path("include/qnnt_qt.hpp"));
        moc.addArg("-o");
        const moc_out = moc.addOutputFileArg("moc_qnnt_qt.cpp");

        // The example declares its own QObject in the .cpp and includes the moc output at
        // the bottom, which is the usual pattern for a single-file Qt program. That needs a
        // second moc run, and its output directory on the include path.
        const moc_demo = b.addSystemCommand(&.{b.pathJoin(&.{ qt_path, "libexec", "moc" })});
        moc_demo.addArgs(&.{"-I"});
        moc_demo.addDirectoryArg(b.path("include"));
        moc_demo.addArgs(&.{"-I"});
        moc_demo.addDirectoryArg(told_include);
        moc_demo.addFileArg(b.path("examples/qt_demo.cpp"));
        moc_demo.addArg("-o");
        const demo_moc_out = moc_demo.addOutputFileArg("qt_demo.moc");

        const qt_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        });
        qt_mod.addCSourceFile(.{
            .file = b.path("examples/qt_demo.cpp"),
            // No -Werror here: the flags Qt's own headers want are its business, not ours.
            .flags = &.{ "-std=c++20", "-Wall" },
        });
        qt_mod.addCSourceFile(.{ .file = moc_out, .flags = &.{"-std=c++20"} });
        qt_mod.addIncludePath(b.path("include"));
        qt_mod.addIncludePath(demo_moc_out.dirname());
        qt_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "include" }) });
        qt_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib" }) });

        // Qt ships frameworks on macOS and plain libraries everywhere else, and the two
        // spellings are not interchangeable -- asking for a system library that is a
        // framework fails the link rather than being ignored.
        if (target.result.os.tag == .macos) {
            qt_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib", "QtCore.framework", "Headers" }) });
            qt_mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib" }) });
            qt_mod.linkFramework("QtCore", .{});
        } else {
            qt_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "include", "QtCore" }) });
            qt_mod.linkSystemLibrary("Qt6Core", .{});
        }
        qt_mod.linkLibrary(qnnt_c_static);
        qt_mod.linkLibrary(told_static);
        qt_mod.addIncludePath(told_include);

        const qt_demo = b.addExecutable(.{ .name = "qt-demo", .root_module = qt_mod });
        b.installArtifact(qt_demo);

        const run_qt_demo = b.addRunArtifact(qt_demo);
        const qt_step = b.step("qt-demo", "Build and run the Qt interface example (needs -Dqt=...)");
        qt_step.dependOn(&run_qt_demo.step);

        // The cross-language pairs. Each is two processes, so a step runs only the Qt half
        // -- start the Python side in another terminal.
        //
        //   qt-telemetry : Qt packs a struct, examples/telemetry_receiver.py unpacks it
        //   qt-receiver  : examples/telemetry_sender.py packs it, Qt unpacks it
        const qt_examples = [_]struct {
            name: []const u8,
            src: []const u8,
            step: []const u8,
            help: []const u8,
            quick: bool, // needs Qt Quick, not only Qt Core
        }{
            .{
                .name = "mesh-qt",
                .src = "examples/mesh/node_qt.cpp",
                .step = "mesh-qt",
                .help = "Build the Qt node of the interop mesh (needs -Dqt=...)",
                .quick = false,
            },
            .{
                .name = "lidar-viewer",
                .src = "examples/lidar/viewer.cpp",
                .step = "lidar-viewer",
                .help = "Build the Qt/QML LiDAR viewer (needs -Dqt=...)",
                .quick = true,
            },
            .{
                .name = "dirigera-home",
                .src = "examples/dirigera/home.cpp",
                .step = "dirigera-home",
                .help = "Build the Qt/QML DIRIGERA control station (needs -Dqt=...)",
                .quick = true,
            },
            .{
                .name = "ugv-pilot",
                .src = "examples/ugv/pilot.cpp",
                .step = "ugv-pilot",
                .help = "Build the Qt/QML UGV Beast control station (needs -Dqt=...)",
                .quick = true,
            },
            .{
                .name = "camera-viewer",
                .src = "examples/zed/viewer.cpp",
                .step = "camera-viewer",
                .help = "Build the Qt/QML depth camera viewer (needs -Dqt=...)",
                .quick = true,
            },
            .{
                .name = "can-station",
                .src = "examples/can/station.cpp",
                .step = "can-station",
                .help = "Build the Qt/QML CAN mesh station (needs -Dqt=...)",
                .quick = true,
            },
        };

        for (qt_examples) |ex| {
            // Each declares its own QObject in the .cpp and includes the moc output at the
            // bottom, so each needs its own moc run.
            const ex_moc = b.addSystemCommand(&.{b.pathJoin(&.{ qt_path, "libexec", "moc" })});
            ex_moc.addArgs(&.{"-I"});
            ex_moc.addDirectoryArg(b.path("include"));
            ex_moc.addArgs(&.{"-I"});
            ex_moc.addDirectoryArg(told_include);
            ex_moc.addFileArg(b.path(ex.src));
            ex_moc.addArg("-o");
            const ex_moc_out = ex_moc.addOutputFileArg(b.fmt("{s}.moc", .{std.fs.path.stem(ex.src)}));

            const ex_mod = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = true,
            });
            ex_mod.addCSourceFile(.{ .file = b.path(ex.src), .flags = &.{ "-std=c++20", "-Wall" } });
            ex_mod.addCSourceFile(.{ .file = moc_out, .flags = &.{"-std=c++20"} });
            ex_mod.addIncludePath(b.path("include"));
            ex_mod.addIncludePath(ex_moc_out.dirname());
            ex_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "include" }) });
            ex_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib" }) });
            // Qt Quick pulls in Gui, Qml and Quick on top of Core, and each needs its
            // headers on the path -- Qt's own includes are not self-locating.
            const modules: []const []const u8 = if (ex.quick)
                &.{ "QtCore", "QtGui", "QtQml", "QtQuick" }
            else
                &.{"QtCore"};

            if (target.result.os.tag == .macos) {
                ex_mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib" }) });
                for (modules) |m| {
                    ex_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "lib", b.fmt("{s}.framework", .{m}), "Headers" }) });
                    ex_mod.linkFramework(m, .{});
                }
            } else {
                for (modules) |m| {
                    ex_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ qt_path, "include", m }) });
                    ex_mod.linkSystemLibrary(b.fmt("Qt6{s}", .{m["Qt".len..]}), .{});
                }
            }
            ex_mod.linkLibrary(qnnt_c_static);
            ex_mod.linkLibrary(told_static);
            ex_mod.addIncludePath(told_include);

            const exe = b.addExecutable(.{ .name = ex.name, .root_module = ex_mod });
            b.installArtifact(exe);

            // The install step, not the compile step, for the same reason `mesh` above
            // does it: a step named after a binary has to leave the binary in zig-out/bin
            // where it can be run, not merely prove it compiles.
            const step = b.step(ex.step, ex.help);
            step.dependOn(&b.addInstallArtifact(exe, .{}).step);

            // So that `zig build mesh -Dqt=...` builds all five rather than four.
            if (std.mem.eql(u8, ex.name, "mesh-qt")) {
                mesh_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
            if (std.mem.eql(u8, ex.name, "camera-viewer")) {
                zed_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
            if (std.mem.eql(u8, ex.name, "lidar-viewer")) {
                lidar_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
            if (std.mem.eql(u8, ex.name, "ugv-pilot")) {
                ugv_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
            if (std.mem.eql(u8, ex.name, "dirigera-home")) {
                dirigera_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
            // can-station is deliberately NOT tied to the `can` step. That step is guarded
            // on Linux because SocketCAN is; the station only watches topics, and a topic
            // does not care which kernel produced it -- so it builds and runs on a mac
            // against a mesh of gateways running anywhere.
        }
    }

    // ---------------------------------------------------------------- the interop mesh
    //
    // examples/mesh/ holds one node per language, all publishing the same struct on their
    // own topic and receiving it from the other four. `zig build mesh` builds the four that
    // need a toolchain; the Python node needs none, and the Qt node appears when -Dqt is
    // given (see below). examples/mesh/run.sh starts them all.
    const mesh_zig_mod = b.createModule(.{
        .root_source_file = b.path("examples/mesh/node.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mesh_zig_mod.addImport("qnnt", qnnt_lib_mod);
    const mesh_zig = b.addExecutable(.{ .name = "mesh-zig", .root_module = mesh_zig_mod });
    mesh_zig.root_module.linkLibrary(qnnt_lib);
    b.installArtifact(mesh_zig);
    // The install step, not the compile step: `zig build mesh` has to leave the binaries in
    // zig-out/bin where run.sh looks for them.
    mesh_step.dependOn(&b.addInstallArtifact(mesh_zig, .{}).step);

    const mesh_natives = [_]struct {
        name: []const u8,
        src: []const u8,
        cpp: bool,
    }{
        .{ .name = "mesh-c", .src = "examples/mesh/node.c", .cpp = false },
        .{ .name = "mesh-cpp", .src = "examples/mesh/node.cpp", .cpp = true },
    };

    for (mesh_natives) |node| {
        const mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = node.cpp,
        });
        mod.addCSourceFile(.{
            .file = b.path(node.src),
            .flags = if (node.cpp)
                cpp_flags
            else
                c_flags,
        });
        mod.addIncludePath(b.path("include"));
        mod.linkLibrary(qnnt_c_static);
        mod.linkLibrary(told_static);
        mod.addIncludePath(told_include);

        const exe = b.addExecutable(.{ .name = node.name, .root_module = mod });
        b.installArtifact(exe);
        mesh_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    // ---------------------------------------------------------------- the CAN gateway
    //
    // examples/can/ bridges a local SocketCAN interface onto a qnnt mesh: several hosts,
    // several independent buses, no gateway configured with the names of the others.
    //
    // LINUX ONLY, and the step says so on anything else rather than failing to compile a
    // file full of AF_CAN. CAN is a kernel subsystem; there is nothing to port. Everything
    // that is not the kernel lives in examples/can/frame.zig, whose tests run everywhere --
    // which is the only reason this example has any coverage on a mac at all.
    const can_step = b.step("can", "Build the CAN gateway (examples/can/, Linux only)");
    if (target.result.os.tag == .linux) {
        // Named modules, created once and shared by the gateway and the test binary. A
        // second anonymous module over the same file would be a different module holding
        // the same source, which Zig rejects outright.
        const can_frame_mod = b.createModule(.{
            .root_source_file = b.path("examples/can/frame.zig"),
            .target = target,
            .optimize = optimize,
        });
        can_frame_mod.addImport("qnnt", qnnt_lib_mod);

        const can_socketcan_mod = b.createModule(.{
            .root_source_file = b.path("examples/can/socketcan.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        can_socketcan_mod.addImport("frame", can_frame_mod);

        const can_mod = b.createModule(.{
            .root_source_file = b.path("examples/can/gateway.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        can_mod.addImport("qnnt", qnnt_lib_mod);
        can_mod.addImport("frame", can_frame_mod);
        can_mod.addImport("socketcan", can_socketcan_mod);

        const can_gw = b.addExecutable(.{ .name = "qnnt-can-gw", .root_module = can_mod });
        can_gw.root_module.linkLibrary(qnnt_lib);
        b.installArtifact(can_gw);
        can_step.dependOn(&b.addInstallArtifact(can_gw, .{}).step);

        // The SocketCAN tests need a real CAN interface, so they are INSTALLED rather than
        // run: `zig build test` on a developer's machine has no bus to talk to, and
        // docker/can.sh runs this binary in a container after creating one. Without it this
        // file has no coverage at all, which is how it shipped a read that returned a frame
        // borrowing its own stack.
        const can_test = b.addTest(.{
            .name = "qnnt-can-test",
            .root_module = can_socketcan_mod,
        });
        can_test.root_module.linkLibrary(qnnt_lib);
        can_step.dependOn(&b.addInstallArtifact(can_test, .{}).step);
    } else {
        const explain = b.addSystemCommand(&.{
            "echo",
            "the CAN gateway is Linux only (SocketCAN is a kernel subsystem). " ++
                "Cross-compile it with: zig build can -Dtarget=aarch64-linux-gnu",
        });
        can_step.dependOn(&explain.step);
    }

    const test_step = b.step("test", "Run unit tests");

    // These used to need serialising, because every node contended for one well-known
    // registry port and build steps run in parallel. Each now uses a port of its own
    // (22300 tests, 22301 the C node demo, 22302 Python), so they are independent.
    for ([_][]const u8{
        "lib/resolve.zig",
        "lib/env.zig",
        "lib/qnnt.zig",
        "examples/lidar/scan.zig",
        "examples/zed/frame.zig",
        "examples/zed/zed.zig",
        "examples/zed/world.zig",
        "examples/zed/shm.zig",
        "src/ls.zig",
        "src/cat.zig",
        "src/perf.zig",
        "examples/net/wire.zig",
        "examples/dirigera/https.zig",
        "examples/dirigera/hub.zig",
        "examples/dirigera/frames.zig",
        "examples/dirigera/pair.zig",
        "examples/dirigera/ws.zig",
        "examples/ugv/sio.zig",
        "examples/ugv/beast.zig",
        "examples/ugv/mjpeg.zig",
        "examples/can/frame.zig",
    }) |src| {
        // Skipped without -Ddirigera-openssl, since it cannot link. See below.
        if (std.mem.eql(u8, src, "examples/dirigera/https.zig") and openssl_path == null)
            continue;

        const test_mod = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // threads and getenv, as above
        });

        // The library itself imports TOLD as a module, the way qnnt_lib_mod does.
        if (std.mem.startsWith(u8, src, "lib/")) {
            test_mod.addImport("told", told_dep.module("told"));
            test_mod.addOptions("build_options", build_options);
        }
        // The tools under src/ reach the library through the `qnnt` module the way any
        // consumer does, so their tests need it wired up; the lib/ files are the library.
        // lib/topics.zig deliberately needs neither -- it touches no network, which is why
        // its tests are the cheap ones.
        if (std.mem.startsWith(u8, src, "src/") and true) {
            test_mod.linkLibrary(qnnt_lib);
            test_mod.addImport("qnnt", qnnt_lib_mod);
            test_mod.addImport("stdout", stdout_mod);
        }
        // The CAN wire format is defined in terms of TOLD and matched with the library's
        // own matcher, so its tests reach the library the way the gateway does.
        if (std.mem.startsWith(u8, src, "examples/can/")) {
            test_mod.linkLibrary(qnnt_lib);
            test_mod.addImport("qnnt", qnnt_lib_mod);
        }
        // The camera driver is written against the shared vocabulary the same way a
        // consumer would be, so its tests need that module.
        if (std.mem.startsWith(u8, src, "examples/zed/")) {
            test_mod.addImport("frame", zed_frame_mod);
            test_mod.addImport("shm", zed_shm_mod);
        }
        // The robot's protocol module parses telemetry with the Socket.IO client's JSON
        // readers, so its tests need that module.
        if (std.mem.startsWith(u8, src, "examples/ugv/")) {
            test_mod.addImport("sio", ugv_sio_mod);
            test_mod.addImport("wire", wire_mod);
        }
        if (std.mem.startsWith(u8, src, "examples/dirigera/")) {
            test_mod.addImport("wire", wire_mod);
            test_mod.addImport("qnnt", qnnt_lib_mod);
            test_mod.linkLibrary(qnnt_lib);
            test_mod.addImport("tls_openssl", dirigera_tls_mod);
            // https.zig's tests reach OpenSSL to prove the embedded anchor loads, so they
            // only run when the library is available. Everything else in the example --
            // the hub vocabulary, the WebSocket framing, the wire helpers -- is pure Zig
            // and always tested.
            if (openssl_path) |prefix| {
                test_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
                test_mod.linkSystemLibrary("ssl", .{});
                test_mod.linkSystemLibrary("crypto", .{});
            }
        }

        const tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // lib/proto is the wire vocabulary the microcontroller core will share, so it has to
    // stay free of the OS, threads and a heap. Built, never run, for a bare-metal Cortex-M4
    // through exported functions that call it the way that core will; a static library
    // rather than an object so the archive is produced, and an import of anything the
    // target cannot provide fails here rather than on the first board.
    {
        const proto_check = b.addLibrary(.{
            .linkage = .static,
            .name = "qnnt_proto_freestanding",
            .root_module = b.createModule(.{
                .root_source_file = b.path("lib/proto/freestanding_check.zig"),
                .target = b.resolveTargetQuery(.{
                    .cpu_arch = .thumb,
                    .os_tag = .freestanding,
                    .abi = .eabihf,
                    .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 },
                }),
                .optimize = .ReleaseSmall,
            }),
        });
        test_step.dependOn(&proto_check.step);
    }

    // The microcontroller core (lib/mcu.zig) and its C ABI (lib/mcu_c.zig, qnnt_mcu.h). Its
    // tests run inside lib/qnnt.zig's binary, next to the interop test against the host
    // library. What is checked here is what that cannot show:
    //
    //   * the core and its C ABI build for a bare-metal Cortex-M4, which is the "no threads,
    //     no heap, no OS" check -- std.Thread, std.posix and an OS allocator do not compile
    //     for freestanding, so pulling any of them in fails the build;
    //   * a C program drives the ABI as a board port would, against an in-memory transport.
    {
        const thumb = b.resolveTargetQuery(.{
            .cpu_arch = .thumb,
            .os_tag = .freestanding,
            .abi = .eabihf,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 },
        });
        const mcu_freestanding_mod = b.createModule(.{
            .root_source_file = b.path("lib/mcu_c.zig"),
            .target = thumb,
            .optimize = .ReleaseSmall,
            // No unwinder on a bare board: unwind tables would only drag in its symbols.
            .unwind_tables = .none,
        });
        mcu_freestanding_mod.addImport("told", b.createModule(.{
            .root_source_file = told_dep.path("src/told.zig"),
            .target = thumb,
            .optimize = .ReleaseSmall,
        }));
        const mcu_freestanding = b.addLibrary(.{
            .linkage = .static,
            .name = "qnnt_mcu_cortex_m4",
            .root_module = mcu_freestanding_mod,
        });
        test_step.dependOn(&mcu_freestanding.step);

        // The live-update loader path for the Teensy's Cortex-M7: what stage 1 will link.
        const update_check = b.addLibrary(.{
            .linkage = .static,
            .name = "qnnt_update_cortex_m7",
            .root_module = b.createModule(.{
                .root_source_file = b.path("lib/mcu/update/freestanding_check.zig"),
                .target = b.resolveTargetQuery(.{
                    .cpu_arch = .thumb,
                    .os_tag = .freestanding,
                    .abi = .eabihf,
                    .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m7 },
                }),
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            }),
        });
        test_step.dependOn(&update_check.step);
        b.step("update-cortex-m7", "Build the live-update loader path for a Cortex-M7").dependOn(&b.addInstallArtifact(update_check, .{}).step);
        const mcu_size_step = b.step("mcu-cortex-m4", "Build the MCU core and C ABI for a bare-metal Cortex-M4");
        mcu_size_step.dependOn(&b.addInstallArtifact(mcu_freestanding, .{}).step);

        const mcu_c_mod = b.createModule(.{
            .root_source_file = b.path("lib/mcu_c.zig"),
            .target = target,
            .optimize = optimize,
        });
        mcu_c_mod.addImport("told", told_dep.module("told"));
        const mcu_c_static = b.addLibrary(.{
            .linkage = .static,
            .name = "qnnt_mcu",
            .root_module = mcu_c_mod,
        });
        mcu_c_static.installHeader(b.path("include/qnnt_mcu.h"), "qnnt_mcu.h");
        b.installArtifact(mcu_c_static);

        // Firmware: a Zig image for a board, built from examples/mcu/<app>.zig against
        // boards/<board>/ and qnnet. `zig build firmware -Dboard=mps2_an386 -Dapp=ping`,
        // run under QEMU by docker/qemu.sh. Not part of `test`: the QEMU runs need colima.
        {
            const Board = enum { mps2_an386, mps2_an500, teensy41 };
            const board_opt = b.option(Board, "board", "Firmware board (default mps2_an386)") orelse .mps2_an386;
            const app = b.option([]const u8, "app", "Firmware application in examples/mcu (default ping)") orelse "ping";
            const cpu: *const std.Target.Cpu.Model = switch (board_opt) {
                .mps2_an386 => &std.Target.arm.cpu.cortex_m4,
                .mps2_an500, .teensy41 => &std.Target.arm.cpu.cortex_m7,
            };
            const fw_target = b.resolveTargetQuery(.{
                .cpu_arch = .thumb,
                .os_tag = .freestanding,
                .abi = .eabihf,
                .cpu_model = .{ .explicit = cpu },
            });
            // Both MPS2 images share one board package; Teensy 4.1 has its own.
            const board_dir = switch (board_opt) {
                .mps2_an386, .mps2_an500 => "boards/mps2_an386",
                .teensy41 => "boards/teensy41",
            };
            const qnnet_mod = b.createModule(.{
                .root_source_file = b.path("lib/mcu/net/qnnet.zig"),
                .target = fw_target,
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            });
            const board_mod = b.createModule(.{
                .root_source_file = b.path(b.fmt("{s}/board.zig", .{board_dir})),
                .target = fw_target,
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            });
            // The Teensy's live-update loader is board code with its own image, not an app.
            const is_loader = board_opt == .teensy41 and std.mem.eql(u8, app, "loader");
            const app_mod = b.createModule(.{
                .root_source_file = b.path(if (is_loader) "boards/teensy41/loader.zig" else b.fmt("examples/mcu/{s}.zig", .{app})),
                .target = fw_target,
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            });
            const board_config = b.addOptions();
            board_config.addOption([]const u8, "name", switch (board_opt) {
                .mps2_an386 => "mps2-an386",
                .mps2_an500 => "mps2-an500",
                .teensy41 => "teensy41",
            });
            board_config.addOption(usize, "eth_base", switch (board_opt) {
                .mps2_an386 => 0x4020_0000,
                .mps2_an500 => 0xa000_0000,
                .teensy41 => 0x402D_8000, // unused: the Teensy package has its own driver
            });
            // A slot image for the live update (Teensy): booted by the loader, linked into RAM.
            const slot = b.option(bool, "slot", "Build a live-update slot image, booted by the loader (teensy41)") orelse false;
            board_config.addOption(bool, "slot", slot);
            board_mod.addOptions("board_config", board_config);
            // Network settings for apps that join a gateway: its address, and a static
            // address to fall back on where nothing answers DHCP (a bench network).
            const app_config = b.addOptions();
            app_config.addOption([]const u8, "gateway", b.option([]const u8, "gateway", "Gateway address for firmware apps (default 192.168.77.1)") orelse "192.168.77.1");
            app_config.addOption([]const u8, "static_ip", b.option([]const u8, "static-ip", "Static address when no DHCP answers (default: wait for DHCP)") orelse "");
            // For update_leaf, the live update on a board.
            app_config.addOption(u64, "fw_version", b.option(u64, "fw-version", "Firmware version, for update_leaf (default 1)") orelse 1);
            app_config.addOption([]const u8, "update_pubkey", b.option([]const u8, "update-pubkey", "Public key update_leaf trusts, hex from qnnt-image keygen") orelse "");
            app_config.addOption([]const u8, "cluster_key", b.option([]const u8, "cluster-key", "Federation key for update_leaf (default qemu-federation-key)") orelse "qemu-federation-key");
            app_config.addOption([]const u8, "node_name", b.option([]const u8, "node-name", "Topic prefix for update_leaf's update topics (default teensy41)") orelse "teensy41");
            // Junction mode (proposals/junction.md, phase 4): the node dials a junction instead
            // of a gateway. The secret ends up in the image, which a slot image signs but does
            // not encrypt: for a bench or a test, not for a fleet.
            const junction_spec = b.option([]const u8, "junction", "Junction host:port for firmware apps; joins it instead of a gateway") orelse "";
            app_config.addOption([]const u8, "junction", junction_spec);
            app_config.addOption([]const u8, "junction_key", b.option([]const u8, "junction-key", "The junction's public key, 64 hex digits") orelse "");
            app_config.addOption([]const u8, "junction_secret", b.option([]const u8, "junction-secret", "This node's static secret, 64 hex digits (the last line of a qnnt-uplink keygen file)") orelse "");
            app_config.addOption([]const u8, "misbehave", b.option([]const u8, "misbehave", "update_leaf: none, hang or no-confirm, to see a rollback") orelse "none");
            app_mod.addImport("board", board_mod);
            app_mod.addOptions("app_config", app_config);
            app_mod.addImport("qnnet", qnnet_mod);
            // The microcontroller core itself, with its codec, for firmware that runs a node.
            const fw_mcu_mod = b.createModule(.{
                .root_source_file = b.path("lib/mcu.zig"),
                .target = fw_target,
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            });
            fw_mcu_mod.addImport("told", b.createModule(.{
                .root_source_file = told_dep.path("src/told.zig"),
                .target = fw_target,
                .optimize = .ReleaseSmall,
                .unwind_tables = .none,
            }));
            app_mod.addImport("mcu", fw_mcu_mod);

            // An app named *_lwip runs on lwIP (deps/lwip, a submodule), the comparison stack:
            // its C is compiled into the image, and the port's @cImport needs its headers.
            if (std.mem.endsWith(u8, app, "_lwip")) {
                const includes = [_][]const u8{ "lib/mcu/ports/lwip", "lib/mcu/ports/lwip/libc", "deps/lwip/src/include" };
                for (includes) |dir| {
                    fw_mcu_mod.addIncludePath(b.path(dir));
                    app_mod.addIncludePath(b.path(dir));
                }
                app_mod.addCSourceFiles(.{
                    .root = b.path("deps/lwip/src"),
                    .files = &.{
                        "core/init.c",       "core/def.c",        "core/inet_chksum.c", "core/ip.c",
                        "core/mem.c",        "core/memp.c",       "core/netif.c",       "core/pbuf.c",
                        "core/stats.c",      "core/sys.c",        "core/tcp.c",         "core/tcp_in.c",
                        "core/tcp_out.c",    "core/timeouts.c",   "core/udp.c",         "core/ipv4/dhcp.c",
                        "core/ipv4/etharp.c", "core/ipv4/icmp.c", "core/ipv4/ip4.c",    "core/ipv4/ip4_addr.c",
                        "core/ipv4/acd.c",   "core/ipv4/ip4_frag.c", "netif/ethernet.c",
                    },
                    .flags = &.{ "-std=gnu99", "-ffreestanding", "-Wno-unused-parameter" },
                });
            }
            // Symbols kept in the ELF, for objdump and a debugger; none of them reach a HEX.
            app_mod.strip = false;
            const fw = b.addExecutable(.{
                // A junction build is named so: it must not overwrite the gateway one.
                .name = b.fmt("{s}-{s}{s}{s}", .{ @tagName(board_opt), app, if (junction_spec.len != 0) "-junction" else "", if (slot) "-slot" else "" }),
                .root_module = app_mod,
            });
            if (is_loader) {
                fw.setLinkerScript(b.path("boards/teensy41/link_loader.ld"));
                fw.entry = .{ .symbol_name = "loaderReset" };
            } else if (slot) {
                // Signed into a slot image by qnnt-image (`make --elf`); no HEX of its own.
                fw.setLinkerScript(b.path(b.fmt("{s}/link_slot.ld", .{board_dir})));
                fw.entry = .{ .symbol_name = "slotReset" };
            } else {
                fw.setLinkerScript(b.path(b.fmt("{s}/link.ld", .{board_dir})));
                fw.entry = .{ .symbol_name = "resetHandler" };
            }
            const install_fw = b.addInstallArtifact(fw, .{ .dest_dir = .{ .override = .{ .custom = "firmware" } } });
            const fw_step = b.step("firmware", "Build a firmware image into zig-out/firmware");
            fw_step.dependOn(&install_fw.step);
            // The Teensy loader takes Intel HEX.
            if (board_opt == .teensy41 and !slot) {
                const hex = b.addObjCopy(fw.getEmittedBin(), .{ .format = .hex });
                fw_step.dependOn(&b.addInstallFileWithDir(hex.getOutput(), .{ .custom = "firmware" }, b.fmt("teensy41-{s}{s}.hex", .{ app, if (junction_spec.len != 0) "-junction" else "" })).step);
            }

            // The Linux side of the QEMU scenarios: a qnnt gateway that checks what the
            // firmware sends. Static musl, for the container's architecture.
            const QemuArch = enum { aarch64, x86_64 };
            const qemu_arch = b.option(QemuArch, "qemu-arch", "Architecture of the QEMU container (default aarch64)") orelse .aarch64;
            const linux = b.resolveTargetQuery(.{
                .cpu_arch = switch (qemu_arch) {
                    .aarch64 => .aarch64,
                    .x86_64 => .x86_64,
                },
                .os_tag = .linux,
                .abi = .musl,
            });
            const linux_qnnt = b.createModule(.{
                .root_source_file = b.path("lib/qnnt.zig"),
                .target = linux,
                .optimize = .ReleaseSafe,
                .link_libc = true,
            });
            linux_qnnt.addImport("told", b.createModule(.{
                .root_source_file = told_dep.path("src/told.zig"),
                .target = linux,
                .optimize = .ReleaseSafe,
            }));
            linux_qnnt.addOptions("build_options", build_options);
            const gw_mod = b.createModule(.{
                .root_source_file = b.path("examples/mcu/gateway_check.zig"),
                .target = linux,
                .optimize = .ReleaseSafe,
                .link_libc = true,
            });
            gw_mod.addImport("qnnt", linux_qnnt);
            const gw = b.addExecutable(.{ .name = "qnnt-gateway-check", .root_module = gw_mod });
            const install_gw = b.addInstallArtifact(gw, .{ .dest_dir = .{ .override = .{ .custom = "firmware" } } });
            const qemu_gw_step = b.step("qemu-gateway", "Build the Linux gateway and junction for the QEMU scenarios");
            qemu_gw_step.dependOn(&install_gw.step);
            // The junction, for the junction scenario.
            const jct_mod = b.createModule(.{
                .root_source_file = b.path("tools/qnnt_junction.zig"),
                .target = linux,
                .optimize = .ReleaseSafe,
                .link_libc = true,
            });
            jct_mod.addImport("qnnt", linux_qnnt);
            const jct = b.addExecutable(.{ .name = "qnnt-junction", .root_module = jct_mod });
            qemu_gw_step.dependOn(&b.addInstallArtifact(jct, .{ .dest_dir = .{ .override = .{ .custom = "firmware" } } }).step);

            // The same gateway for this machine, for boards on a bench network.
            const host_gw_mod = b.createModule(.{
                .root_source_file = b.path("examples/mcu/gateway_check.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            host_gw_mod.addImport("qnnt", qnnt_lib_mod);
            const host_gw = b.addExecutable(.{ .name = "qnnt-gateway-check", .root_module = host_gw_mod });
            b.step("mcu-gateway", "Build qnnt-gateway-check for this machine").dependOn(&b.addInstallArtifact(host_gw, .{}).step);

            // Live-update tools for this machine: qnnt-image makes and signs slot images,
            // qnnt-flash sends one to a node over the bus.
            const tools_step = b.step("mcu-tools", "Build qnnt-image, qnnt-flash and the simulated board qnnt-update-node");
            inline for (.{ .{ "qnnt-image", "tools/qnnt_image.zig" }, .{ "qnnt-flash", "tools/qnnt_flash.zig" }, .{ "qnnt-update-node", "examples/mcu/update_node.zig" } }) |t| {
                const m = b.createModule(.{
                    .root_source_file = b.path(t[1]),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                });
                m.addImport("qnnt", qnnt_lib_mod);
                const exe = b.addExecutable(.{ .name = t[0], .root_module = m });
                tools_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
                b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{}).step);
            }
        }

        const smoke_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        smoke_mod.addCSourceFile(.{ .file = b.path("examples/mcu/smoke.c"), .flags = c_flags });
        smoke_mod.addIncludePath(b.path("include"));
        smoke_mod.linkLibrary(mcu_c_static);
        const smoke = b.addExecutable(.{ .name = "mcu-c-smoke", .root_module = smoke_mod });
        const run_smoke = b.addRunArtifact(smoke);
        run_smoke.expectExitCode(0);
        test_step.dependOn(&run_smoke.step);
    }

    // The two LiDAR drivers: pure wire-format logic with no qnnt dependency, and the
    // endianness, offsets and distance units they pin are exactly what drifts. They need
    // their module graph, so they cannot ride the simple loop above.
    //
    // Declared here rather than beside the lidar step because `test` must not depend on
    // the example's build options.
    {
        const t_scan = b.createModule(.{
            .root_source_file = b.path("examples/lidar/scan.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const t_rs16 = b.createModule(.{
            .root_source_file = b.path("examples/lidar/rs16.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        t_rs16.addImport("scan", t_scan);

        const t_helios = b.createModule(.{
            .root_source_file = b.path("examples/lidar/helios32.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        t_helios.addImport("scan", t_scan);
        t_helios.addImport("rs16", t_rs16);

        for ([_]*Build.Module{ t_rs16, t_helios }) |mod| {
            const tests = b.addTest(.{ .root_module = mod });
            test_step.dependOn(&b.addRunArtifact(tests).step);
        }
    }

    // The C++ logic the viewers depend on, extracted into headers so it can be tested with
    // no Qt, no hub and no robot. Deliberately not behind -Dqt=: anything testable only
    // through the Qt executables would in practice never run, which is how this side of
    // the repository ended up with no coverage at all.
    const cpp_logic_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cpp_logic_mod.link_libcpp = true;
    cpp_logic_mod.addCSourceFile(.{
        .file = b.path("examples/cpp_logic_test.cpp"),
        .flags = cpp_flags,
    });
    // The golden-frame checks decode real TOLD, so this needs the wrapper and the C library
    // behind it -- but still no Qt.
    cpp_logic_mod.addIncludePath(b.path("include"));
    cpp_logic_mod.addIncludePath(told_include);
    cpp_logic_mod.linkLibrary(told_static);

    const cpp_logic = b.addExecutable(.{ .name = "cpp-logic-test", .root_module = cpp_logic_mod });
    const run_cpp_logic = b.addRunArtifact(cpp_logic);
    const cpp_logic_step = b.step("cpp-logic", "Run the Qt-free C++ logic checks");
    cpp_logic_step.dependOn(&run_cpp_logic.step);

    // A whole node driven from C: schedule a publisher, consume the same topic through a
    // callback and through the queue at once.
    const node_demo_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    node_demo_mod.addCSourceFile(.{
        .file = b.path("examples/node_demo.c"),
        .flags = c_flags,
    });
    node_demo_mod.addIncludePath(b.path("include"));
    node_demo_mod.linkLibrary(qnnt_c_static);
    node_demo_mod.linkLibrary(told_static);
    node_demo_mod.addIncludePath(told_include);

    const node_demo = b.addExecutable(.{ .name = "node-demo-c", .root_module = node_demo_mod });
    b.installArtifact(node_demo);

    const run_node_demo = b.addRunArtifact(node_demo);
    const node_demo_step = b.step("node-demo", "Build and run the C node example");
    node_demo_step.dependOn(&run_node_demo.step);

    // The Python package, checked against the shared library just built. The path is
    // passed as an argument so the script never has to guess which build it is testing.
    const python_demo = b.addSystemCommand(&.{ "python3", "python/demo.py" });
    python_demo.addFileArg(qnnt_c_dynamic.getEmittedBin());
    python_demo.addFileArg(told_dynamic.getEmittedBin());
    const python_step = b.step("python-demo", "Run the Python package against the built library");
    python_step.dependOn(&python_demo.step);

    // Bundle the shared library into the package, then build a wheel from it. The copy
    // lands in the source tree because that is where setuptools looks for package data;
    // `python/qnnt/_lib/` is generated, not authored.
    const bundle = b.addUpdateSourceFiles();
    bundle.addCopyFileToSource(qnnt_c_dynamic.getEmittedBin(), b.fmt("python/qnnt/_lib/{s}", .{
        qnnt_c_dynamic.out_filename,
    }));
    // TOLD's Python package rides in the same wheel, with libtold where it looks for it.
    // Generated like the library copy above: python/told/ is not authored here.
    bundle.addCopyFileToSource(told_dep.path("python/told/__init__.py"), "python/told/__init__.py");
    bundle.addCopyFileToSource(told_dep.path("python/told/_lib.py"), "python/told/_lib.py");
    bundle.addCopyFileToSource(told_dynamic.getEmittedBin(), b.fmt("python/told/_lib/{s}", .{
        told_dynamic.out_filename,
    }));

    const wheel = b.addSystemCommand(&.{
        "python3", "-m", "pip", "wheel", "--no-deps", "--quiet",
        "--wheel-dir", "zig-out/wheel", "./python",
    });
    wheel.step.dependOn(&bundle.step);

    const wheel_step = b.step("wheel", "Bundle the shared library and build a Python wheel");
    wheel_step.dependOn(&wheel.step);

    // Installing the wheel into a throwaway venv and running the demo from it is the only
    // check that the packaging works: it proves the library is inside the wheel and found
    // without QNNT_LIBRARY or a source checkout to fall back on.
    const wheel_test = b.addSystemCommand(&.{ "python3", "python/verify_wheel.py" });
    wheel_test.step.dependOn(&wheel.step);

    const wheel_test_step = b.step("wheel-test", "Install the wheel in a venv and run the demo from it");
    wheel_test_step.dependOn(&wheel_test.step);

    // The five demo node roles in C and C++, mirroring src/node-0..4. One program each,
    // with the role chosen by argument, so the roles stay directly comparable:
    //   zig build run-c -- 0        zig build run-cpp -- 3 1000 64
    // Topics and rates match the Zig nodes, so any mix of languages interoperates.
    const node_langs = [_]struct {
        name: []const u8,
        src: []const u8,
        step: []const u8,
        cpp: bool,
    }{
        .{ .name = "node-c", .src = "examples/nodes.c", .step = "run-c", .cpp = false },
        .{ .name = "node-cpp", .src = "examples/nodes.cpp", .step = "run-cpp", .cpp = true },
    };

    for (node_langs) |lang| {
        const mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = lang.cpp,
        });
        mod.addCSourceFile(.{
            .file = b.path(lang.src),
            .flags = if (lang.cpp) cpp_flags else c_flags,
        });
        mod.addIncludePath(b.path("include"));
        mod.linkLibrary(qnnt_c_static);
        mod.linkLibrary(told_static);
        mod.addIncludePath(told_include);

        const exe = b.addExecutable(.{ .name = lang.name, .root_module = mod });
        b.installArtifact(exe);

        const run = b.addRunArtifact(exe);
        if (b.args) |args| run.addArgs(args);
        const step = b.step(lang.step, b.fmt("Run {s} (role 0..4 as the first argument)", .{lang.name}));
        step.dependOn(&run.step);

        // Compiling them is part of `test`; running a role would block forever.
        test_step.dependOn(&exe.step);
    }

    test_step.dependOn(&run_cpp_logic.step);
    test_step.dependOn(&run_node_demo.step);
    test_step.dependOn(&python_demo.step);

    // `zig build test`. TOLD is tested in its own repository, demos and struct-mapping
    // examples included; qnnt.zig pulls in the network stack, so its tests run as a
    // separate module.



    // Each node is its own executable sharing the qnnt module, with a matching
    // `run` step: `zig build run-0` ... `zig build run-4`.
    const nodes = [_]struct { name: []const u8, src: []const u8, step: []const u8 }{
        .{ .name = "qnnt-node-0", .src = "src/node-0.zig", .step = "run-0" },
        .{ .name = "qnnt-node-1", .src = "src/node-1.zig", .step = "run-1" },
        .{ .name = "qnnt-node-2", .src = "src/node-2.zig", .step = "run-2" },
        .{ .name = "qnnt-node-3", .src = "src/node-3.zig", .step = "run-3" },
        .{ .name = "qnnt-node-4", .src = "src/node-4.zig", .step = "run-4" },
        // The round-trip pair: node-6 probes, node-5 echoes. Separate from the one-way
        // pair above because a round trip needs one clock, not two agreeing ones.
        .{ .name = "qnnt-node-5", .src = "src/node-5.zig", .step = "run-5" },
        .{ .name = "qnnt-node-6", .src = "src/node-6.zig", .step = "run-6" },
        // Not demo nodes but tools, split the way the shell splits things: one lists, one
        // moves data. `zig build ls -- --tree` passes arguments through.
        .{ .name = "qnnt-ls", .src = "src/ls.zig", .step = "ls" },
        .{ .name = "qnnt-cat", .src = "src/cat.zig", .step = "cat" },
        // And one measures it: rates, sizes, bandwidth and misses per topic.
        .{ .name = "qnnt-perf", .src = "src/perf.zig", .step = "perf" },
        // The junction (proposals/junction.md), and the site bridge that dials it.
        .{ .name = "qnnt-junction", .src = "tools/qnnt_junction.zig", .step = "junction" },
        .{ .name = "qnnt-uplink", .src = "tools/qnnt_uplink.zig", .step = "uplink" },
    };


    for (nodes) |node| {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path(node.src),
            .target = target,
            .optimize = optimize,
            // Needed for getenv, which is how `configureFromEnvironment` reads QNNT_*.
            // Without it Zig links no libc on Linux (macOS always links libSystem), the
            // binary comes out static, and every environment variable is silently
            // ignored -- which is exactly how a node ended up with no cluster key and no
            // federation port on Linux while working on macOS.
            .link_libc = true,
        });

        const exe = b.addExecutable(.{
            .name = node.name,
            .root_module = exe_mod,
        });

        exe.root_module.linkLibrary(qnnt_lib);
        exe.root_module.addImport("qnnt", qnnt_lib_mod);
        exe.root_module.addImport("stdout", stdout_mod);

        b.installArtifact(exe);

        const run_exe = b.addRunArtifact(exe);
        run_exe.step.dependOn(b.getInstallStep());
        if (b.args) |args| run_exe.addArgs(args);

        const run_exe_step = b.step(node.step, b.fmt("Run {s}", .{node.name}));
        run_exe_step.dependOn(&run_exe.step);
    }
}
