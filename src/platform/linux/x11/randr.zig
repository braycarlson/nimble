const std = @import("std");

const Connection = @import("connection.zig");
const wire = @import("wire.zig");

const assert = std.debug.assert;

pub const Monitor = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    primary: bool = false,
};

pub const List = struct {
    monitors: [count_max]Monitor = @splat(.{}),
    count: u8 = 0,

    pub fn slice(list: *const List) []const Monitor {
        assert(list.count <= count_max);

        return list.monitors[0..list.count];
    }
};

pub const Error = Connection.Error || error{
    ExtensionMissing,
    VersionUnsupported,
};

pub const count_max: u8 = 16;

const extension_name = "RANDR";
const get_monitors_bytes: u8 = 12;
const minor_get_monitors: u8 = 42;
const minor_query_version: u8 = 0;
const monitor_info_bytes: u32 = 24;
const opcode_query_extension: u8 = 98;
const query_extension_bytes: u8 = 8;
const query_version_bytes: u8 = 12;
const reply_monitors_offset: u32 = 32;
const version_major: u32 = 1;
const version_minor: u32 = 5;

comptime {
    assert(get_monitors_bytes % 4 == 0);
    assert(query_extension_bytes % 4 == 0);
    assert(query_version_bytes % 4 == 0);
    assert(reply_monitors_offset == wire.message_bytes);
}

pub fn enumerate(connection: *Connection, list: *List) Error!void {
    assert(connection.is_open());
    assert(list.count == 0);

    const major = try query_extension(connection);

    try query_version(connection, major);

    var request: [get_monitors_bytes]u8 = @splat(0);

    request[0] = major;
    request[1] = minor_get_monitors;

    wire.put_u16(&request, 2, get_monitors_bytes / 4);
    wire.put_u32(&request, 4, connection.setup.root);

    request[8] = 1;

    const sequence = try connection.send(&request, "");
    const reply = try connection.await_reply(sequence);

    absorb(list, reply);

    assert(list.count <= count_max);
}

fn query_extension(connection: *Connection) Error!u8 {
    var request: [query_extension_bytes]u8 = @splat(0);

    const units = (query_extension_bytes + extension_name.len + wire.pad(extension_name.len)) / 4;

    request[0] = opcode_query_extension;

    wire.put_u16(&request, 2, @intCast(units));
    wire.put_u16(&request, 4, extension_name.len);

    const sequence = try connection.send(&request, extension_name);
    const reply = try connection.await_reply(sequence);

    if (reply[8] == 0) return error.ExtensionMissing;
    if (reply[9] < 128) return error.ProtocolError;

    return reply[9];
}

fn query_version(connection: *Connection, major: u8) Error!void {
    assert(major >= 128);

    var request: [query_version_bytes]u8 = @splat(0);

    request[0] = major;
    request[1] = minor_query_version;

    wire.put_u16(&request, 2, query_version_bytes / 4);
    wire.put_u32(&request, 4, version_major);
    wire.put_u32(&request, 8, version_minor);

    const sequence = try connection.send(&request, "");
    const reply = try connection.await_reply(sequence);

    if (reply.len < 16) return error.ProtocolError;

    const server_major = wire.get_u32(reply, 8);
    const server_minor = wire.get_u32(reply, 12);

    if (server_major != version_major) return error.VersionUnsupported;
    if (server_minor < version_minor) return error.VersionUnsupported;
}

pub fn absorb(list: *List, reply: []const u8) void {
    assert(reply.len >= wire.message_bytes);
    assert(list.count == 0);

    const announced = wire.get_u32(reply, 12);
    const count = @min(announced, count_max);

    var offset: usize = reply_monitors_offset;

    for (0..count) |_| {
        if (offset + monitor_info_bytes > reply.len) break;

        const outputs: usize = wire.get_u16(reply, offset + 6);
        const size = monitor_info_bytes + outputs * 4;
        if (offset + size > reply.len) break;

        list.monitors[list.count] = .{
            .x = std.mem.readInt(i16, reply[offset + 8 ..][0..2], .little),
            .y = std.mem.readInt(i16, reply[offset + 10 ..][0..2], .little),
            .width = wire.get_u16(reply, offset + 12),
            .height = wire.get_u16(reply, offset + 14),
            .primary = reply[offset + 4] != 0,
        };

        list.count += 1;
        offset += size;
    }

    assert(list.count <= count);
}

const testing = std.testing;

fn reply_of(comptime monitors: []const Monitor, comptime outputs: u16) []const u8 {
    comptime assert(monitors.len > 0);
    comptime assert(outputs <= std.math.maxInt(u16) / 4);

    const size = reply_monitors_offset + monitors.len * (monitor_info_bytes + outputs * 4);

    const bytes = comptime bytes: {
        var result: [size]u8 = @splat(0);

        result[0] = 1;

        wire.put_u32(&result, 4, (size - wire.message_bytes) / 4);
        wire.put_u32(&result, 12, monitors.len);

        var offset: usize = reply_monitors_offset;

        for (monitors) |monitor| {
            result[offset + 4] = @intFromBool(monitor.primary);

            wire.put_u16(&result, offset + 6, outputs);
            std.mem.writeInt(i16, result[offset + 8 ..][0..2], monitor.x, .little);
            std.mem.writeInt(i16, result[offset + 10 ..][0..2], monitor.y, .little);
            wire.put_u16(&result, offset + 12, @intCast(monitor.width));
            wire.put_u16(&result, offset + 14, @intCast(monitor.height));

            offset += monitor_info_bytes + outputs * 4;
        }

        const final = result;

        break :bytes &final;
    };

    return bytes;
}

test absorb {
    const expected = [_]Monitor{
        .{ .x = 0, .y = 0, .width = 1920, .height = 1080, .primary = true },
        .{ .x = -1280, .y = 200, .width = 1280, .height = 1024, .primary = false },
    };

    var list = List{};

    absorb(&list, reply_of(&expected, 2));

    try testing.expectEqual(@as(u8, 2), list.count);
    try testing.expectEqualSlices(Monitor, &expected, list.slice());
}

test "a reply shorter than its announced monitors stops at the last whole monitor" {
    const expected = [_]Monitor{
        .{ .x = 0, .y = 0, .width = 800, .height = 600, .primary = true },
        .{ .x = 800, .y = 0, .width = 800, .height = 600, .primary = false },
    };

    const reply = reply_of(&expected, 1);

    var list = List{};

    absorb(&list, reply[0 .. reply.len - 4]);

    try testing.expectEqual(@as(u8, 1), list.count);
    try testing.expectEqual(expected[0], list.slice()[0]);
}

test "a reply announcing more monitors than the list holds keeps the first ones" {
    const one = Monitor{ .x = 0, .y = 0, .width = 640, .height = 480, .primary = false };
    const many: [count_max + 2]Monitor = @splat(one);

    var list = List{};

    absorb(&list, reply_of(&many, 0));

    try testing.expectEqual(count_max, list.count);
}
