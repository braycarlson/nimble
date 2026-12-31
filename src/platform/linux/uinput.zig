const std = @import("std");

const evdev = @import("evdev.zig");
const keycode = @import("../../keycode.zig");
const mapping = @import("keycode.zig");
const position_module = @import("../../position.zig");
const time = @import("time.zig");

const assert = std.debug.assert;

const linux = std.os.linux;
const posix = std.posix;

const EventCode = u16;
const EventKind = u16;
const EventValue = i32;
const Keycode = keycode.Keycode;
const Position = position_module.Position;

pub const path = "/dev/uinput";
pub const name_bytes_max: usize = 80;
pub const name_prefix = "nimble";
const pid_digits_max: usize = 10;
const stamp_digits_max: usize = 19;
pub const vendor: u16 = 0x6e6d;
pub const product_keyboard: u16 = 0x0001;
pub const product_mouse: u16 = 0x0002;
pub const product_tablet: u16 = 0x0003;
pub const product_touchpad: u16 = 0x0004;
pub const product_touchscreen: u16 = 0x0005;
pub const product_pen: u16 = 0x0006;
pub const tablet_axis_max: i32 = evdev.ABS_RANGE_MAX;
pub const version: u16 = 1;

pub const Error = error{
    DeviceCreateFailed,
    Inaccessible,
    SetupFailed,
    WriteFailed,
};

pub const WriteError = error{WriteFailed};

const UI_SET_EVBIT = linux.IOCTL.IOW('U', 100, i32);
const UI_SET_KEYBIT = linux.IOCTL.IOW('U', 101, i32);
const UI_SET_RELBIT = linux.IOCTL.IOW('U', 102, i32);
const UI_SET_ABSBIT = linux.IOCTL.IOW('U', 103, i32);
const UI_SET_MSCBIT = linux.IOCTL.IOW('U', 104, i32);
const UI_SET_LEDBIT = linux.IOCTL.IOW('U', 105, i32);
const UI_SET_SWBIT = linux.IOCTL.IOW('U', 109, i32);
const UI_SET_PROPBIT = linux.IOCTL.IOW('U', 110, i32);
const UI_DEV_CREATE = linux.IOCTL.IO('U', 1);
const UI_DEV_DESTROY = linux.IOCTL.IO('U', 2);
const UI_DEV_SETUP = linux.IOCTL.IOW('U', 3, SetupInfo);
const UI_ABS_SETUP = linux.IOCTL.IOW('U', 4, AbsoluteSetup);

const InputId = evdev.InputId;

const SetupInfo = extern struct {
    id: InputId,
    name: [name_bytes_max]u8,
    ff_effects_max: u32,
};

const AbsoluteSetup = extern struct {
    code: u16,
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
};

pub const Kind = enum(u8) {
    keyboard,
    mouse,
    tablet,
    touchpad,
    touchscreen,
    pen,

    pub fn label(kind: Kind) []const u8 {
        return switch (kind) {
            .keyboard => name_prefix ++ " virtual keyboard",
            .mouse => name_prefix ++ " virtual mouse",
            .tablet => name_prefix ++ " virtual tablet",
            .touchpad => name_prefix ++ " virtual touchpad",
            .touchscreen => name_prefix ++ " virtual touchscreen",
            .pen => name_prefix ++ " virtual pen",
        };
    }

    pub fn product(kind: Kind) u16 {
        return switch (kind) {
            .keyboard => product_keyboard,
            .mouse => product_mouse,
            .tablet => product_tablet,
            .touchpad => product_touchpad,
            .touchscreen => product_touchscreen,
            .pen => product_pen,
        };
    }

    pub fn is_created(kind: Kind) bool {
        return switch (kind) {
            .keyboard, .mouse, .tablet => true,
            .touchpad, .touchscreen, .pen => false,
        };
    }
};

pub const Role = enum(u8) {
    relay,
    inject,

    pub fn word(role: Role) []const u8 {
        return switch (role) {
            .relay => "relay",
            .inject => "inject",
        };
    }
};

pub const Label = struct {
    pid: u32,
    stamp_ms: i64,
    relay: bool,
};

