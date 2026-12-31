const std = @import("std");

const assert = std.debug.assert;

const linux = std.os.linux;
const posix = std.posix;

pub const EV_SYN: u16 = 0x00;
pub const EV_KEY: u16 = 0x01;
pub const EV_REL: u16 = 0x02;
pub const EV_ABS: u16 = 0x03;
pub const EV_MSC: u16 = 0x04;
pub const EV_SW: u16 = 0x05;
pub const EV_LED: u16 = 0x11;
pub const SYN_REPORT: u16 = 0;
pub const SYN_DROPPED: u16 = 3;
pub const MSC_SCAN: u16 = 0x04;
pub const MSC_TIMESTAMP: u16 = 0x05;
pub const MSC_MAX: u16 = 0x07;
pub const MSC_BYTES: u16 = (MSC_MAX / 8) + 1;
pub const REL_X: u16 = 0x00;
pub const REL_Y: u16 = 0x01;
pub const REL_HWHEEL: u16 = 0x06;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_MISC: u16 = 0x09;
pub const REL_WHEEL_HI_RES: u16 = 0x0B;
pub const REL_HWHEEL_HI_RES: u16 = 0x0C;
pub const LED_MAX: u16 = 0x0F;
pub const LED_BYTES: u16 = (LED_MAX / 8) + 1;
pub const SW_MAX: u16 = 0x11;
pub const SW_BYTES: u16 = (SW_MAX / 8) + 1;
pub const ABS_X: u16 = 0x00;
pub const ABS_Y: u16 = 0x01;
pub const ABS_RANGE_MAX: i32 = 65535;
pub const ABS_MT_SLOT: u16 = 0x2F;
pub const ABS_MT_FIRST: u16 = 0x30;
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_POSITION_Y: u16 = 0x36;
pub const ABS_MT_TOOL_TYPE: u16 = 0x37;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_LAST: u16 = 0x3D;
pub const ABS_MAX: u16 = 0x3F;
pub const ABS_BYTES: u16 = (ABS_MAX / 8) + 1;
pub const MT_SLOT_COUNT_MAX: u8 = 16;
pub const MT_TOOL_FINGER: i32 = 0x00;
pub const MT_TOOL_PALM: i32 = 0x02;
pub const BTN_MISC: u16 = 0x100;
pub const BTN_0: u16 = 0x100;
pub const BTN_MOUSE: u16 = 0x110;
pub const BTN_LEFT: u16 = 0x110;
pub const BTN_RIGHT: u16 = 0x111;
pub const BTN_MIDDLE: u16 = 0x112;
pub const BTN_SIDE: u16 = 0x113;
pub const BTN_EXTRA: u16 = 0x114;
pub const BTN_FORWARD: u16 = 0x115;
pub const BTN_BACK: u16 = 0x116;
pub const BTN_JOYSTICK: u16 = 0x120;
pub const BTN_DIGI: u16 = 0x140;
pub const BTN_TOOL_PEN: u16 = 0x140;
pub const BTN_TOOL_FINGER: u16 = 0x145;
pub const BTN_TOOL_QUINTTAP: u16 = 0x148;
pub const BTN_TOUCH: u16 = 0x14A;
pub const BTN_STYLUS: u16 = 0x14B;
pub const BTN_STYLUS2: u16 = 0x14C;
pub const BTN_TOOL_DOUBLETAP: u16 = 0x14D;
pub const BTN_TOOL_TRIPLETAP: u16 = 0x14E;
pub const BTN_TOOL_QUADTAP: u16 = 0x14F;
pub const BTN_WHEEL: u16 = 0x150;
pub const KEY_OK: u16 = 0x160;
pub const BTN_TRIGGER_HAPPY: u16 = 0x2C0;
pub const BTN_TRIGGER_HAPPY_LAST: u16 = 0x2E7;
pub const INPUT_PROP_POINTER: u16 = 0x00;
pub const INPUT_PROP_DIRECT: u16 = 0x01;
pub const INPUT_PROP_MAX: u16 = 0x1F;
pub const PROP_BYTES: u16 = (INPUT_PROP_MAX / 8) + 1;
pub const KEY_MAX: u16 = 0x2FF;
pub const KEY_BYTES: u16 = (KEY_MAX / 8) + 1;
pub const KEY_UNKNOWN: u16 = 240;
pub const REL_MAX: u16 = 0x0F;
pub const REL_BYTES: u16 = (REL_MAX / 8) + 1;
pub const NAME_BYTES: u16 = 256;
pub const value_up: i32 = 0;
pub const value_down: i32 = 1;
pub const value_repeat: i32 = 2;
pub const GrabError = error{GrabFailed};
pub const OpenError = error{DeviceUnreadable};
pub const QueryError = error{QueryFailed};
pub const ReadError = error{ReadFailed};
pub const WriteError = error{WriteFailed};
pub const BUS_HOST: u16 = 0x19;
pub const BUS_VIRTUAL: u16 = 0x06;

