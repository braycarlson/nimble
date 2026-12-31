const std = @import("std");

const assert = std.debug.assert;

pub const Code = enum(u8) {
    failure = 0,
    reply = 1,
    property_notify = 28,
    selection_clear = 29,
    selection_request = 30,
    selection_notify = 31,
    generic = 35,
    _,
};

pub const Opcode = enum(u8) {
    create_window = 1,
    intern_atom = 16,
    change_property = 18,
    set_selection_owner = 22,
    get_selection_owner = 23,
    send_event = 25,
};

pub const PropertyMode = enum(u8) {
    replace = 0,
    append = 2,
};

pub const PropertyNotify = struct {
    window: u32,
    atom: u32,
    time: u32,
};

pub const SelectionClear = struct {
    time: u32,
    owner: u32,
    selection: u32,
};

pub const SelectionRequest = struct {
    time: u32,
    owner: u32,
    requestor: u32,
    selection: u32,
    target: u32,
    property: u32,
};

pub const Setup = struct {
    id_base: u32 = 0,
    id_mask: u32 = 0,
    root: u32 = 0,
    request_units_max: u16 = 0,
};

pub const Status = enum(u8) {
    failed = 0,
    success = 1,
    authenticate = 2,
    _,
};

pub const atom_atom: u32 = 4;
pub const atom_integer: u32 = 19;
pub const atom_none: u32 = 0;
pub const atom_string: u32 = 31;
pub const change_property_header_bytes: u8 = 24;
pub const create_window_bytes: u8 = 36;
pub const event_mask_property_change: u32 = 0x0040_0000;
pub const get_selection_owner_bytes: u8 = 8;
pub const intern_atom_header_bytes: u8 = 8;
pub const message_bytes: u8 = 32;
pub const send_event_bytes: u8 = 44;
pub const set_selection_owner_bytes: u8 = 16;
pub const setup_header_bytes: u8 = 8;
pub const setup_request_header_bytes: u8 = 12;
pub const time_current: u32 = 0;
pub const window_class_input_only: u16 = 2;
pub const window_value_event_mask: u32 = 0x0000_0800;

const flag_sent_event: u8 = 0x80;
const screen_root_offset: usize = 0;
const setup_fixed_bytes: usize = 40;
const setup_format_bytes: usize = 8;

comptime {
    assert(message_bytes == 32);
    assert(setup_header_bytes == 8);
    assert(change_property_header_bytes % 4 == 0);
    assert(create_window_bytes % 4 == 0);
    assert(send_event_bytes == 12 + message_bytes);
}

pub fn pad(length: usize) usize {
    assert(length <= std.math.maxInt(u32));

    const remainder = length % 4;
    const result = if (remainder == 0) 0 else 4 - remainder;

    assert(result < 4);
    assert((length + result) % 4 == 0);

    return result;
}

