const std = @import("std");

const assert = std.debug.assert;

wayland: [wayland_bytes_max]u8 = @splat(0),
wayland_len: u16 = 0,
x11: [x11_bytes_max]u8 = @splat(0),
x11_len: u16 = 0,
authority: [authority_bytes_max]u8 = @splat(0),
authority_len: u16 = 0,

const Display = @This();

pub const authority_bytes_max: u16 = 4096;
pub const wayland_bytes_max: u16 = 108;
pub const x11_bytes_max: u16 = 64;

pub const none: Display = .{};

const authority_file = ".Xauthority";
const wayland_default = "wayland-0";

comptime {
    assert(wayland_bytes_max == 108);
    assert(x11_bytes_max >= 16);
    assert(authority_bytes_max >= 256);
}

pub fn read(display: *Display, environ: std.process.Environ) void {
    display.* = .{};

    display.read_wayland(environ);
    display.read_x11(environ);

    assert(display.wayland_len < wayland_bytes_max);
    assert(display.x11_len < x11_bytes_max);
    assert(display.authority_len < authority_bytes_max);
}

pub fn wayland_socket(display: *const Display) ?[]const u8 {
    assert(display.wayland_len < wayland_bytes_max);

    if (display.wayland_len == 0) return null;
    return display.wayland[0..display.wayland_len];
}

pub fn x11_name(display: *const Display) ?[]const u8 {
    assert(display.x11_len < x11_bytes_max);

    if (display.x11_len == 0) return null;
    return display.x11[0..display.x11_len];
}

pub fn x11_authority(display: *const Display) ?[]const u8 {
    assert(display.authority_len < authority_bytes_max);

    if (display.authority_len == 0) return null;
    return display.authority[0..display.authority_len];
}

fn read_wayland(display: *Display, environ: std.process.Environ) void {
    assert(display.wayland_len == 0);

    const name = variable(environ, "WAYLAND_DISPLAY") orelse wayland_default;

    if (name[0] == '/') {
        display.wayland_len = join(&display.wayland, &.{name});

        return;
    }

    const directory = absolute(environ, "XDG_RUNTIME_DIR") orelse return;

    display.wayland_len = join(&display.wayland, &.{ directory, "/", name });
}

fn read_x11(display: *Display, environ: std.process.Environ) void {
    assert(display.x11_len == 0);
    assert(display.authority_len == 0);

    const name = variable(environ, "DISPLAY") orelse return;

    display.x11_len = join(&display.x11, &.{name});

    if (display.x11_len == 0) return;

    if (variable(environ, "XAUTHORITY")) |path| {
        display.authority_len = join(&display.authority, &.{path});

        return;
    }

    const home = absolute(environ, "HOME") orelse return;

    display.authority_len = join(&display.authority, &.{ home, "/", authority_file });
}

fn variable(environ: std.process.Environ, key: []const u8) ?[]const u8 {
    assert(key.len > 0);
    assert(std.mem.findScalar(u8, key, '=') == null);

    const value = environ.getPosix(key) orelse return null;

    if (value.len == 0) return null;
    return value;
}

fn absolute(environ: std.process.Environ, key: []const u8) ?[]const u8 {
    assert(key.len > 0);
    assert(std.mem.findScalar(u8, key, '=') == null);

    const value = variable(environ, key) orelse return null;

    if (value[0] != '/') return null;
    return value;
}

fn join(buffer: []u8, parts: []const []const u8) u16 {
    assert(buffer.len > 0);
    assert(buffer.len <= std.math.maxInt(u16));
    assert(parts.len > 0);

    var length: usize = 0;

    for (parts) |part| {
        if (length + part.len >= buffer.len) return 0;

        @memcpy(buffer[length..][0..part.len], part);

        length += part.len;
    }

    assert(length < buffer.len);

    return @intCast(length);
}

const testing = std.testing;

fn environ_of(slice: [:null]const ?[*:0]const u8) std.process.Environ {
    assert(slice.len <= 16);

    return .{ .block = .{ .slice = slice } };
}

test read {
    var display: Display = undefined;

    display.read(environ_of(&.{
        "WAYLAND_DISPLAY=wayland-1",
        "XDG_RUNTIME_DIR=/run/user/1000",
        "DISPLAY=:0",
        "XAUTHORITY=/run/user/1000/xauth",
    }));

    try testing.expectEqualStrings("/run/user/1000/wayland-1", display.wayland_socket().?);
    try testing.expectEqualStrings(":0", display.x11_name().?);
    try testing.expectEqualStrings("/run/user/1000/xauth", display.x11_authority().?);
}

test "the Wayland socket defaults to wayland-0 and accepts an absolute name" {
    var display: Display = undefined;

    display.read(environ_of(&.{"XDG_RUNTIME_DIR=/run/user/1000"}));

    try testing.expectEqualStrings("/run/user/1000/wayland-0", display.wayland_socket().?);
    try testing.expect(display.x11_name() == null);

    display.read(environ_of(&.{"WAYLAND_DISPLAY=/tmp/wayland-9"}));

    try testing.expectEqualStrings("/tmp/wayland-9", display.wayland_socket().?);
}

test "the X11 authority falls back to the home directory as Xlib does" {
    var display: Display = undefined;

    display.read(environ_of(&.{ "DISPLAY=:1", "HOME=/home/tester" }));

    try testing.expect(display.wayland_socket() == null);
    try testing.expectEqualStrings(":1", display.x11_name().?);
    try testing.expectEqualStrings("/home/tester/.Xauthority", display.x11_authority().?);

    display.read(environ_of(&.{ "DISPLAY=:1", "HOME=relative" }));

    try testing.expect(display.x11_authority() == null);
}

test "a variable that cannot name a display is absent" {
    var display: Display = undefined;

    const directory: [120]u8 = @splat('d');
    const long = "XDG_RUNTIME_DIR=/" ++ directory;

    display.read(environ_of(&.{ "WAYLAND_DISPLAY=wayland-0", "DISPLAY=", "XAUTHORITY=/x" }));

    try testing.expect(display.wayland_socket() == null);
    try testing.expect(display.x11_name() == null);
    try testing.expect(display.x11_authority() == null);

    display.read(environ_of(&.{long}));

    try testing.expect(display.wayland_socket() == null);

    display.read(environ_of(&.{"XDG_RUNTIME_DIR=relative"}));

    try testing.expect(display.wayland_socket() == null);
    try testing.expect(Display.none.wayland_socket() == null);
    try testing.expect(Display.none.x11_name() == null);
}