pub const InputId = extern struct {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,

    pub fn eql(id: *const InputId, other: *const InputId) bool {
        const bus = id.bustype == other.bustype;
        const vendor = id.vendor == other.vendor;
        const product = id.product == other.product;
        const version = id.version == other.version;

        return bus and vendor and product and version;
    }
};

pub const AbsoluteInfo = extern struct {
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
};

pub const Event = extern struct {
    time: linux.timeval,
    type: u16,
    code: u16,
    value: i32,

    pub fn is_key(event: *const Event) bool {
        return event.type == EV_KEY;
    }

    pub fn is_press(event: *const Event) bool {
        assert(event.type == EV_KEY);

        return event.value == value_down or event.value == value_repeat;
    }
};

comptime {
    assert(@sizeOf(Event) == 24);
    assert(KEY_BYTES == 96);
    assert(EV_KEY == 1);
    assert(KEY_UNKNOWN < BTN_LEFT);
    assert(ABS_MT_SLOT + 1 == ABS_MT_FIRST);
    assert(ABS_MT_TRACKING_ID > ABS_MT_FIRST);
    assert(ABS_MT_TRACKING_ID < ABS_MT_LAST);
    assert(ABS_MT_LAST < ABS_MAX);
    assert(BTN_TOOL_FINGER < BTN_TOUCH);
    assert(BTN_MOUSE + 0x10 == BTN_JOYSTICK);
    assert(BTN_DIGI + 0x10 == BTN_WHEEL);
    assert(BTN_TRIGGER_HAPPY_LAST < KEY_MAX);
    assert(LED_BYTES == 2);
    assert(SW_BYTES == 3);
    assert(@sizeOf(MultitouchSlots) == 4 + 4 * @as(usize, MT_SLOT_COUNT_MAX));
}

const EVIOCGID = linux.IOCTL.IOR('E', 0x02, InputId);
const EVIOCGRAB = linux.IOCTL.IOW('E', 0x90, i32);
const EVIOCGNAME = linux.IOCTL.IOR('E', 0x06, [NAME_BYTES]u8);
const EVIOCGKEY = linux.IOCTL.IOR('E', 0x18, [KEY_BYTES]u8);
const EVIOCGBIT_KEY = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_KEY)), [KEY_BYTES]u8);
const EVIOCGBIT_REL = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_REL)), [REL_BYTES]u8);
const EVIOCGBIT_ABS = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_ABS)), [ABS_BYTES]u8);
const EVIOCGBIT_MSC = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_MSC)), [MSC_BYTES]u8);
const EVIOCGBIT_SW = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_SW)), [SW_BYTES]u8);
const EVIOCGBIT_LED = linux.IOCTL.IOR('E', 0x20 + @as(u8, @intCast(EV_LED)), [LED_BYTES]u8);
const EVIOCGLED = linux.IOCTL.IOR('E', 0x19, [LED_BYTES]u8);
const EVIOCGSW = linux.IOCTL.IOR('E', 0x1B, [SW_BYTES]u8);
const EVIOCGPROP = linux.IOCTL.IOR('E', 0x09, [PROP_BYTES]u8);
const EVIOCGMTSLOTS = linux.IOCTL.IOR('E', 0x0A, MultitouchSlots);

