const std = @import("std");

const Copy = @import("copy.zig");
const evdev = @import("evdev.zig");

const assert = std.debug.assert;
const posix = std.posix;

x: i32 = 0,
y: i32 = 0,
resolution_x: i32 = 0,
resolution_y: i32 = 0,
slot: i32 = 0,
slot_count: u8 = 0,
slots_x: [evdev.MT_SLOT_COUNT_MAX]i32 = @splat(0),
slots_y: [evdev.MT_SLOT_COUNT_MAX]i32 = @splat(0),
active: u16 = 0,
contact: bool = false,
tools: u8 = 0,
fingers: u8 = 0,
fingers_active: u16 = 0,
anchor_x: i32 = 0,
anchor_y: i32 = 0,
remainder_x: i64 = 0,
remainder_y: i64 = 0,
travel_x: i32 = 0,
travel_y: i32 = 0,

const Touchpad = @This();

pub const Report = union(enum) {
    none,
    motion: Motion,
    wheel: Wheel,
};

pub const Motion = struct {
    delta_x: i32,
    delta_y: i32,
};

pub const Wheel = struct {
    steps_vertical: i32,
    steps_horizontal: i32,
};

const tool_codes = [_]u16{
    evdev.BTN_TOOL_FINGER,
    evdev.BTN_TOOL_DOUBLETAP,
    evdev.BTN_TOOL_TRIPLETAP,
    evdev.BTN_TOOL_QUADTAP,
    evdev.BTN_TOOL_QUINTTAP,
};

const counts_per_inch: i64 = 1000;
const inch_tenths_of_millimetre: i64 = 254;
pub const wheel_step_counts: i32 = 100;

comptime {
    assert(tool_codes.len <= 8);
    assert(evdev.MT_SLOT_COUNT_MAX <= 16);
    assert(wheel_step_counts > 0);
}

pub fn of(fd: posix.fd_t) ?Touchpad {
    assert(fd >= 0);

    const x = evdev.abs_info(fd, evdev.ABS_X) catch return null;
    const y = evdev.abs_info(fd, evdev.ABS_Y) catch return null;

    if (x.minimum >= x.maximum) return null;
    if (y.minimum >= y.maximum) return null;

    var touchpad = Touchpad{
        .resolution_x = x.resolution,
        .resolution_y = y.resolution,
        .slot_count = Copy.slot_count_of(fd),
    };

    touchpad.read(fd);

    assert(touchpad.slot_count <= evdev.MT_SLOT_COUNT_MAX);

    return touchpad;
}

pub fn read(touchpad: *Touchpad, fd: posix.fd_t) void {
    assert(fd >= 0);

    var pressed: [evdev.KEY_BYTES]u8 = @splat(0);

    evdev.key_state(fd, &pressed) catch @memset(&pressed, 0);

    touchpad.contact = evdev.bit_is_set(&pressed, evdev.BTN_TOUCH);
    touchpad.tools = 0;

    for (tool_codes, 0..) |code, position| {
        if (evdev.bit_is_set(&pressed, code)) touchpad.tools |= @as(u8, 1) << @intCast(position);
    }

    if (evdev.abs_info(fd, evdev.ABS_X)) |info| touchpad.x = info.value else |_| {}
    if (evdev.abs_info(fd, evdev.ABS_Y)) |info| touchpad.y = info.value else |_| {}

    touchpad.read_slots(fd);
    touchpad.fingers = touchpad.finger_count();
    touchpad.fingers_active = touchpad.active;
    touchpad.anchor();
}

fn read_slots(touchpad: *Touchpad, fd: posix.fd_t) void {
    assert(fd >= 0);

    touchpad.active = 0;

    if (touchpad.slot_count == 0) return;

    if (evdev.abs_info(fd, evdev.ABS_MT_SLOT)) |info| touchpad.slot = info.value else |_| {}

    var tracking: [evdev.MT_SLOT_COUNT_MAX]i32 = @splat(-1);

    evdev.mt_slots(fd, evdev.ABS_MT_TRACKING_ID, &tracking) catch return;
    evdev.mt_slots(fd, evdev.ABS_MT_POSITION_X, &touchpad.slots_x) catch return;
    evdev.mt_slots(fd, evdev.ABS_MT_POSITION_Y, &touchpad.slots_y) catch return;

    for (tracking[0..touchpad.slot_count], 0..) |identifier, slot| {
        if (identifier >= 0) touchpad.active |= @as(u16, 1) << @intCast(slot);
    }
}