pub fn get_u16(bytes: []const u8, offset: usize) u16 {
    assert(offset + 2 <= bytes.len);

    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

pub fn get_u32(bytes: []const u8, offset: usize) u32 {
    assert(offset + 4 <= bytes.len);

    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

pub fn put_u16(bytes: []u8, offset: usize, value: u16) void {
    assert(offset + 2 <= bytes.len);

    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

pub fn put_u32(bytes: []u8, offset: usize, value: u32) void {
    assert(offset + 4 <= bytes.len);

    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

pub fn code_of(message: []const u8) Code {
    assert(message.len >= message_bytes);

    return @fromBackingInt(message[0] & ~flag_sent_event);
}

pub fn sequence_of(message: []const u8) u16 {
    assert(message.len >= message_bytes);

    return get_u16(message, 2);
}

pub fn message_length(header: []const u8) usize {
    assert(header.len >= message_bytes);

    const extra: usize = switch (code_of(header)) {
        .reply, .generic => get_u32(header, 4),
        else => 0,
    };

    const length = message_bytes + extra * 4;

    assert(length >= message_bytes);
    assert(length % 4 == 0);

    return length;
}

pub fn property_notify(message: []const u8) PropertyNotify {
    assert(code_of(message) == .property_notify);

    return .{
        .window = get_u32(message, 4),
        .atom = get_u32(message, 8),
        .time = get_u32(message, 12),
    };
}

pub fn selection_clear(message: []const u8) SelectionClear {
    assert(code_of(message) == .selection_clear);

    return .{
        .time = get_u32(message, 4),
        .owner = get_u32(message, 8),
        .selection = get_u32(message, 12),
    };
}

pub fn selection_request(message: []const u8) SelectionRequest {
    assert(code_of(message) == .selection_request);

    return .{
        .time = get_u32(message, 4),
        .owner = get_u32(message, 8),
        .requestor = get_u32(message, 12),
        .selection = get_u32(message, 16),
        .target = get_u32(message, 20),
        .property = get_u32(message, 24),
    };
}

pub fn setup_request(buffer: []u8, name: []const u8, data: []const u8) []const u8 {
    assert(name.len <= std.math.maxInt(u16));
    assert(data.len <= std.math.maxInt(u16));

    const name_end = setup_request_header_bytes + name.len + pad(name.len);
    const total = name_end + data.len + pad(data.len);

    assert(total <= buffer.len);

    @memset(buffer[0..total], 0);

    buffer[0] = 'l';

    put_u16(buffer, 2, 11);
    put_u16(buffer, 4, 0);
    put_u16(buffer, 6, @intCast(name.len));
    put_u16(buffer, 8, @intCast(data.len));

    @memcpy(buffer[setup_request_header_bytes..][0..name.len], name);
    @memcpy(buffer[name_end..][0..data.len], data);

    assert(total % 4 == 0);

    return buffer[0..total];
}

pub fn setup_length(header: []const u8) usize {
    assert(header.len >= setup_header_bytes);

    return setup_header_bytes + @as(usize, get_u16(header, 6)) * 4;
}

pub fn setup_status(header: []const u8) Status {
    assert(header.len >= setup_header_bytes);

    return @fromBackingInt(header[0]);
}

pub fn setup_parse(reply: []const u8) ?Setup {
    if (reply.len < setup_fixed_bytes) return null;
    if (setup_status(reply) != .success) return null;

    const vendor_length: usize = get_u16(reply, 24);
    const format_count: usize = reply[29];
    const screen_count: usize = reply[28];
    const vendor_end = setup_fixed_bytes + vendor_length + pad(vendor_length);
    const screens = vendor_end + format_count * setup_format_bytes;

    if (screen_count == 0) return null;
    if (screens + screen_root_offset + 4 > reply.len) return null;

    const setup = Setup{
        .id_base = get_u32(reply, 12),
        .id_mask = get_u32(reply, 16),
        .root = get_u32(reply, screens + screen_root_offset),
        .request_units_max = get_u16(reply, 26),
    };

    if (setup.id_mask == 0) return null;
    if (setup.request_units_max < 4096) return null;

    return setup;
}

pub fn change_property_header(
    buffer: *[change_property_header_bytes]u8,
    mode: PropertyMode,
    window: u32,
    property: u32,
    kind: u32,
    format: u8,
    data_bytes: usize,
) []const u8 {
    assert(format == 8 or format == 32);
    assert(data_bytes % (format / 8) == 0);

    const units = (change_property_header_bytes + data_bytes + pad(data_bytes)) / 4;

    assert(units <= std.math.maxInt(u16));

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.change_property);
    buffer[1] = @backingInt(mode);

    put_u16(buffer, 2, @intCast(units));
    put_u32(buffer, 4, window);
    put_u32(buffer, 8, property);
    put_u32(buffer, 12, kind);

    buffer[16] = format;

    put_u32(buffer, 20, @intCast(data_bytes / (format / 8)));

    return buffer;
}

pub fn create_window(
    buffer: *[create_window_bytes]u8,
    window: u32,
    parent: u32,
    event_mask: u32,
) []const u8 {
    assert(window != 0);
    assert(parent != 0);

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.create_window);

    put_u16(buffer, 2, create_window_bytes / 4);
    put_u32(buffer, 4, window);
    put_u32(buffer, 8, parent);
    put_u16(buffer, 16, 1);
    put_u16(buffer, 18, 1);
    put_u16(buffer, 22, window_class_input_only);
    put_u32(buffer, 28, window_value_event_mask);
    put_u32(buffer, 32, event_mask);

    return buffer;
}

pub fn get_selection_owner(buffer: *[get_selection_owner_bytes]u8, selection: u32) []const u8 {
    assert(selection != atom_none);

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.get_selection_owner);

    put_u16(buffer, 2, get_selection_owner_bytes / 4);
    put_u32(buffer, 4, selection);

    return buffer;
}

pub fn intern_atom_header(buffer: *[intern_atom_header_bytes]u8, name_bytes: usize) []const u8 {
    assert(name_bytes > 0);
    assert(name_bytes <= std.math.maxInt(u16));

    const units = (intern_atom_header_bytes + name_bytes + pad(name_bytes)) / 4;

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.intern_atom);

    put_u16(buffer, 2, @intCast(units));
    put_u16(buffer, 4, @intCast(name_bytes));

    return buffer;
}

pub fn selection_notify(
    buffer: *[send_event_bytes]u8,
    request: *const SelectionRequest,
    property: u32,
) []const u8 {
    assert(request.requestor != 0);

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.send_event);

    put_u16(buffer, 2, send_event_bytes / 4);
    put_u32(buffer, 4, request.requestor);

    const event = buffer[12..];

    event[0] = @backingInt(Code.selection_notify);

    put_u32(event, 4, request.time);
    put_u32(event, 8, request.requestor);
    put_u32(event, 12, request.selection);
    put_u32(event, 16, request.target);
    put_u32(event, 20, property);

    return buffer;
}