const MultitouchSlots = extern struct {
    code: u32,
    values: [MT_SLOT_COUNT_MAX]i32,
};

pub fn open_read(path: [*:0]const u8) OpenError!posix.fd_t {
    assert(path[0] != 0);

    const flags = posix.O{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    return posix.openatZ(posix.AT.FDCWD, path, flags, 0) catch error.DeviceUnreadable;
}

pub fn open_read_write(path: [*:0]const u8) OpenError!posix.fd_t {
    assert(path[0] != 0);

    const flags = posix.O{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true };
    return posix.openatZ(posix.AT.FDCWD, path, flags, 0) catch error.DeviceUnreadable;
}

pub fn close(fd: posix.fd_t) void {
    assert(fd >= 0);

    _ = linux.close(fd);
}

pub fn grab(fd: posix.fd_t) GrabError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGRAB, 1);

    if (linux.errno(status) != .SUCCESS) {
        return error.GrabFailed;
    }
}

pub fn ungrab(fd: posix.fd_t) void {
    assert(fd >= 0);

    _ = linux.ioctl(fd, EVIOCGRAB, 0);
}

pub fn read_events(fd: posix.fd_t, buffer: []Event) ReadError!usize {
    assert(fd >= 0);
    assert(buffer.len > 0);

    const bytes = std.mem.sliceAsBytes(buffer);
    const size = linux.read(fd, bytes.ptr, bytes.len);

    switch (linux.errno(size)) {
        .SUCCESS => {},
        .AGAIN => return 0,
        .INTR => return 0,

        else => return error.ReadFailed,
    }

    assert(size % @sizeOf(Event) == 0);

    return size / @sizeOf(Event);
}