pub fn track(touchpad: *Touchpad, raw: *const evdev.Event) void {
    switch (raw.type) {
        evdev.EV_ABS => touchpad.track_axis(raw.code, raw.value),
        evdev.EV_KEY => touchpad.track_key(raw.code, raw.value != evdev.value_up),
        else => {},
    }
}

fn track_axis(touchpad: *Touchpad, code: u16, value: i32) void {
    const slot: ?u4 = if (touchpad.slot >= 0 and touchpad.slot < touchpad.slot_count)
        @intCast(touchpad.slot)
    else
        null;

    switch (code) {
        evdev.ABS_X => touchpad.x = value,
        evdev.ABS_Y => touchpad.y = value,
        evdev.ABS_MT_SLOT => touchpad.slot = value,
        evdev.ABS_MT_POSITION_X => if (slot) |index| {
            touchpad.slots_x[index] = value;
        },
        evdev.ABS_MT_POSITION_Y => if (slot) |index| {
            touchpad.slots_y[index] = value;
        },
        evdev.ABS_MT_TRACKING_ID => if (slot) |index| {
            const bit = @as(u16, 1) << index;

            if (value >= 0) touchpad.active |= bit else touchpad.active &= ~bit;
        },
        else => {},
    }
}

fn track_key(touchpad: *Touchpad, code: u16, down: bool) void {
    if (code == evdev.BTN_TOUCH) {
        touchpad.contact = down;

        return;
    }

    const position = std.mem.findScalar(u16, &tool_codes, code) orelse return;
    const bit = @as(u8, 1) << @intCast(position);

    if (down) touchpad.tools |= bit else touchpad.tools &= ~bit;
}

pub fn report(touchpad: *Touchpad) Report {
    const fingers = touchpad.finger_count();
    const landed = fingers > touchpad.fingers;
    const regrouped = touchpad.active != touchpad.fingers_active;
    const changed = fingers != touchpad.fingers or regrouped;

    touchpad.fingers = fingers;
    touchpad.fingers_active = touchpad.active;

    if (changed) touchpad.anchor();
    if (landed) return .{ .motion = .{ .delta_x = 0, .delta_y = 0 } };
    if (changed) return .none;

    return switch (fingers) {
        1 => touchpad.motion(),
        2 => touchpad.wheel(),
        else => .none,
    };
}

fn finger_count(touchpad: *const Touchpad) u8 {
    if (!touchpad.contact) return 0;
    if (touchpad.tools == 0) return 1;

    const highest = 7 - @clz(touchpad.tools);

    return @as(u8, highest) + 1;
}

fn anchor(touchpad: *Touchpad) void {
    const point = touchpad.centroid();

    touchpad.anchor_x = point[0];
    touchpad.anchor_y = point[1];
    touchpad.remainder_x = 0;
    touchpad.remainder_y = 0;
    touchpad.travel_x = 0;
    touchpad.travel_y = 0;
}

fn centroid(touchpad: *const Touchpad) [2]i32 {
    const count = @popCount(touchpad.active);

    if (count == 0) return .{ touchpad.x, touchpad.y };

    var sum_x: i64 = 0;
    var sum_y: i64 = 0;

    for (0..touchpad.slot_count) |slot| {
        if (touchpad.active & (@as(u16, 1) << @intCast(slot)) == 0) continue;

        sum_x += touchpad.slots_x[slot];
        sum_y += touchpad.slots_y[slot];
    }

    return .{
        @intCast(@divTrunc(sum_x, count)),
        @intCast(@divTrunc(sum_y, count)),
    };
}

fn step(touchpad: *Touchpad) ?[2]i32 {
    const point = touchpad.centroid();
    const units_x = point[0] -| touchpad.anchor_x;
    const units_y = point[1] -| touchpad.anchor_y;

    touchpad.anchor_x = point[0];
    touchpad.anchor_y = point[1];

    if (units_x == 0 and units_y == 0) return null;

    return .{
        counts_of(units_x, touchpad.resolution_x, &touchpad.remainder_x),
        counts_of(units_y, touchpad.resolution_y, &touchpad.remainder_y),
    };
}

fn motion(touchpad: *Touchpad) Report {
    const counts = touchpad.step() orelse return .none;

    return .{ .motion = .{ .delta_x = counts[0], .delta_y = counts[1] } };
}