comptime {
    const budget = 1 + pid_digits_max + 1 + stamp_digits_max + 1 + Role.inject.word().len;

    for (std.enums.values(Kind)) |kind| {
        assert(kind.label().len + budget < name_bytes_max);
    }

    assert(UI_SET_PROPBIT > UI_SET_MSCBIT);
    assert(tablet_axis_max > 0);
    assert(Role.relay.word().len <= Role.inject.word().len);
}

pub fn identity_of(kind: Kind) InputId {
    return InputId{
        .bustype = evdev.BUS_VIRTUAL,
        .vendor = vendor,
        .product = kind.product(),
        .version = version,
    };
}

pub fn is_family(id: *const InputId) bool {
    for (std.enums.values(Kind)) |kind| {
        const family = identity_of(kind);

        if (id.eql(&family)) return true;
    }

    return false;
}

pub fn pid_self() u32 {
    const pid = linux.getpid();

    assert(pid > 0);

    return @intCast(pid);
}

pub fn parse_label(label: []const u8) ?Label {
    assert(label.len <= evdev.NAME_BYTES);

    const role_space = std.mem.findScalarLast(u8, label, ' ') orelse return null;
    const role = label[role_space + 1 ..];
    const relay = std.mem.eql(u8, role, Role.relay.word());
    const inject = std.mem.eql(u8, role, Role.inject.word());

    if (!relay) {
        if (!inject) return null;
    }

    const head = label[0..role_space];
    const stamp_space = std.mem.findScalarLast(u8, head, ' ') orelse return null;
    const stamp_digits = head[stamp_space + 1 ..];
    if (stamp_digits.len == 0) return null;
    if (stamp_digits.len > stamp_digits_max) return null;

    const rest = head[0..stamp_space];
    const pid_space = std.mem.findScalarLast(u8, rest, ' ') orelse return null;
    const pid_digits = rest[pid_space + 1 ..];
    if (pid_digits.len == 0) return null;
    if (pid_digits.len > pid_digits_max) return null;

    const stamp_ms = std.fmt.parseInt(i64, stamp_digits, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    const pid = std.fmt.parseInt(u32, pid_digits, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    if (stamp_ms < 0) {
        return null;
    }

    return Label{ .pid = pid, .stamp_ms = stamp_ms, .relay = relay };
}

pub const Device = struct {
    fd: posix.fd_t = -1,
    kind: Kind = .keyboard,
    stamp_ms: i64 = 0,
    pressed: [evdev.KEY_BYTES]u8 = @splat(0),

    pub fn is_open(device: *const Device) bool {
        return device.fd >= 0;
    }

    pub fn is_down(device: *const Device, code: u16) bool {
        if (code > evdev.KEY_MAX) {
            return false;
        }

        return evdev.bit_is_set(&device.pressed, code);
    }

    pub fn emit(
        device: *Device,
        kind: EventKind,
        code: EventCode,
        value: EventValue,
    ) WriteError!void {
        assert(device.is_open());

        const event = evdev.Event{
            .time = .{ .sec = 0, .usec = 0 },
            .type = kind,
            .code = code,
            .value = value,
        };

        const bytes = std.mem.asBytes(&event);
        const written = linux.write(device.fd, bytes.ptr, bytes.len);

        if (linux.errno(written) != .SUCCESS) {
            return error.WriteFailed;
        }

        if (kind == evdev.EV_KEY) {
            if (code <= evdev.KEY_MAX) device.track(code, value);
        }
    }

    fn track(device: *Device, code: u16, value: i32) void {
        assert(code <= evdev.KEY_MAX);

        const byte = code / 8;
        const bit = @as(u8, 1) << @truncate(code % 8);

        if (value == evdev.value_up) {
            device.pressed[byte] &= ~bit;
        } else {
            device.pressed[byte] |= bit;
        }
    }

    pub fn sync(device: *Device) WriteError!void {
        return device.emit(evdev.EV_SYN, evdev.SYN_REPORT, 0);
    }

    pub fn replay_switches(device: *Device, source: posix.fd_t) Error!void {
        assert(device.is_open());
        assert(source >= 0);

        var capable: [evdev.SW_BYTES]u8 = @splat(0);
        var state: [evdev.SW_BYTES]u8 = @splat(0);

        evdev.switch_bits(source, &capable) catch return Error.SetupFailed;
        if (std.mem.allEqual(u8, &capable, 0)) return;
        evdev.switch_state(source, &state) catch return Error.SetupFailed;

        var code: u16 = 0;

        while (code <= evdev.SW_MAX) : (code += 1) {
            if (!evdev.bit_is_set(&capable, code)) continue;

            const value: i32 = @intFromBool(evdev.bit_is_set(&state, code));

            try device.emit(evdev.EV_SW, code, value);
        }

        assert(code == evdev.SW_MAX + 1);

        try device.sync();
    }

    pub fn release_pressed(device: *Device) void {
        if (!device.is_open()) {
            return;
        }

        var code: u16 = 0;
        var wrote = false;

        while (code <= evdev.KEY_MAX) : (code += 1) {
            if (!evdev.bit_is_set(&device.pressed, code)) {
                continue;
            }

            device.emit(evdev.EV_KEY, code, evdev.value_up) catch |err| switch (err) {
                error.WriteFailed => return,
            };

            wrote = true;
        }

        assert(code == evdev.KEY_MAX + 1);

        if (wrote) {
            device.sync() catch |err| switch (err) {
                error.WriteFailed => return,
            };
        }
    }

    pub fn dummy(device: *Device) WriteError!void {
        assert(device.kind == .keyboard);

        try device.emit(evdev.EV_KEY, evdev.KEY_UNKNOWN, evdev.value_down);
        try device.sync();
        try device.emit(evdev.EV_KEY, evdev.KEY_UNKNOWN, evdev.value_up);
        try device.sync();

        assert(!device.is_down(evdev.KEY_UNKNOWN));
    }

    pub fn key(device: *Device, code: Keycode, down: bool) WriteError!void {
        assert(device.kind == .keyboard);

        const native = mapping.to_native(code) orelse return;
        const value: i32 = if (down) evdev.value_down else evdev.value_up;

        try device.emit(evdev.EV_KEY, native, value);
        try device.sync();
    }

    pub fn button(device: *Device, code: u16, down: bool) WriteError!void {
        assert(device.kind == .mouse);
        assert(code >= evdev.BTN_LEFT);
        assert(code <= evdev.BTN_EXTRA);

        const value: i32 = if (down) evdev.value_down else evdev.value_up;

        try device.emit(evdev.EV_KEY, code, value);
        try device.sync();
    }

    pub fn move_relative(device: *Device, offset: Position) WriteError!void {
        assert(device.kind == .mouse);

        if (offset.x != 0) {
            try device.emit(evdev.EV_REL, evdev.REL_X, offset.x);
        }

        if (offset.y != 0) {
            try device.emit(evdev.EV_REL, evdev.REL_Y, offset.y);
        }

        try device.sync();
    }

    pub fn move_absolute(device: *Device, x: i32, y: i32) WriteError!void {
        assert(device.kind == .tablet);
        assert(x >= 0);
        assert(x <= tablet_axis_max);
        assert(y >= 0);
        assert(y <= tablet_axis_max);

        try device.emit(evdev.EV_ABS, evdev.ABS_X, x);
        try device.emit(evdev.EV_ABS, evdev.ABS_Y, y);
        try device.sync();
    }

    pub fn scroll(device: *Device, vertical: i32, horizontal: i32) WriteError!void {
        assert(device.kind == .mouse);
        if (vertical == 0) assert(horizontal != 0);

        if (vertical != 0) {
            try device.emit(evdev.EV_REL, evdev.REL_WHEEL, vertical);
        }

        if (horizontal != 0) {
            try device.emit(evdev.EV_REL, evdev.REL_HWHEEL, horizontal);
        }

        try device.sync();
    }

    pub fn destroy(device: *Device) void {
        if (!device.is_open()) {
            return;
        }

        _ = linux.ioctl(device.fd, UI_DEV_DESTROY, 0);
        _ = linux.close(device.fd);

        device.fd = -1;
        device.pressed = @splat(0);

        assert(!device.is_open());
    }
};

pub fn create(kind: Kind, role: Role) Error!Device {
    assert(kind.is_created());

    const flags = posix.O{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true };

    const fd = posix.openatZ(posix.AT.FDCWD, path, flags, 0) catch {
        return Error.Inaccessible;
    };

    errdefer _ = linux.close(fd);

    const stamp_ms = time.now_ms();

    assert(stamp_ms >= 0);

    try enable(fd, kind);
    try setup(fd, identity_of(kind), kind, role, stamp_ms);

    const status = linux.ioctl(fd, UI_DEV_CREATE, 0);

    if (linux.errno(status) != .SUCCESS) {
        return Error.DeviceCreateFailed;
    }

    return Device{ .fd = fd, .kind = kind, .stamp_ms = stamp_ms };
}

pub fn clone(source: posix.fd_t, kind: Kind, stamp_ms: i64) Error!Device {
    assert(source >= 0);
    assert(stamp_ms >= 0);

    const flags = posix.O{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true };

    const fd = posix.openatZ(posix.AT.FDCWD, path, flags, 0) catch {
        return Error.Inaccessible;
    };

    errdefer _ = linux.close(fd);

    const identity = evdev.identity(source) catch return Error.SetupFailed;

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_SYN);
    try clone_keys(fd, source);
    try clone_relative(fd, source);
    try clone_axes(fd, source);
    try clone_extras(fd, source);
    try clone_switches(fd, source);
    try setup(fd, identity, kind, .relay, stamp_ms);

    const status = linux.ioctl(fd, UI_DEV_CREATE, 0);

    if (linux.errno(status) != .SUCCESS) {
        return Error.DeviceCreateFailed;
    }

    var device = Device{ .fd = fd, .kind = kind, .stamp_ms = stamp_ms };

    try device.replay_switches(source);

    return device;
}

fn clone_keys(fd: posix.fd_t, source: posix.fd_t) Error!void {
    assert(fd >= 0);
    assert(source >= 0);

    var keys: [evdev.KEY_BYTES]u8 = @splat(0);

    evdev.key_bits(source, &keys) catch return Error.SetupFailed;

    if (std.mem.allEqual(u8, &keys, 0)) return;

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_KEY);

    var code: u16 = 0;

    while (code <= evdev.KEY_MAX) : (code += 1) {
        if (evdev.bit_is_set(&keys, code)) try set_bit(fd, UI_SET_KEYBIT, code);
    }

    assert(code == evdev.KEY_MAX + 1);
}