pub fn key_bits(fd: posix.fd_t, bits: *[KEY_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_KEY, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn rel_bits(fd: posix.fd_t, bits: *[REL_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_REL, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn abs_bits(fd: posix.fd_t, bits: *[ABS_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_ABS, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn abs_info(fd: posix.fd_t, axis: u16) QueryError!AbsoluteInfo {
    assert(fd >= 0);
    assert(axis <= ABS_MAX);

    var info: AbsoluteInfo = undefined;

    const status = linux.ioctl(fd, abs_request(axis), @intFromPtr(&info));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }

    return info;
}

fn abs_request(axis: u16) u32 {
    assert(axis <= ABS_MAX);

    const number: u8 = @intCast(0x40 + axis);

    return linux.IOCTL.IOR('E', number, AbsoluteInfo);
}

pub fn msc_bits(fd: posix.fd_t, bits: *[MSC_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_MSC, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn led_bits(fd: posix.fd_t, bits: *[LED_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_LED, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn switch_bits(fd: posix.fd_t, bits: *[SW_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGBIT_SW, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn led_state(fd: posix.fd_t, bits: *[LED_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGLED, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn switch_state(fd: posix.fd_t, bits: *[SW_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGSW, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn write_event(fd: posix.fd_t, kind: u16, code: u16, value: i32) WriteError!void {
    assert(fd >= 0);
    assert(kind != EV_SYN or code == SYN_REPORT);

    const event = Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = kind,
        .code = code,
        .value = value,
    };

    const bytes = std.mem.asBytes(&event);
    const written = linux.write(fd, bytes.ptr, bytes.len);

    if (linux.errno(written) != .SUCCESS) return error.WriteFailed;
    if (written != bytes.len) return error.WriteFailed;
}

pub fn prop_bits(fd: posix.fd_t, bits: *[PROP_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGPROP, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn mt_slots(fd: posix.fd_t, axis: u16, values: *[MT_SLOT_COUNT_MAX]i32) QueryError!void {
    assert(fd >= 0);
    assert(axis >= ABS_MT_FIRST);
    assert(axis <= ABS_MT_LAST);

    var request = MultitouchSlots{ .code = axis, .values = @splat(0) };

    const status = linux.ioctl(fd, EVIOCGMTSLOTS, @intFromPtr(&request));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }

    values.* = request.values;
}

pub fn key_state(fd: posix.fd_t, bits: *[KEY_BYTES]u8) QueryError!void {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGKEY, @intFromPtr(bits));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }
}

pub fn identity(fd: posix.fd_t) QueryError!InputId {
    assert(fd >= 0);

    var result: InputId = .{ .bustype = 0, .vendor = 0, .product = 0, .version = 0 };
    const status = linux.ioctl(fd, EVIOCGID, @intFromPtr(&result));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }

    return result;
}

pub fn name(fd: posix.fd_t, buffer: *[NAME_BYTES]u8) QueryError![]const u8 {
    assert(fd >= 0);

    const status = linux.ioctl(fd, EVIOCGNAME, @intFromPtr(buffer));

    if (linux.errno(status) != .SUCCESS) {
        return error.QueryFailed;
    }

    const end = std.mem.findScalar(u8, buffer, 0) orelse NAME_BYTES;

    assert(end <= NAME_BYTES);

    return buffer[0..end];
}

pub fn bit_is_set(bits: []const u8, index: u16) bool {
    const byte = index / 8;
    const offset: u3 = @truncate(index % 8);

    if (byte >= bits.len) {
        return false;
    }

    assert(byte < bits.len);

    return (bits[byte] & (@as(u8, 1) << offset)) != 0;
}

const testing = std.testing;

test "the event layout matches the kernel ABI" {
    try testing.expectEqual(@as(usize, 24), @sizeOf(Event));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Event, "type"));
    try testing.expectEqual(@as(usize, 18), @offsetOf(Event, "code"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(Event, "value"));
}

test "bit_is_set reads a capability bitmap" {
    var bits: [8]u8 = @splat(0);

    bits[0] = 0b0000_0101;
    bits[3] = 0b1000_0000;

    try testing.expect(bit_is_set(&bits, 0));
    try testing.expect(!bit_is_set(&bits, 1));
    try testing.expect(bit_is_set(&bits, 2));
    try testing.expect(bit_is_set(&bits, 31));
    try testing.expect(!bit_is_set(&bits, 30));
    try testing.expect(!bit_is_set(&bits, 999));
}

test "ioctl request numbers match the kernel encoding" {
    try testing.expectEqual(@as(u32, 0x40044590), EVIOCGRAB);
    try testing.expectEqual(@as(u32, 0x81004506), EVIOCGNAME);
    try testing.expectEqual(@as(u32, 0x80604518), EVIOCGKEY);
    try testing.expectEqual(@as(u32, 0x80084502), EVIOCGID);
    try testing.expectEqual(@as(u32, 0x80024531), EVIOCGBIT_LED);
    try testing.expectEqual(@as(u32, 0x80034525), EVIOCGBIT_SW);
    try testing.expectEqual(@as(u32, 0x8003451B), EVIOCGSW);
    try testing.expectEqual(@as(u32, 0x80024519), EVIOCGLED);
}

test "absolute axis ioctl request numbers match the kernel encoding" {
    try testing.expectEqual(@as(u32, 0x80084523), EVIOCGBIT_ABS);
    try testing.expectEqual(@as(u32, 0x80184540), abs_request(ABS_X));
    try testing.expectEqual(@as(u32, 0x80184541), abs_request(ABS_Y));
    try testing.expectEqual(@as(u32, 0x8018456F), abs_request(ABS_MT_SLOT));
    try testing.expectEqual(@as(u32, 0x80044509), EVIOCGPROP);
    try testing.expectEqual(@as(u32, 0x80014524), EVIOCGBIT_MSC);
    try testing.expectEqual(@as(u32, 0x8044450A), EVIOCGMTSLOTS);
    try testing.expectEqual(@as(usize, 24), @sizeOf(AbsoluteInfo));
}

test "an input id compares every field" {
    const base = InputId{ .bustype = 6, .vendor = 1, .product = 2, .version = 3 };
    const same = InputId{ .bustype = 6, .vendor = 1, .product = 2, .version = 3 };
    const other = InputId{ .bustype = 6, .vendor = 1, .product = 9, .version = 3 };

    try testing.expectEqual(@as(usize, 8), @sizeOf(InputId));
    try testing.expect(base.eql(&same));
    try testing.expect(!base.eql(&other));
}
