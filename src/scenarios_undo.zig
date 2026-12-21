//! Scenario tests for undo, saved layouts and call windows, against the simulated OS with
//! random faults switched off, so every expectation is exact.
const std = @import("std");
const testing = std.testing;
const geometry = @import("geometry.zig");
const stdx = @import("stdx.zig");
const config_module = @import("config.zig");
const engine_module = @import("engine.zig");
const sim = @import("sim.zig");

const Rect = geometry.Rect;
const Engine = engine_module.Engine;
const WindowId = engine_module.WindowId;

var engine: Engine = undefined;
var simulator: sim.Simulator = undefined;

// The simulated laptop screen: 1728x1117 with a 38 pixel menu bar.
const screen = Rect.init(0, 38, 1728, 1079);
const left_half = Rect.init(0, 38, 864, 1079);
const right_half = Rect.init(864, 38, 864, 1079);

fn boot(extra_config: []const u8) *sim.Simulator {
    var source: [16 * 1024]u8 = undefined;
    const default = config_module.default_source;
    @memcpy(source[0..default.len], default);
    source[default.len] = '\n';
    @memcpy(source[default.len + 1 ..][0..extra_config.len], extra_config);
    var config: config_module.Config = undefined;
    var buffer: [512]u8 = undefined;
    var diagnostics = stdx.Text.init(&buffer);
    const ok = config.load(source[0 .. default.len + 1 + extra_config.len], &diagnostics);
    std.debug.assert(ok);
    engine.init(&config);
    simulator.init(&engine, .{ .seed = 1, .faults = false });
    return &simulator;
}

fn open(os: *sim.Simulator, app: i32, options: sim.Simulator.WindowOptions) WindowId {
    const id = os.window_open(app, options);
    os.advance(1);
    return id;
}

fn run(os: *sim.Simulator, text: []const u8) void {
    os.command_run(text);
    os.settle();
}

fn frame_of(id: WindowId) Rect {
    return simulator.window_find(id).?.frame;
}

fn expect_frame(expected: Rect, id: WindowId) !void {
    const actual = frame_of(id);
    if (!actual.eql(expected)) {
        std.debug.print("window {d}: expected {any}, found {any}\n", .{ id, expected, actual });
        return error.TestUnexpectedResult;
    }
}

fn parked(id: WindowId) bool {
    return frame_of(id).overlap(Rect.init(0, 0, 1728, 1117), .x) <= 1;
}

test "undo takes back the last changes one by one, then says there is nothing left" {
    const os = boot("");
    const app = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const a = open(os, app, .{});
    const b = open(os, app, .{});
    os.settle();
    try expect_frame(left_half, a);
    try expect_frame(right_half, b);
    run(os, "swap west");
    try expect_frame(left_half, b);
    try expect_frame(right_half, a);
    run(os, "resize right 100");
    try expect_frame(Rect.init(0, 38, 964, 1079), b);
    run(os, "undo");
    try expect_frame(left_half, b);
    try expect_frame(right_half, a);
    run(os, "undo");
    try expect_frame(left_half, a);
    try expect_frame(right_half, b);
    os.command_run("undo");
    try testing.expectEqualStrings("error: not-found: nothing to undo\n", engine.reply());
}

test "a command that changed nothing is not one that undo takes back" {
    const os = boot("");
    const app = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const a = open(os, app, .{});
    const b = open(os, app, .{});
    os.settle();
    run(os, "swap west");
    // Nothing lies west of the left tile any more: the second swap does nothing.
    run(os, "swap west");
    try expect_frame(left_half, b);
    run(os, "undo");
    try expect_frame(left_half, a);
    try expect_frame(right_half, b);
}

test "undo brings back a window sent to another workspace, with the focus" {
    const os = boot("");
    const app = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const a = open(os, app, .{});
    const b = open(os, app, .{});
    os.settle();
    try testing.expectEqual(b, engine.focused_window);
    run(os, "send 3");
    try expect_frame(screen, a);
    try testing.expect(parked(b));
    run(os, "undo");
    try expect_frame(left_half, a);
    try expect_frame(right_half, b);
    try testing.expectEqual(b, engine.focused_window);
    try testing.expectEqual(b, os.focused);
}

