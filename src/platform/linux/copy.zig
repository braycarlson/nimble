const std = @import("std");

const evdev = @import("evdev.zig");
const uinput = @import("uinput.zig");

const assert = std.debug.assert;
const linux = std.os.linux;
const posix = std.posix;

device: uinput.Device = .{},
mode: Mode = .event,
suppressed: bool = false,
slot_count: u8 = 0,
slot: i32 = 0,

const Copy = @This();
const CopyError = evdev.QueryError || uinput.WriteError;

pub const Mode = enum(u8) {
    event,
    frame,

    pub fn of(kind: uinput.Kind) Mode {
        return switch (kind) {
            .keyboard, .mouse, .tablet => .event,
            .touchpad, .touchscreen, .pen => .frame,
        };
    }
};

const light_batch_max: usize = 16;
const light_reads_max: u16 = 8;
const mt_code_count: u16 = evdev.ABS_MT_LAST - evdev.ABS_MT_FIRST + 1;

comptime {
    assert(evdev.ABS_MT_TOOL_TYPE >= evdev.ABS_MT_FIRST);
    assert(evdev.ABS_MT_TOOL_TYPE <= evdev.ABS_MT_LAST);
    assert(mt_code_count == 14);
}

pub fn is_attached(copy: *const Copy) bool {
    return copy.device.is_open();
}

pub fn attach(copy: *Copy, fd: posix.fd_t, kind: uinput.Kind, stamp_ms: i64) uinput.Error!void {
    assert(fd >= 0);
    assert(stamp_ms >= 0);
    assert(!copy.is_attached());

    copy.device = try uinput.clone(fd, kind, stamp_ms);
    copy.mode = Mode.of(kind);
    copy.suppressed = false;
    copy.slot_count = slot_count_of(fd);
    copy.slot = 0;

    if (copy.slot_count > 0) {
        if (evdev.abs_info(fd, evdev.ABS_MT_SLOT)) |info| {
            copy.slot = info.value;
        } else |err| switch (err) {
            error.QueryFailed => {},
        }
    }

    assert(copy.is_attached());
    assert(copy.slot_count <= evdev.MT_SLOT_COUNT_MAX);
}

pub fn slot_count_of(fd: posix.fd_t) u8 {
    assert(fd >= 0);

    const slots = evdev.abs_info(fd, evdev.ABS_MT_SLOT) catch |err| switch (err) {
        error.QueryFailed => return 0,
    };

    const count: u8 = @intCast(std.math.clamp(slots.maximum + 1, 0, evdev.MT_SLOT_COUNT_MAX));

    assert(count <= evdev.MT_SLOT_COUNT_MAX);

    return count;
}

pub fn detach(copy: *Copy) void {
    copy.device.destroy();
    copy.suppressed = false;

    assert(!copy.is_attached());
}

pub fn forward(copy: *Copy, events: []const evdev.Event, keeps: []const bool) void {
    assert(copy.is_attached());
    assert(copy.mode == .event);
    assert(events.len == keeps.len);

    var wrote = false;

    for (events, keeps) |*raw, keep| {
        if (raw.type == evdev.EV_LED) continue;
        if (!should_forward(&copy.device, raw, keep)) continue;

        copy.device.emit(raw.type, raw.code, raw.value) catch |err| switch (err) {
            error.WriteFailed => return,
        };

        wrote = true;
    }

    if (wrote) {
        copy.device.sync() catch |err| switch (err) {
            error.WriteFailed => return,
        };
    }
}

pub fn should_forward(target: *const uinput.Device, raw: *const evdev.Event, keep: bool) bool {
    if (raw.type != evdev.EV_KEY) {
        return keep;
    }

    const held = target.is_down(raw.code);

    if (raw.value == evdev.value_up) {
        return held;
    }

    if (raw.value == evdev.value_repeat) {
        return keep and held;
    }

    return keep;
}

pub fn relay(copy: *Copy, fd: posix.fd_t, events: []const evdev.Event, verdict: Verdict) void {
    assert(fd >= 0);
    assert(copy.is_attached());
    assert(copy.mode == .frame);

    if (verdict.blocked) {
        if (!copy.suppressed) copy.suppress();
    }

    if (!copy.suppressed) {
        copy.forward_frame(events);

        return;
    }

    if (verdict.idle) {
        copy.suppressed = false;
        copy.replay(fd);
    }
}