fn wheel(touchpad: *Touchpad) Report {
    const counts = touchpad.step() orelse return .none;

    touchpad.travel_x +|= counts[0];
    touchpad.travel_y +|= counts[1];

    const steps_x = @divTrunc(touchpad.travel_x, wheel_step_counts);
    const steps_y = @divTrunc(touchpad.travel_y, wheel_step_counts);

    touchpad.travel_x -= steps_x * wheel_step_counts;
    touchpad.travel_y -= steps_y * wheel_step_counts;

    assert(@abs(touchpad.travel_x) < wheel_step_counts);
    assert(@abs(touchpad.travel_y) < wheel_step_counts);

    return .{ .wheel = .{ .steps_vertical = -steps_y, .steps_horizontal = steps_x } };
}

pub fn counts_of(units: i32, resolution: i32, remainder: *i64) i32 {
    if (resolution <= 0) return units;

    const divisor = @as(i64, resolution) * inch_tenths_of_millimetre;
    const scaled = remainder.* + @as(i64, units) * counts_per_inch * 10;
    const result = @divTrunc(scaled, divisor);

    remainder.* = scaled - result * divisor;

    assert(@abs(remainder.*) < divisor);

    return @intCast(std.math.clamp(result, std.math.minInt(i32), std.math.maxInt(i32)));
}

const testing = std.testing;

fn key_raw(code: u16, down: bool) evdev.Event {
    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_KEY,
        .code = code,
        .value = if (down) evdev.value_down else evdev.value_up,
    };
}

fn axis_raw(code: u16, value: i32) evdev.Event {
    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_ABS,
        .code = code,
        .value = value,
    };
}

fn finger(touchpad: *Touchpad, slot: i32, identifier: i32, x: i32, y: i32) void {
    touchpad.track(&axis_raw(evdev.ABS_MT_SLOT, slot));
    touchpad.track(&axis_raw(evdev.ABS_MT_TRACKING_ID, identifier));
    touchpad.track(&axis_raw(evdev.ABS_MT_POSITION_X, x));
    touchpad.track(&axis_raw(evdev.ABS_MT_POSITION_Y, y));
}

fn wheel_of(vertical: i32, horizontal: i32) Report {
    return .{ .wheel = .{ .steps_vertical = vertical, .steps_horizontal = horizontal } };
}

fn press(touchpad: *Touchpad, tool: u16) void {
    for (tool_codes) |code| touchpad.track(&key_raw(code, code == tool));

    touchpad.track(&key_raw(evdev.BTN_TOUCH, true));
}

test counts_of {
    var remainder: i64 = 0;

    try testing.expectEqual(@as(i32, 1000), counts_of(1016, 40, &remainder));
    try testing.expectEqual(@as(i64, 0), remainder);
    try testing.expectEqual(@as(i32, 7), counts_of(7, 0, &remainder));

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();

    for (0..64) |_| {
        const resolution = random.intRangeAtMost(i32, 1, 120);
        const divisor = @as(i64, resolution) * inch_tenths_of_millimetre;

        var total_units: i64 = 0;
        var total_counts: i64 = 0;

        remainder = 0;

        for (0..256) |_| {
            const units = random.intRangeAtMost(i32, -300, 300);

            total_units += units;
            total_counts += counts_of(units, resolution, &remainder);
        }

        const scaled = total_units * counts_per_inch * 10;

        try testing.expectEqual(scaled, total_counts * divisor + remainder);
        try testing.expect(@abs(remainder) < divisor);
    }
}

test "one finger moves the pointer and a landing reports no distance" {
    var touchpad = Touchpad{ .resolution_x = 40, .resolution_y = 40, .slot_count = 2 };

    try testing.expectEqual(Report.none, touchpad.report());

    press(&touchpad, evdev.BTN_TOOL_FINGER);
    finger(&touchpad, 0, 1, 1000, 500);

    try testing.expectEqual(Report{ .motion = .{ .delta_x = 0, .delta_y = 0 } }, touchpad.report());

    finger(&touchpad, 0, 1, 2016, 246);

    const travel = Report{ .motion = .{ .delta_x = 1000, .delta_y = -250 } };

    try testing.expectEqual(travel, touchpad.report());
    try testing.expectEqual(Report.none, touchpad.report());
}

