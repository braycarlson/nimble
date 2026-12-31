const std = @import("std");

const device = @import("device.zig");
const evdev = @import("evdev.zig");
const mouse_event = @import("../../event.zig").mouse;

const assert = std.debug.assert;

const MouseEvent = mouse_event.MouseEvent;
const Motion = MouseEvent.Motion;
const Stamp = MouseEvent.Stamp;
const Wheel = MouseEvent.Wheel;

pub const Axes = struct {
    motion: Motion = .{},
    wheel: Wheel = .{},
    has_motion: bool = false,
    has_wheel: bool = false,

    pub fn add(axes: *Axes, raw: *const evdev.Event) void {
        if (raw.type != evdev.EV_REL) {
            return;
        }

        switch (raw.code) {
            evdev.REL_X => {
                axes.motion.delta_x += raw.value;
                axes.has_motion = true;
            },
            evdev.REL_Y => {
                axes.motion.delta_y += raw.value;
                axes.has_motion = true;
            },
            evdev.REL_WHEEL => {
                axes.wheel.steps_vertical += raw.value;
                axes.has_wheel = true;
            },
            evdev.REL_HWHEEL => {
                axes.wheel.steps_horizontal += raw.value;
                axes.has_wheel = true;
            },
            evdev.REL_WHEEL_HI_RES, evdev.REL_HWHEEL_HI_RES => {
                axes.has_wheel = true;
            },
            else => {},
        }
    }

    pub fn is_motion_axis(code: u16) bool {
        return code == evdev.REL_X or code == evdev.REL_Y;
    }

    pub fn is_wheel_axis(code: u16) bool {
        return switch (code) {
            evdev.REL_WHEEL, evdev.REL_HWHEEL => true,
            evdev.REL_WHEEL_HI_RES, evdev.REL_HWHEEL_HI_RES => true,
            else => false,
        };
    }

    pub fn motion_event(axes: *const Axes, stamp: Stamp) ?MouseEvent {
        assert(stamp.is_valid());

        if (!axes.has_motion) {
            return null;
        }

        return MouseEvent.from_motion(axes.motion, stamp);
    }

    pub fn wheel_event(axes: *const Axes, stamp: Stamp) ?MouseEvent {
        assert(stamp.is_valid());

        if (!axes.has_wheel) {
            return null;
        }

        return MouseEvent.from_wheel(axes.wheel, stamp);
    }
};

pub fn position_of(axis: *const device.Axis, low: i32, high: i32) i32 {
    assert(axis.is_valid());
    assert(low < high);

    const value = std.math.clamp(axis.value, axis.minimum, axis.maximum);
    const range: i64 = @as(i64, axis.maximum) - axis.minimum + 1;
    const offset: i64 = @as(i64, value) - axis.minimum;
    const span: i64 = @as(i64, high) - low;
    const result = @as(i64, low) + @divFloor(offset * span, range);

    assert(result >= low);
    assert(result < high);

    return @intCast(result);
}

fn relative(code: u16, value: i32) evdev.Event {
    assert(code <= evdev.REL_MAX);
    assert(value != 0);

    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_REL,
        .code = code,
        .value = value,
    };
}

const testing = std.testing;

test "an empty frame produces no neutral event" {
    var axes = Axes{};

    try testing.expect(!axes.has_motion);
    try testing.expect(!axes.has_wheel);
    try testing.expect(axes.motion_event(.{}) == null);
    try testing.expect(axes.wheel_event(.{}) == null);
}

test "motion axes coalesce into a single neutral event" {
    var axes = Axes{};

    axes.add(&relative(evdev.REL_X, 3));
    axes.add(&relative(evdev.REL_Y, -2));
    axes.add(&relative(evdev.REL_X, 4));

    const event = axes.motion_event(.{ .time_ms = 5 }) orelse return error.MissingMotion;

    try testing.expect(event.is_valid());
    try testing.expectEqual(MouseEvent.Kind.move, event.kind);
    try testing.expectEqual(@as(i32, 7), event.payload.motion.delta_x);
    try testing.expectEqual(@as(i32, -2), event.payload.motion.delta_y);
    try testing.expectEqual(@as(i64, 5), event.time_ms);
    try testing.expect(event.position() == null);
}