pub const Verdict = struct {
    blocked: bool,
    idle: bool,
};

pub fn resync(copy: *Copy, fd: posix.fd_t) void {
    assert(fd >= 0);

    if (!copy.is_attached()) return;

    switch (copy.mode) {
        .event => copy.release_stale(fd),
        .frame => if (!copy.suppressed) copy.replay(fd),
    }
}

pub fn drain_lights(copy: *Copy, source: posix.fd_t) bool {
    assert(source >= 0);
    assert(copy.is_attached());

    var reads: u16 = 0;

    while (reads < light_reads_max) : (reads += 1) {
        var batch: [light_batch_max]evdev.Event = undefined;

        const count = evdev.read_events(copy.device.fd, &batch) catch |err| switch (err) {
            error.ReadFailed => return false,
        };

        if (count == 0) return true;

        for (batch[0..count]) |*raw| {
            if (raw.type != evdev.EV_LED) continue;

            evdev.write_event(source, evdev.EV_LED, raw.code, raw.value) catch |err| switch (err) {
                error.WriteFailed => return false,
            };
        }
    }

    assert(reads == light_reads_max);

    return true;
}

fn forward_frame(copy: *Copy, events: []const evdev.Event) void {
    assert(copy.is_attached());
    assert(!copy.suppressed);

    for (events) |*raw| {
        copy.device.emit(raw.type, raw.code, raw.value) catch |err| switch (err) {
            error.WriteFailed => return,
        };

        if (raw.type == evdev.EV_ABS) {
            if (raw.code == evdev.ABS_MT_SLOT) copy.slot = raw.value;
        }
    }

    copy.device.sync() catch |err| switch (err) {
        error.WriteFailed => return,
    };
}

fn suppress(copy: *Copy) void {
    assert(copy.is_attached());
    assert(!copy.suppressed);

    copy.suppressed = true;

    if (copy.slot_count == 0) {
        copy.device.release_pressed();

        return;
    }

    copy.release_slots() catch |err| switch (err) {
        error.WriteFailed => return,
    };

    assert(copy.suppressed);
}

fn release_slots(copy: *Copy) uinput.WriteError!void {
    assert(copy.is_attached());
    assert(copy.slot_count > 0);

    var slot: u8 = 0;

    while (slot < copy.slot_count) : (slot += 1) {
        try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_SLOT, slot);
        try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_TOOL_TYPE, evdev.MT_TOOL_PALM);
    }

    try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_SLOT, copy.slot);

    var code: u16 = evdev.BTN_MOUSE;

    while (code < evdev.BTN_JOYSTICK) : (code += 1) {
        if (copy.device.is_down(code)) {
            try copy.device.emit(evdev.EV_KEY, code, evdev.value_up);
        }
    }

    try copy.device.sync();
}

fn release_stale(copy: *Copy, fd: posix.fd_t) void {
    assert(fd >= 0);
    assert(copy.mode == .event);

    copy.release_unheld(fd) catch |err| switch (err) {
        error.QueryFailed, error.WriteFailed => return,
    };
}

fn release_unheld(copy: *Copy, fd: posix.fd_t) CopyError!void {
    assert(fd >= 0);
    assert(copy.is_attached());

    var pressed: [evdev.KEY_BYTES]u8 = @splat(0);

    try evdev.key_state(fd, &pressed);

    var code: u16 = 0;
    var wrote = false;

    while (code <= evdev.KEY_MAX) : (code += 1) {
        if (!copy.device.is_down(code)) continue;
        if (evdev.bit_is_set(&pressed, code)) continue;

        try copy.device.emit(evdev.EV_KEY, code, evdev.value_up);

        wrote = true;
    }

    assert(code == evdev.KEY_MAX + 1);

    if (wrote) try copy.device.sync();
}

fn replay(copy: *Copy, fd: posix.fd_t) void {
    assert(fd >= 0);
    assert(copy.is_attached());
    assert(!copy.suppressed);

    copy.replay_state(fd) catch |err| switch (err) {
        error.QueryFailed, error.WriteFailed => return,
    };
}