fn clone_relative(fd: posix.fd_t, source: posix.fd_t) Error!void {
    assert(fd >= 0);
    assert(source >= 0);

    var axes: [evdev.REL_BYTES]u8 = @splat(0);

    evdev.rel_bits(source, &axes) catch return Error.SetupFailed;

    if (std.mem.allEqual(u8, &axes, 0)) return;

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_REL);

    var code: u16 = 0;

    while (code <= evdev.REL_MAX) : (code += 1) {
        if (evdev.bit_is_set(&axes, code)) try set_bit(fd, UI_SET_RELBIT, code);
    }

    assert(code == evdev.REL_MAX + 1);
}

fn clone_axes(fd: posix.fd_t, source: posix.fd_t) Error!void {
    assert(fd >= 0);
    assert(source >= 0);

    var axes: [evdev.ABS_BYTES]u8 = @splat(0);

    evdev.abs_bits(source, &axes) catch return Error.SetupFailed;

    if (std.mem.allEqual(u8, &axes, 0)) return;

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_ABS);

    var code: u16 = 0;

    while (code <= evdev.ABS_MAX) : (code += 1) {
        if (!evdev.bit_is_set(&axes, code)) continue;

        const info = evdev.abs_info(source, code) catch return Error.SetupFailed;

        try set_axis(fd, code, info);
    }

    assert(code == evdev.ABS_MAX + 1);

    if (!evdev.bit_is_set(&axes, evdev.ABS_MT_SLOT)) return;
    if (evdev.bit_is_set(&axes, evdev.ABS_MT_TOOL_TYPE)) return;

    const tool = evdev.AbsoluteInfo{
        .value = evdev.MT_TOOL_FINGER,
        .minimum = evdev.MT_TOOL_FINGER,
        .maximum = evdev.MT_TOOL_PALM,
        .fuzz = 0,
        .flat = 0,
        .resolution = 0,
    };

    try set_axis(fd, evdev.ABS_MT_TOOL_TYPE, tool);
}