test "wheel axes coalesce into one signed neutral event per direction" {
    var axes = Axes{};

    axes.add(&relative(evdev.REL_WHEEL, 1));
    axes.add(&relative(evdev.REL_WHEEL, 1));
    axes.add(&relative(evdev.REL_HWHEEL, -1));

    const event = axes.wheel_event(.{}) orelse return error.MissingWheel;

    try testing.expect(event.is_valid());
    try testing.expectEqual(MouseEvent.Kind.wheel, event.kind);
    try testing.expectEqual(@as(i32, 2), event.payload.wheel.steps_vertical);
    try testing.expectEqual(@as(i32, -1), event.payload.wheel.steps_horizontal);
}

test "a high resolution partial notch is a wheel event of no whole step" {
    var axes = Axes{};

    axes.add(&relative(evdev.REL_WHEEL_HI_RES, 30));

    const partial = axes.wheel_event(.{}) orelse return error.MissingWheel;

    try testing.expectEqual(@as(i32, 0), partial.payload.wheel.steps_vertical);
    try testing.expect(Axes.is_wheel_axis(evdev.REL_WHEEL_HI_RES));
    try testing.expect(Axes.is_wheel_axis(evdev.REL_HWHEEL_HI_RES));
    try testing.expect(!Axes.is_motion_axis(evdev.REL_WHEEL_HI_RES));

    axes.add(&relative(evdev.REL_WHEEL_HI_RES, 90));
    axes.add(&relative(evdev.REL_WHEEL, 1));

    const notch = axes.wheel_event(.{}) orelse return error.MissingWheel;

    try testing.expectEqual(@as(i32, 1), notch.payload.wheel.steps_vertical);
}

test "a scroll down carries a negative step, matching the Windows detent sign" {
    var axes = Axes{};

    axes.add(&relative(evdev.REL_WHEEL, -1));

    const event = axes.wheel_event(.{}) orelse return error.MissingWheel;

    try testing.expectEqual(@as(i32, -1), event.payload.wheel.steps_vertical);
    try testing.expectEqual(@as(i32, 0), event.payload.wheel.steps_horizontal);
}

test "motion and wheel in one frame stay separate events" {
    var axes = Axes{};

    axes.add(&relative(evdev.REL_X, 1));
    axes.add(&relative(evdev.REL_WHEEL, 1));

    try testing.expect(axes.has_motion);
    try testing.expect(axes.has_wheel);
    try testing.expect(axes.motion_event(.{}) != null);
    try testing.expect(axes.wheel_event(.{}) != null);
}

test "non relative events never reach the axes" {
    var axes = Axes{};

    axes.add(&evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_KEY,
        .code = 30,
        .value = evdev.value_down,
    });

    try testing.expect(!axes.has_motion);
    try testing.expect(!axes.has_wheel);
}

test "unknown relative axes are ignored" {
    var axes = Axes{};

    axes.add(&relative(0x0A, 5));

    try testing.expect(!axes.has_motion);
    try testing.expect(!axes.has_wheel);
}

test "axis classification splits motion from wheel" {
    try testing.expect(Axes.is_motion_axis(evdev.REL_X));
    try testing.expect(Axes.is_motion_axis(evdev.REL_Y));
    try testing.expect(!Axes.is_motion_axis(evdev.REL_WHEEL));
    try testing.expect(Axes.is_wheel_axis(evdev.REL_WHEEL));
    try testing.expect(Axes.is_wheel_axis(evdev.REL_HWHEEL));
    try testing.expect(!Axes.is_wheel_axis(evdev.REL_X));
}

fn libinput_transform(value: i64, range: i64, span: i64) i64 {
    assert(value >= 0);
    assert(value < range);
    assert(range > 0);
    assert(span > 0);

    return @divFloor(value * span, range);
}

test position_of {
    const spans = [_]i32{ 1, 800, 1280, 1920, 3840 };

    for (spans) |span| {
        var value: i32 = 0;

        while (value <= 32767) : (value += 7) {
            const axis = device.Axis{ .minimum = 0, .maximum = 32767, .value = value };
            const expected = 100 + libinput_transform(value, 32768, span);

            try testing.expectEqual(expected, position_of(&axis, 100, 100 + span));
        }
    }

    const below = device.Axis{ .minimum = 10, .maximum = 20, .value = -5 };
    const above = device.Axis{ .minimum = 10, .maximum = 20, .value = 99 };

    try testing.expectEqual(@as(i32, 0), position_of(&below, 0, 1000));
    try testing.expectEqual(@as(i32, 909), position_of(&above, 0, 1000));
}