fn replay_state(copy: *Copy, fd: posix.fd_t) CopyError!void {
    assert(fd >= 0);
    assert(copy.is_attached());

    var axes: [evdev.ABS_BYTES]u8 = @splat(0);

    try evdev.abs_bits(fd, &axes);

    try copy.replay_keys(fd);
    try copy.replay_axes(fd, &axes);
    try copy.replay_slots(fd, &axes);
    try copy.device.sync();
}

fn replay_keys(copy: *Copy, fd: posix.fd_t) CopyError!void {
    assert(fd >= 0);

    var capable: [evdev.KEY_BYTES]u8 = @splat(0);
    var pressed: [evdev.KEY_BYTES]u8 = @splat(0);

    try evdev.key_bits(fd, &capable);
    try evdev.key_state(fd, &pressed);

    var code: u16 = 0;

    while (code <= evdev.KEY_MAX) : (code += 1) {
        if (!evdev.bit_is_set(&capable, code)) continue;

        const down = evdev.bit_is_set(&pressed, code);
        const value = if (down) evdev.value_down else evdev.value_up;

        try copy.device.emit(evdev.EV_KEY, code, value);
    }

    assert(code == evdev.KEY_MAX + 1);
}

fn replay_axes(copy: *Copy, fd: posix.fd_t, axes: *const [evdev.ABS_BYTES]u8) CopyError!void {
    assert(fd >= 0);

    var code: u16 = 0;

    while (code < evdev.ABS_MT_SLOT) : (code += 1) {
        if (!evdev.bit_is_set(axes, code)) continue;

        const info = try evdev.abs_info(fd, code);

        try copy.device.emit(evdev.EV_ABS, code, info.value);
    }

    assert(code == evdev.ABS_MT_SLOT);
}

fn replay_slots(copy: *Copy, fd: posix.fd_t, axes: *const [evdev.ABS_BYTES]u8) CopyError!void {
    assert(fd >= 0);

    if (copy.slot_count == 0) return;

    var values: [mt_code_count][evdev.MT_SLOT_COUNT_MAX]i32 = @splat(@splat(0));

    for (0..mt_code_count) |offset| {
        const code: u16 = evdev.ABS_MT_FIRST + @as(u16, @intCast(offset));

        if (evdev.bit_is_set(axes, code)) try evdev.mt_slots(fd, code, &values[offset]);
    }

    const native_tool = evdev.bit_is_set(axes, evdev.ABS_MT_TOOL_TYPE);

    for (0..copy.slot_count) |slot| {
        try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_SLOT, @intCast(slot));

        for (0..mt_code_count) |offset| {
            const code: u16 = evdev.ABS_MT_FIRST + @as(u16, @intCast(offset));

            if (evdev.bit_is_set(axes, code)) {
                try copy.device.emit(evdev.EV_ABS, code, values[offset][slot]);
            }
        }

        if (!native_tool) {
            try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_TOOL_TYPE, evdev.MT_TOOL_FINGER);
        }
    }

    const current = (try evdev.abs_info(fd, evdev.ABS_MT_SLOT)).value;

    try copy.device.emit(evdev.EV_ABS, evdev.ABS_MT_SLOT, current);

    copy.slot = current;
}

const testing = std.testing;

fn capture_close(copy: *Copy, pair: *const [2]i32) void {
    copy.* = .{};

    _ = linux.close(pair[0]);
    _ = linux.close(pair[1]);
}

fn capture_open(copy: *Copy, pair: *[2]i32) !void {
    const status = linux.pipe2(pair, .{ .CLOEXEC = true, .NONBLOCK = true });

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(status));

    copy.* = .{
        .device = .{ .fd = pair[1], .kind = .touchpad },
        .mode = .frame,
        .slot_count = 2,
        .slot = 1,
    };

    copy.device.pressed[evdev.BTN_LEFT / 8] |= @as(u8, 1) << @truncate(evdev.BTN_LEFT % 8);
}