fn set_axis(fd: posix.fd_t, code: u16, info: evdev.AbsoluteInfo) Error!void {
    assert(fd >= 0);
    assert(code <= evdev.ABS_MAX);
    if (info.minimum > info.maximum) return Error.SetupFailed;

    const axis = AbsoluteSetup{
        .code = code,
        .value = info.value,
        .minimum = info.minimum,
        .maximum = info.maximum,
        .fuzz = info.fuzz,
        .flat = info.flat,
        .resolution = info.resolution,
    };

    try set_bit(fd, UI_SET_ABSBIT, code);

    const status = linux.ioctl(fd, UI_ABS_SETUP, @intFromPtr(&axis));

    if (linux.errno(status) != .SUCCESS) return Error.SetupFailed;
}

fn clone_extras(fd: posix.fd_t, source: posix.fd_t) Error!void {
    assert(fd >= 0);
    assert(source >= 0);

    var properties: [evdev.PROP_BYTES]u8 = @splat(0);
    var miscellaneous: [evdev.MSC_BYTES]u8 = @splat(0);
    var lights: [evdev.LED_BYTES]u8 = @splat(0);

    evdev.prop_bits(source, &properties) catch return Error.SetupFailed;
    evdev.msc_bits(source, &miscellaneous) catch return Error.SetupFailed;
    evdev.led_bits(source, &lights) catch return Error.SetupFailed;

    var code: u16 = 0;

    while (code <= evdev.INPUT_PROP_MAX) : (code += 1) {
        if (evdev.bit_is_set(&properties, code)) try set_bit(fd, UI_SET_PROPBIT, code);
    }

    try set_bits(fd, evdev.EV_MSC, UI_SET_MSCBIT, &miscellaneous, evdev.MSC_MAX);
    try set_bits(fd, evdev.EV_LED, UI_SET_LEDBIT, &lights, evdev.LED_MAX);
}