pub fn set_selection_owner(
    buffer: *[set_selection_owner_bytes]u8,
    owner: u32,
    selection: u32,
    time: u32,
) []const u8 {
    assert(selection != atom_none);

    buffer.* = @splat(0);
    buffer[0] = @backingInt(Opcode.set_selection_owner);

    put_u16(buffer, 2, set_selection_owner_bytes / 4);
    put_u32(buffer, 4, owner);
    put_u32(buffer, 8, selection);
    put_u32(buffer, 12, time);

    return buffer;
}

const testing = std.testing;

test "padding rounds a length up to four bytes" {
    try testing.expectEqual(@as(usize, 0), pad(0));
    try testing.expectEqual(@as(usize, 3), pad(1));
    try testing.expectEqual(@as(usize, 0), pad(8));
    try testing.expectEqual(@as(usize, 1), pad(11));
}

test "a reply's length counts the words past its first thirty-two bytes" {
    var message: [message_bytes]u8 = @splat(0);

    message[0] = @backingInt(Code.reply);
    put_u32(&message, 4, 3);

    try testing.expectEqual(@as(usize, 44), message_length(&message));

    message[0] = @backingInt(Code.selection_request) | flag_sent_event;

    try testing.expectEqual(@as(usize, 32), message_length(&message));
    try testing.expectEqual(Code.selection_request, code_of(&message));
}

test "a selection notify echoes the request it answers" {
    var buffer: [send_event_bytes]u8 = undefined;

    const request = SelectionRequest{
        .time = 77,
        .owner = 5,
        .requestor = 9,
        .selection = 300,
        .target = 301,
        .property = 302,
    };

    const bytes = selection_notify(&buffer, &request, 302);
    const event = bytes[12..];

    try testing.expectEqual(@as(u8, 25), bytes[0]);
    try testing.expectEqual(@as(u32, 9), get_u32(bytes, 4));
    try testing.expectEqual(@as(u8, 31), event[0]);
    try testing.expectEqual(@as(u32, 77), get_u32(event, 4));
    try testing.expectEqual(@as(u32, 301), get_u32(event, 16));
    try testing.expectEqual(@as(u32, 302), get_u32(event, 20));
}

test "a change property header counts data in format units" {
    var buffer: [change_property_header_bytes]u8 = undefined;

    const header = change_property_header(&buffer, .append, 7, 8, atom_atom, 32, 12);

    try testing.expectEqual(@as(u16, 9), get_u16(header, 2));
    try testing.expectEqual(@as(u8, 2), header[1]);
    try testing.expectEqual(@as(u32, 3), get_u32(header, 20));

    const text = change_property_header(&buffer, .replace, 7, 8, atom_string, 8, 5);

    try testing.expectEqual(@as(u16, 8), get_u16(text, 2));
    try testing.expectEqual(@as(u32, 5), get_u32(text, 20));
}

test "a setup reply yields the id range, the root, and the request ceiling" {
    var reply: [80]u8 = @splat(0);

    reply[0] = @backingInt(Status.success);

    put_u16(&reply, 6, (80 - 8) / 4);
    put_u32(&reply, 12, 0x0040_0000);
    put_u32(&reply, 16, 0x001F_FFFF);
    put_u16(&reply, 24, 4);
    put_u16(&reply, 26, 65535);

    reply[28] = 1;
    reply[29] = 1;

    put_u32(&reply, setup_fixed_bytes + 4 + setup_format_bytes, 0x0000_0123);

    const setup = setup_parse(&reply) orelse return error.SetupRejected;

    try testing.expectEqual(@as(u32, 0x0040_0000), setup.id_base);
    try testing.expectEqual(@as(u32, 0x0000_0123), setup.root);
    try testing.expectEqual(@as(u16, 65535), setup.request_units_max);
    try testing.expect(setup_parse(reply[0..44]) == null);

    reply[0] = @backingInt(Status.failed);

    try testing.expect(setup_parse(&reply) == null);
}

test "a setup request carries the authority it was given" {
    var buffer: [64]u8 = undefined;

    const data: [4]u8 = @splat(0xAB);
    const bytes = setup_request(&buffer, "MIT-MAGIC-COOKIE-1", &data);

    try testing.expectEqual(@as(u8, 'l'), bytes[0]);
    try testing.expectEqual(@as(u16, 11), get_u16(bytes, 2));
    try testing.expectEqual(@as(u16, 18), get_u16(bytes, 6));
    try testing.expectEqual(@as(u16, 4), get_u16(bytes, 8));
    try testing.expectEqual(@as(usize, 12 + 20 + 4), bytes.len);
    try testing.expectEqual(@as(u8, 0xAB), bytes[32]);
}