fn key_raw(code: u16, value: i32) evdev.Event {
    assert(code <= evdev.KEY_MAX);

    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_KEY,
        .code = code,
        .value = value,
    };
}

test "a key up always follows a forwarded key down, even when blocked" {
    var target = uinput.Device{};

    const down = key_raw(30, evdev.value_down);
    const up = key_raw(30, evdev.value_up);

    try testing.expect(!should_forward(&target, &up, true));
    try testing.expect(should_forward(&target, &down, true));

    target.pressed[30 / 8] |= @as(u8, 1) << @truncate(30 % 8);

    try testing.expect(should_forward(&target, &up, false));
    try testing.expect(should_forward(&target, &up, true));
}

test "a key value outside up, down, and repeat is forwarded like a press" {
    const target = uinput.Device{};
    const odd = key_raw(30, 7);

    try testing.expect(should_forward(&target, &odd, true));
    try testing.expect(!should_forward(&target, &odd, false));
}

test "a blocked key down suppresses its repeats until the key is released" {
    var target = uinput.Device{};

    const repeat = key_raw(30, evdev.value_repeat);

    try testing.expect(!should_forward(&target, &repeat, true));
    try testing.expect(!should_forward(&target, &repeat, false));

    target.pressed[30 / 8] |= @as(u8, 1) << @truncate(30 % 8);

    try testing.expect(should_forward(&target, &repeat, true));
    try testing.expect(!should_forward(&target, &repeat, false));
}

test "non key events follow the middleware verdict unchanged" {
    const target = uinput.Device{};

    const motion = evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_REL,
        .code = evdev.REL_X,
        .value = 3,
    };

    try testing.expect(should_forward(&target, &motion, true));
    try testing.expect(!should_forward(&target, &motion, false));
}

test "touch, pen, and touchpad copies relay whole frames, the rest relay events" {
    try testing.expectEqual(Mode.event, Mode.of(.keyboard));
    try testing.expectEqual(Mode.event, Mode.of(.mouse));
    try testing.expectEqual(Mode.frame, Mode.of(.touchpad));
    try testing.expectEqual(Mode.frame, Mode.of(.touchscreen));
    try testing.expectEqual(Mode.frame, Mode.of(.pen));
}

test "a blocked frame lifts every slot, restores the current slot, and releases the buttons" {
    var copy: Copy = undefined;
    var pair: [2]i32 = undefined;

    try capture_open(&copy, &pair);
    defer capture_close(&copy, &pair);

    copy.relay(pair[0], &.{}, .{ .blocked = true, .idle = false });

    const expected = [_][3]i32{
        .{ evdev.EV_ABS, evdev.ABS_MT_SLOT, 0 },
        .{ evdev.EV_ABS, evdev.ABS_MT_TOOL_TYPE, evdev.MT_TOOL_PALM },
        .{ evdev.EV_ABS, evdev.ABS_MT_SLOT, 1 },
        .{ evdev.EV_ABS, evdev.ABS_MT_TOOL_TYPE, evdev.MT_TOOL_PALM },
        .{ evdev.EV_ABS, evdev.ABS_MT_SLOT, 1 },
        .{ evdev.EV_KEY, evdev.BTN_LEFT, evdev.value_up },
        .{ evdev.EV_SYN, evdev.SYN_REPORT, 0 },
    };

    var events: [expected.len + 1]evdev.Event = undefined;

    const count = try evdev.read_events(pair[0], &events);

    try testing.expectEqual(expected.len, count);

    for (expected, events[0..count]) |fields, *event| {
        try testing.expectEqual(fields, [3]i32{ event.type, event.code, event.value });
    }

    try testing.expect(copy.suppressed);
    try testing.expect(!copy.device.is_down(evdev.BTN_LEFT));
}

test "a blocked frame stays suppressed when the release cannot be written" {
    var copy: Copy = undefined;
    var pair: [2]i32 = undefined;

    try capture_open(&copy, &pair);
    defer capture_close(&copy, &pair);

    copy.device.fd = pair[0];

    copy.relay(pair[0], &.{}, .{ .blocked = true, .idle = false });

    try testing.expect(copy.suppressed);
    try testing.expect(copy.device.is_down(evdev.BTN_LEFT));
}