fn clone_switches(fd: posix.fd_t, source: posix.fd_t) Error!void {
    assert(fd >= 0);
    assert(source >= 0);

    var switches: [evdev.SW_BYTES]u8 = @splat(0);

    evdev.switch_bits(source, &switches) catch return Error.SetupFailed;

    try set_bits(fd, evdev.EV_SW, UI_SET_SWBIT, &switches, evdev.SW_MAX);
}

fn set_bits(fd: posix.fd_t, kind: u16, request: u32, bits: []const u8, code_max: u16) Error!void {
    assert(fd >= 0);
    assert(kind > evdev.EV_SYN);
    assert(request > UI_SET_EVBIT);
    assert(request <= UI_SET_PROPBIT);
    assert(bits.len * 8 > code_max);

    if (std.mem.allEqual(u8, bits, 0)) return;

    try set_bit(fd, UI_SET_EVBIT, kind);

    var code: u16 = 0;

    while (code <= code_max) : (code += 1) {
        if (evdev.bit_is_set(bits, code)) try set_bit(fd, request, code);
    }

    assert(code == code_max + 1);
}

fn enable(fd: posix.fd_t, kind: Kind) Error!void {
    assert(fd >= 0);

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_KEY);
    try set_bit(fd, UI_SET_EVBIT, evdev.EV_SYN);

    switch (kind) {
        .keyboard => try enable_keys(fd),
        .mouse => try enable_pointer(fd),
        .tablet => try enable_tablet(fd),
        .touchpad, .touchscreen, .pen => unreachable,
    }
}

fn enable_keys(fd: posix.fd_t) Error!void {
    assert(fd >= 0);

    for (std.enums.values(Keycode)) |code| {
        if (mapping.to_native(code)) |native| {
            try set_bit(fd, UI_SET_KEYBIT, native);
        }
    }

    try set_bit(fd, UI_SET_KEYBIT, evdev.KEY_UNKNOWN);
    try set_bit(fd, UI_SET_EVBIT, evdev.EV_MSC);
    try set_bit(fd, UI_SET_MSCBIT, evdev.MSC_SCAN);
}