test "a second finger landing is reported and two fingers scroll in wheel steps" {
    var touchpad = Touchpad{ .resolution_x = 40, .resolution_y = 40, .slot_count = 2 };

    press(&touchpad, evdev.BTN_TOOL_FINGER);
    finger(&touchpad, 0, 1, 1000, 1000);

    _ = touchpad.report();

    press(&touchpad, evdev.BTN_TOOL_DOUBLETAP);
    finger(&touchpad, 1, 2, 2000, 1000);

    try testing.expectEqual(Report{ .motion = .{ .delta_x = 0, .delta_y = 0 } }, touchpad.report());

    finger(&touchpad, 0, 1, 1000, 1508);
    finger(&touchpad, 1, 2, 2000, 1508);

    try testing.expectEqual(wheel_of(-5, 0), touchpad.report());

    finger(&touchpad, 0, 1, 1000, 1381);
    finger(&touchpad, 1, 2, 2000, 1381);

    try testing.expectEqual(wheel_of(1, 0), touchpad.report());

    finger(&touchpad, 0, 1, 1000, 1371);
    finger(&touchpad, 1, 2, 2000, 1371);

    try testing.expectEqual(wheel_of(0, 0), touchpad.report());

    finger(&touchpad, 0, 1, 1508, 1371);
    finger(&touchpad, 1, 2, 2508, 1371);

    try testing.expectEqual(wheel_of(0, 5), touchpad.report());
}

test "two fingers landing in one frame are reported once and three fingers only land" {
    var touchpad = Touchpad{ .resolution_x = 40, .resolution_y = 40, .slot_count = 3 };

    press(&touchpad, evdev.BTN_TOOL_DOUBLETAP);
    finger(&touchpad, 0, 1, 1000, 1000);
    finger(&touchpad, 1, 2, 2000, 1000);

    try testing.expectEqual(Report{ .motion = .{ .delta_x = 0, .delta_y = 0 } }, touchpad.report());
    try testing.expectEqual(Report.none, touchpad.report());

    press(&touchpad, evdev.BTN_TOOL_TRIPLETAP);
    finger(&touchpad, 2, 3, 3000, 1000);

    try testing.expectEqual(Report{ .motion = .{ .delta_x = 0, .delta_y = 0 } }, touchpad.report());

    finger(&touchpad, 2, 3, 3500, 1500);

    try testing.expectEqual(Report.none, touchpad.report());

    touchpad.track(&key_raw(evdev.BTN_TOUCH, false));

    try testing.expectEqual(Report.none, touchpad.report());
    try testing.expectEqual(@as(u8, 0), touchpad.fingers);
}

test "a lifted finger regroups the rest without reporting a jump" {
    var touchpad = Touchpad{ .resolution_x = 40, .resolution_y = 40, .slot_count = 2 };

    press(&touchpad, evdev.BTN_TOOL_DOUBLETAP);
    finger(&touchpad, 0, 1, 1000, 1000);
    finger(&touchpad, 1, 2, 3000, 3000);

    _ = touchpad.report();

    press(&touchpad, evdev.BTN_TOOL_FINGER);
    finger(&touchpad, 1, -1, 3000, 3000);

    try testing.expectEqual(Report.none, touchpad.report());

    finger(&touchpad, 0, 1, 1254, 1000);

    const travel = Report{ .motion = .{ .delta_x = 250, .delta_y = 0 } };

    try testing.expectEqual(travel, touchpad.report());
}

test "two finger travel converts to wheel steps without losing distance" {
    var prng = std.Random.DefaultPrng.init(0x7ea1);
    const random = prng.random();

    var touchpad = Touchpad{ .resolution_x = 31, .resolution_y = 17, .slot_count = 2 };

    press(&touchpad, evdev.BTN_TOOL_DOUBLETAP);
    finger(&touchpad, 0, 1, 0, 0);
    finger(&touchpad, 1, 2, 0, 0);

    _ = touchpad.report();

    var y: i32 = 0;
    var steps: i64 = 0;

    for (0..512) |_| {
        y += random.intRangeAtMost(i32, -40, 40);

        finger(&touchpad, 0, 1, 0, y);
        finger(&touchpad, 1, 2, 0, y);

        switch (touchpad.report()) {
            .wheel => |event| steps += event.steps_vertical,
            .none => {},
            .motion => return error.UnexpectedMotion,
        }
    }

    const counts = -steps * wheel_step_counts + touchpad.travel_y;
    const divisor = 17 * inch_tenths_of_millimetre;
    const scaled = @as(i64, y) * counts_per_inch * 10;

    try testing.expectEqual(scaled, counts * divisor + touchpad.remainder_y);
}