test "undo leaves out a window that closed since and keeps one that opened since" {
    const os = boot("");
    const app = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const a = open(os, app, .{});
    const b = open(os, app, .{});
    os.settle();
    run(os, "toggle float");
    try testing.expectEqual(engine_module.Mode.floating, engine.window_find(b).?.mode);
    os.window_close(a);
    os.settle();
    const c = open(os, app, .{});
    os.settle();
    run(os, "undo");
    // b is a tile again; a is gone and c, which undo knows nothing of, keeps its place.
    try testing.expectEqual(engine_module.Mode.tiled, engine.window_find(b).?.mode);
    try testing.expect(engine.window_find(a) == null);
    try testing.expectEqual(engine_module.Mode.tiled, engine.window_find(c).?.mode);
    try testing.expectEqual(screen.area(), frame_of(b).area() + frame_of(c).area());
}

test "a saved layout puts back every workspace as it was" {
    const os = boot("");
    const app = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const a = open(os, app, .{});
    const b = open(os, app, .{});
    os.settle();
    run(os, "layout save work");
    run(os, "send 2");
    run(os, "rotate 90");
    run(os, "workspace 2");
    try expect_frame(screen, b);
    run(os, "layout load WORK");
    try expect_frame(left_half, a);
    try expect_frame(right_half, b);
    try testing.expectEqual(@as(u8, 0), engine.workspace_current());
    os.command_run("layout load meeting");
    try testing.expectEqualStrings("error: not-found: no layout is saved as meeting\n", engine.reply());
    // Loading a layout is a change like any other.
    run(os, "swap west");
    run(os, "layout load work");
    run(os, "undo");
    try expect_frame(left_half, b);
}

test "a saved layout finds the windows of an application that was opened again" {
    const os = boot("");
    const editor = os.app_launch("Zed", "dev.zed.Zed");
    const browser = os.app_launch("Brave Browser", "com.brave.Browser");
    const code = open(os, editor, .{});
    const web = open(os, browser, .{});
    os.settle();
    try expect_frame(left_half, code);
    run(os, "layout save coding");
    os.app_quit(editor);
    os.settle();
    try expect_frame(screen, web);
    const again = os.app_launch("Zed", "dev.zed.Zed");
    const code_again = open(os, again, .{});
    os.settle();
    try expect_frame(left_half, web);
    try expect_frame(right_half, code_again);
    run(os, "layout load coding");
    try expect_frame(left_half, code_again);
    try expect_frame(right_half, web);
}

test "a call floats in the corner of the other display and stays there" {
    const os = boot("rule app=\"zoom.us\" title=\"Zoom Meeting\" : call");
    os.monitors_set(1); // Laptop on the left, external display on the right.
    const terminal = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const work = open(os, terminal, .{});
    os.settle();
    try expect_frame(screen, work);
    const zoom = os.app_launch("zoom.us", "us.zoom.xos");
    const call = open(os, zoom, .{
        .title = "Zoom Meeting",
        .frame = Rect.init(300, 200, 800, 600),
        .focus = false,
    });
    os.settle();
    const external = engine.monitors[1].visible;
    const corner = Rect.init(external.right() - 800 - 16, external.y + 16, 800, 600);
    try expect_frame(corner, call);
    try expect_frame(screen, work);
    const known = engine.window_find(call).?;
    try testing.expect(known.sticky);
    try testing.expectEqual(engine_module.Mode.floating, known.mode);
    // Whatever the external display shows next, the call stays in view on it.
    run(os, "focus-monitor 2");
    run(os, "workspace 5");
    try expect_frame(corner, call);
    try testing.expectEqual(@as(u8, 4), engine.window_find(call).?.workspace);
    // The laptop's workspaces come and go under it too.
    run(os, "focus-monitor 1");
    run(os, "workspace 3");
    try expect_frame(corner, call);
    os.window_close(call);
    os.settle();
    run(os, "workspace 1");
    try expect_frame(screen, work);
}

test "with one display a call stays in view where it opened" {
    const os = boot("rule app=\"zoom.us\" title=\"Zoom Meeting\" : call");
    const terminal = os.app_launch("Ghostty", "com.mitchellh.ghostty");
    const work = open(os, terminal, .{});
    const zoom = os.app_launch("zoom.us", "us.zoom.xos");
    const call = open(os, zoom, .{ .title = "Zoom Meeting", .frame = Rect.init(300, 200, 800, 600) });
    os.settle();
    try expect_frame(screen, work);
    try expect_frame(Rect.init(300, 200, 800, 600), call);
    run(os, "workspace 2");
    try expect_frame(Rect.init(300, 200, 800, 600), call);
    try testing.expect(parked(work));
}