fn enable_pointer(fd: posix.fd_t) Error!void {
    assert(fd >= 0);

    const buttons = [_]u16{
        evdev.BTN_LEFT,
        evdev.BTN_RIGHT,
        evdev.BTN_MIDDLE,
        evdev.BTN_SIDE,
        evdev.BTN_EXTRA,
    };

    for (buttons) |code| {
        try set_bit(fd, UI_SET_KEYBIT, code);
    }

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_REL);
    try set_bit(fd, UI_SET_RELBIT, evdev.REL_X);
    try set_bit(fd, UI_SET_RELBIT, evdev.REL_Y);
    try set_bit(fd, UI_SET_RELBIT, evdev.REL_WHEEL);
    try set_bit(fd, UI_SET_RELBIT, evdev.REL_HWHEEL);
}

fn enable_tablet(fd: posix.fd_t) Error!void {
    assert(fd >= 0);

    const buttons = [_]u16{
        evdev.BTN_LEFT,
        evdev.BTN_RIGHT,
        evdev.BTN_MIDDLE,
    };

    for (buttons) |code| {
        try set_bit(fd, UI_SET_KEYBIT, code);
    }

    try set_bit(fd, UI_SET_EVBIT, evdev.EV_ABS);

    for ([_]u16{ evdev.ABS_X, evdev.ABS_Y }) |code| {
        try set_bit(fd, UI_SET_ABSBIT, code);

        const axis = AbsoluteSetup{
            .code = code,
            .value = 0,
            .minimum = 0,
            .maximum = tablet_axis_max,
            .fuzz = 0,
            .flat = 0,
            .resolution = 0,
        };

        const status = linux.ioctl(fd, UI_ABS_SETUP, @intFromPtr(&axis));

        if (linux.errno(status) != .SUCCESS) return Error.SetupFailed;
    }
}

fn set_bit(fd: posix.fd_t, request: u32, value: u16) Error!void {
    assert(fd >= 0);
    assert(request >= UI_SET_EVBIT);
    assert(request <= UI_SET_PROPBIT);
    assert(value <= evdev.KEY_MAX);

    const status = linux.ioctl(fd, request, value);

    if (linux.errno(status) != .SUCCESS) {
        return Error.SetupFailed;
    }
}

fn setup(fd: posix.fd_t, identity: InputId, kind: Kind, role: Role, stamp_ms: i64) Error!void {
    assert(fd >= 0);
    assert(stamp_ms >= 0);

    var info = SetupInfo{ .id = identity, .name = @splat(0), .ff_effects_max = 0 };

    const written = std.mem.print(&info.name, "{s} {d} {d} {s}", .{
        kind.label(),
        pid_self(),
        stamp_ms,
        role.word(),
    }) catch return Error.SetupFailed;

    assert(written.len < name_bytes_max);

    const parsed = parse_label(written) orelse return Error.SetupFailed;

    assert(parsed.pid == pid_self());
    assert(parsed.stamp_ms == stamp_ms);
    assert(parsed.relay == (role == .relay));

    const status = linux.ioctl(fd, UI_DEV_SETUP, @intFromPtr(&info));

    if (linux.errno(status) != .SUCCESS) {
        return Error.SetupFailed;
    }
}

const testing = std.testing;

test "uinput ioctl request numbers match the kernel encoding" {
    try testing.expectEqual(@as(u32, 0x40045564), UI_SET_EVBIT);
    try testing.expectEqual(@as(u32, 0x40045565), UI_SET_KEYBIT);
    try testing.expectEqual(@as(u32, 0x40045566), UI_SET_RELBIT);
    try testing.expectEqual(@as(u32, 0x5501), UI_DEV_CREATE);
    try testing.expectEqual(@as(u32, 0x5502), UI_DEV_DESTROY);
}

