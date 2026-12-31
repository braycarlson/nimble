const std = @import("std");

const evdev = @import("../evdev.zig");
const Monitor = @import("../monitor.zig");
const mouse_event = @import("../../../event.zig").mouse;
const position_module = @import("../../../position.zig");
const uinput = @import("../uinput.zig");

const assert = std.debug.assert;

const Device = uinput.Device;
const Position = position_module.Position;

pub const Button = mouse_event.MouseEvent.Button;

pub const scroll_clicks_max: u32 = 32;

const axis_range: i64 = @as(i64, uinput.tablet_axis_max) + 1;

comptime {
    assert(scroll_clicks_max > 0);
    assert(axis_range > 1);
}

fn code_of(button: Button) u16 {
    assert(button.is_valid());

    return switch (button) {
        .left => evdev.BTN_LEFT,
        .right => evdev.BTN_RIGHT,
        .middle => evdev.BTN_MIDDLE,
        .x1 => evdev.BTN_SIDE,
        .x2 => evdev.BTN_EXTRA,
    };
}

pub fn is_open(out: *const Device) bool {
    return out.is_open();
}

pub fn button_down(out: *Device, button: Button) bool {
    if (!out.is_open()) {
        return false;
    }

    out.button(code_of(button), true) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn button_up(out: *Device, button: Button) bool {
    if (!out.is_open()) {
        return false;
    }

    out.button(code_of(button), false) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn click(out: *Device, button: Button) bool {
    const down = button_down(out, button);
    const up = button_up(out, button);

    return down and up;
}

pub fn move_relative(out: *Device, monitor: *Monitor, offset: Position) bool {
    if (!out.is_open()) {
        return false;
    }

    out.move_relative(offset) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    const current = monitor.get_cursor_position();

    monitor.set_cursor_position(.{ .x = current.x +| offset.x, .y = current.y +| offset.y });

    return true;
}

pub fn move_to(tablet: *Device, monitor: *Monitor, position: Position) bool {
    if (!tablet.is_open()) {
        return false;
    }

    const extent = monitor.extent() orelse return false;

    const target = Position{
        .x = std.math.clamp(position.x, extent.left, extent.right - 1),
        .y = std.math.clamp(position.y, extent.top, extent.bottom - 1),
    };

    const x = axis_of(target.x, extent.left, extent.right);
    const y = axis_of(target.y, extent.top, extent.bottom);

    tablet.move_absolute(x, y) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    monitor.set_cursor_position(target);

    return true;
}

fn axis_of(coordinate: i32, low: i32, high: i32) i32 {
    assert(low < high);
    assert(coordinate >= low);
    assert(coordinate < high);

    const span: i64 = @as(i64, high) - low;
    const offset: i64 = @as(i64, coordinate) - low;
    const value = @min(@divFloor(offset * axis_range + span - 1, span), axis_range - 1);

    assert(value >= 0);
    assert(value <= uinput.tablet_axis_max);

    return @intCast(value);
}

pub fn scroll_up(out: *Device, clicks: u32) bool {
    assert(clicks >= 1);
    assert(clicks <= scroll_clicks_max);

    if (!out.is_open()) {
        return false;
    }

    out.scroll(@intCast(clicks), 0) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn scroll_down(out: *Device, clicks: u32) bool {
    assert(clicks >= 1);
    assert(clicks <= scroll_clicks_max);

    if (!out.is_open()) {
        return false;
    }

    out.scroll(-@as(i32, @intCast(clicks)), 0) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn scroll_left(out: *Device, clicks: u32) bool {
    assert(clicks >= 1);
    assert(clicks <= scroll_clicks_max);

    if (!out.is_open()) {
        return false;
    }

    out.scroll(0, -@as(i32, @intCast(clicks))) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn scroll_right(out: *Device, clicks: u32) bool {
    assert(clicks >= 1);
    assert(clicks <= scroll_clicks_max);

    if (!out.is_open()) {
        return false;
    }

    out.scroll(0, @intCast(clicks)) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

pub fn get_position(monitor: *Monitor) Position {
    return monitor.get_cursor_position();
}

const testing = std.testing;

test "buttons map onto their evdev codes" {
    try testing.expectEqual(evdev.BTN_LEFT, code_of(.left));
    try testing.expectEqual(evdev.BTN_RIGHT, code_of(.right));
    try testing.expectEqual(evdev.BTN_MIDDLE, code_of(.middle));
    try testing.expectEqual(evdev.BTN_SIDE, code_of(.x1));
    try testing.expectEqual(evdev.BTN_EXTRA, code_of(.x2));
}

test "synthesis is inert until the runtime opens its device" {
    var out = Device{};
    var monitor = Monitor{};

    try testing.expect(!is_open(&out));
    try testing.expect(!click(&out, .left));
    try testing.expect(!move_relative(&out, &monitor, .{ .x = 5, .y = 5 }));
    try testing.expect(!scroll_up(&out, 1));
}

test "an absolute move is refused while the tablet is closed" {
    var tablet = Device{ .kind = .tablet };
    var monitor = Monitor{};

    const target: Position = .{ .x = std.math.maxInt(i32), .y = std.math.minInt(i32) };

    try testing.expect(!move_to(&tablet, &monitor, target));
    try testing.expect(monitor.get_cursor_position().eql(.zero));
}

fn libinput_transform(value: i32, span: i64) i64 {
    assert(value >= 0);
    assert(span > 0);

    return @divFloor(@as(i64, value) * span, axis_range);
}

test axis_of {
    const spans = [_]i32{ 1, 2, 3, 640, 1366, 1920, 2560, 3840, 7680, 65536 };

    for (spans) |span| {
        var coordinate: i32 = 0;

        while (coordinate < span) : (coordinate += 1) {
            const value = axis_of(coordinate - 500, -500, span - 500);

            try testing.expectEqual(@as(i64, coordinate), libinput_transform(value, span));
        }
    }
}