test "the absolute axis setup matches the kernel layout" {
    try testing.expectEqual(@as(usize, 28), @sizeOf(AbsoluteSetup));
    try testing.expectEqual(@as(usize, 4), @offsetOf(AbsoluteSetup, "value"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(AbsoluteSetup, "resolution"));
    try testing.expectEqual(@as(u32, 0x401c5504), UI_ABS_SETUP);
    try testing.expectEqual(@as(u32, 0x40045567), UI_SET_ABSBIT);
    try testing.expectEqual(@as(u32, 0x4004556E), UI_SET_PROPBIT);
    try testing.expectEqual(@as(u32, 0x40045569), UI_SET_LEDBIT);
    try testing.expectEqual(@as(u32, 0x4004556D), UI_SET_SWBIT);
}

test "every virtual device kind belongs to the family" {
    for (std.enums.values(Kind)) |kind| {
        const id = identity_of(kind);

        try testing.expect(is_family(&id));
    }

    const foreign = InputId{
        .bustype = evdev.BUS_VIRTUAL,
        .vendor = vendor,
        .product = product_pen + 1,
        .version = version,
    };

    try testing.expect(!is_family(&foreign));
}

test "the setup info matches the kernel layout" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(InputId));
    try testing.expectEqual(@as(usize, 0), @offsetOf(SetupInfo, "id"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(SetupInfo, "name"));
    try testing.expectEqual(@as(usize, 88), @offsetOf(SetupInfo, "ff_effects_max"));
}

test "a closed virtual device reports itself closed" {
    const device = Device{};

    try testing.expect(!device.is_open());
    try testing.expect(!device.is_down(30));
}

test "nimble recognises the identity it stamps on its own devices" {
    const keyboard = identity_of(.keyboard);
    const mouse = identity_of(.mouse);

    try testing.expect(is_family(&keyboard));
    try testing.expect(is_family(&mouse));
    try testing.expectEqual(evdev.BUS_VIRTUAL, keyboard.bustype);
    try testing.expect(keyboard.product != mouse.product);
}

test "a foreign virtual device is not mistaken for nimble" {
    const foreign = evdev.InputId{
        .bustype = evdev.BUS_VIRTUAL,
        .vendor = vendor +% 1,
        .product = product_keyboard,
        .version = version,
    };

    try testing.expect(!is_family(&foreign));
}

test "parse_label reads pid, stamp, and role back out of a device label" {
    const keyboard = parse_label("nimble virtual keyboard 1234 567890 relay") orelse
        return error.MissingLabel;

    try testing.expectEqual(@as(u32, 1234), keyboard.pid);
    try testing.expectEqual(@as(i64, 567890), keyboard.stamp_ms);
    try testing.expect(keyboard.relay);

    const mouse = parse_label("nimble virtual mouse 1 0 inject") orelse
        return error.MissingLabel;

    try testing.expectEqual(@as(u32, 1), mouse.pid);
    try testing.expectEqual(@as(i64, 0), mouse.stamp_ms);
    try testing.expect(!mouse.relay);
}

test "parse_label rejects labels without the stamped structure" {
    try testing.expect(parse_label("nimble virtual keyboard") == null);
    try testing.expect(parse_label("nimble virtual keyboard 1234") == null);
    try testing.expect(parse_label("nimble virtual keyboard 1234 5678") == null);
    try testing.expect(parse_label("nimble virtual keyboard 1234 5678 pilot") == null);
    try testing.expect(parse_label("nimble virtual keyboard 12x4 5678 relay") == null);
    try testing.expect(parse_label("nimble virtual keyboard 1234 56x8 relay") == null);
    try testing.expect(parse_label("nimble") == null);
    try testing.expect(parse_label("") == null);
    try testing.expect(parse_label("relay") == null);
}

test "the process pid is stable and embeddable" {
    const first = pid_self();
    const again = pid_self();

    try testing.expectEqual(first, again);
    try testing.expect(first > 0);
}

test "device labels carry the nimble prefix and fit the setup buffer" {
    try testing.expect(std.mem.startsWith(u8, Kind.keyboard.label(), name_prefix));
    try testing.expect(std.mem.startsWith(u8, Kind.mouse.label(), name_prefix));
    try testing.expect(Kind.keyboard.label().len < name_bytes_max);
    try testing.expect(Kind.mouse.label().len < name_bytes_max);
}

test "a device tracks which keys it holds down" {
    var device = Device{};

    device.track(30, evdev.value_down);

    try testing.expect(device.is_down(30));
    try testing.expect(!device.is_down(31));

    device.track(30, evdev.value_repeat);

    try testing.expect(device.is_down(30));

    device.track(30, evdev.value_up);

    try testing.expect(!device.is_down(30));
    try testing.expect(!device.is_down(evdev.KEY_MAX + 1));
}
