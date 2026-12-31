const std = @import("std");

const authority = @import("authority.zig");
const wire = @import("wire.zig");

const assert = std.debug.assert;
const linux = std.os.linux;
const posix = std.posix;

fd: posix.fd_t = -1,
setup: wire.Setup = .{},
id_count: u32 = 0,
sequence: u16 = 0,
input: [input_bytes_max]u8 = undefined,
input_start: u32 = 0,
input_end: u32 = 0,
queue: [queue_count_max][wire.message_bytes]u8 = undefined,
queue_head: u8 = 0,
queue_count: u8 = 0,

const Connection = @This();

pub const Error = error{
    ConnectFailed,
    DisplayInvalid,
    ProtocolError,
    QueueFull,
    Refused,
    RequestFailed,
    SocketFailed,
    Timeout,
    WriteFailed,
};

pub const wait_ms_default: i32 = 2000;

const authority_bytes_max: usize = 16 * 1024;
const display_digits_max: usize = 5;
const input_bytes_max: u32 = 64 * 1024;
const message_count_max: u32 = 4096;
const path_bytes_max: usize = 4096;
const queue_count_max: u8 = 64;
const send_attempt_max: u32 = 1024;
const setup_request_bytes_max: usize = 64;
const socket_prefix = "/tmp/.X11-unix/X";

comptime {
    assert(input_bytes_max >= 64 * 1024);
    assert(queue_count_max > 0);
    assert(socket_prefix.len + display_digits_max < 108);
    assert(setup_request_bytes_max >= 12 + 20 + authority.cookie_bytes);
}

pub fn is_open(connection: *const Connection) bool {
    return connection.fd >= 0;
}

pub fn connect(
    connection: *Connection,
    display: []const u8,
    authority_path: ?[]const u8,
) Error!void {
    if (display.len == 0) return error.DisplayInvalid;
    if ((authority_path orelse @as([]const u8, "")).len >= path_bytes_max) {
        return error.DisplayInvalid;
    }

    assert(!connection.is_open());

    const number = display_number(display) orelse return error.DisplayInvalid;
    const cookie = if (authority_path) |path| authority_read(path, number) else null;
    const name = if (cookie == null) "" else authority.cookie_name;
    const data: []const u8 = if (cookie) |*found| &found.bytes else "";

    try connection.open_socket(number);
    errdefer connection.close();

    try connection.handshake(name, data);

    assert(connection.is_open());
    assert(connection.setup.id_mask != 0);
}

pub fn close(connection: *Connection) void {
    if (connection.fd >= 0) {
        _ = linux.close(connection.fd);
    }

    connection.fd = -1;
    connection.input_start = 0;
    connection.input_end = 0;
    connection.queue_count = 0;

    assert(!connection.is_open());
}

pub fn allocate_id(connection: *Connection) u32 {
    assert(connection.is_open());

    const mask = connection.setup.id_mask;
    const step = mask & (~mask +% 1);
    const offset = connection.id_count * step;

    assert(step != 0);
    assert(offset <= mask);

    connection.id_count += 1;

    const id = connection.setup.id_base | offset;

    assert(id - connection.setup.id_base <= mask);

    return id;
}

pub fn send(connection: *Connection, header: []const u8, payload: []const u8) Error!u16 {
    assert(connection.is_open());
    assert(header.len % 4 == 0);
    assert(header.len + payload.len <= @as(usize, connection.setup.request_units_max) * 4);

    const padding: [3]u8 = @splat(0);

    try connection.send_all(header);
    try connection.send_all(payload);
    try connection.send_all(padding[0..wire.pad(payload.len)]);

    connection.sequence +%= 1;

    return connection.sequence;
}

pub fn await_reply(connection: *Connection, sequence: u16) Error![]const u8 {
    assert(connection.is_open());

    for (0..message_count_max) |_| {
        const message = try connection.next(wait_ms_default);

        switch (wire.code_of(message)) {
            .reply => {
                if (wire.sequence_of(message) == sequence) return message;
            },
            .failure => {
                if (wire.sequence_of(message) == sequence) return error.RequestFailed;
            },
            .generic => {},
            else => try connection.queue_push(message),
        }
    }

    return error.ProtocolError;
}

pub fn await_event(connection: *Connection, code: wire.Code) Error![]const u8 {
    assert(connection.is_open());
    assert(code != .reply);

    for (0..message_count_max) |_| {
        const message = try connection.next(wait_ms_default);
        const found = wire.code_of(message);

        if (found == code) return message;

        switch (found) {
            .reply, .failure, .generic => {},
            else => try connection.queue_push(message),
        }
    }

    return error.ProtocolError;
}

pub fn queue_pop(connection: *Connection, message: *[wire.message_bytes]u8) bool {
    assert(connection.queue_count <= queue_count_max);

    if (connection.queue_count == 0) {
        return false;
    }

    message.* = connection.queue[connection.queue_head];

    connection.queue_head = (connection.queue_head + 1) % queue_count_max;
    connection.queue_count -= 1;

    return true;
}

pub fn take(connection: *Connection) ?[]const u8 {
    assert(connection.input_start <= connection.input_end);

    const available = connection.input_end - connection.input_start;

    if (available < wire.message_bytes) {
        return null;
    }

    const message = connection.input[connection.input_start..connection.input_end];
    const length = wire.message_length(message);

    if (length > available) {
        return null;
    }

    connection.input_start += @intCast(length);

    return message[0..length];
}

pub fn fill(connection: *Connection, timeout_ms: i32) Error!bool {
    assert(connection.is_open());
    assert(timeout_ms >= 0);
    assert(connection.input_start <= connection.input_end);

    connection.compact();

    if (connection.input_end == input_bytes_max) {
        return error.ProtocolError;
    }

    if (!try connection.readable(timeout_ms)) {
        return false;
    }

    const free = connection.input[connection.input_end..];
    const received = linux.read(connection.fd, free.ptr, free.len);

    switch (linux.errno(received)) {
        .SUCCESS => {},
        .INTR, .AGAIN => return false,
        else => return error.ProtocolError,
    }

    if (received == 0) {
        return error.ProtocolError;
    }

    connection.input_end += @intCast(received);

    assert(connection.input_end <= input_bytes_max);

    return true;
}

fn next(connection: *Connection, timeout_ms: i32) Error![]const u8 {
    assert(timeout_ms >= 0);

    for (0..message_count_max) |_| {
        if (connection.take()) |message| return message;
        if (!try connection.fill(timeout_ms)) return error.Timeout;
    }

    return error.ProtocolError;
}

fn compact(connection: *Connection) void {
    if (connection.input_start == 0) {
        return;
    }

    const remaining = connection.input_end - connection.input_start;
    const source = connection.input[connection.input_start..connection.input_end];

    std.mem.copyForwards(u8, connection.input[0..remaining], source);

    connection.input_start = 0;
    connection.input_end = remaining;

    assert(connection.input_end <= input_bytes_max);
}

fn readable(connection: *const Connection, timeout_ms: i32) Error!bool {
    assert(connection.is_open());
    assert(timeout_ms >= 0);

    var descriptors = [1]linux.pollfd{
        .{ .fd = connection.fd, .events = linux.POLL.IN, .revents = 0 },
    };

    const status = linux.poll(&descriptors, 1, timeout_ms);

    switch (linux.errno(status)) {
        .SUCCESS => {},
        .INTR => return false,
        else => return error.ProtocolError,
    }

    return status > 0;
}

fn queue_push(connection: *Connection, message: []const u8) Error!void {
    assert(message.len == wire.message_bytes);

    if (connection.queue_count == queue_count_max) {
        return error.QueueFull;
    }

    const slot = (connection.queue_head + connection.queue_count) % queue_count_max;

    @memcpy(&connection.queue[slot], message);

    connection.queue_count += 1;

    assert(connection.queue_count <= queue_count_max);
}

fn send_all(connection: *Connection, bytes: []const u8) Error!void {
    assert(connection.is_open());
    assert(bytes.len <= @as(usize, std.math.maxInt(u16)) * 4);

    var sent: usize = 0;

    for (0..send_attempt_max) |_| {
        if (sent == bytes.len) return;

        const remaining = bytes[sent..];

        const written = linux.sendto(
            connection.fd,
            remaining.ptr,
            remaining.len,
            linux.MSG.NOSIGNAL,
            null,
            0,
        );

        switch (linux.errno(written)) {
            .SUCCESS => sent += written,
            .INTR => {},
            else => return error.WriteFailed,
        }
    }

    if (sent != bytes.len) {
        return error.WriteFailed;
    }
}

fn open_socket(connection: *Connection, number: []const u8) Error!void {
    assert(number.len > 0);
    assert(number.len <= display_digits_max);

    const created = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);

    if (linux.errno(created) != .SUCCESS) {
        return error.SocketFailed;
    }

    const fd: posix.fd_t = @intCast(created);
    errdefer _ = linux.close(fd);

    var address = linux.sockaddr.un{ .path = @splat(0) };

    @memcpy(address.path[0..socket_prefix.len], socket_prefix);
    @memcpy(address.path[socket_prefix.len..][0..number.len], number);

    const status = linux.connect(fd, &address, @sizeOf(linux.sockaddr.un));

    if (linux.errno(status) != .SUCCESS) {
        return error.ConnectFailed;
    }

    connection.fd = fd;
    connection.sequence = 0;
    connection.id_count = 0;

    assert(connection.is_open());
}

fn handshake(connection: *Connection, name: []const u8, data: []const u8) Error!void {
    if (name.len > 0) assert(data.len == authority.cookie_bytes);
    if (name.len == 0) assert(data.len == 0);

    assert(connection.is_open());

    var request: [setup_request_bytes_max]u8 = undefined;

    const bytes = wire.setup_request(&request, name, data);

    try connection.send_all(bytes);

    for (0..message_count_max) |_| {
        const available = connection.input_end - connection.input_start;

        if (available >= wire.setup_header_bytes) {
            const header = connection.input[connection.input_start..connection.input_end];
            const length = wire.setup_length(header);

            if (available >= length) {
                return connection.handshake_finish(header[0..length]);
            }
        }

        if (!try connection.fill(wait_ms_default)) return error.Timeout;
    }

    return error.ProtocolError;
}

fn handshake_finish(connection: *Connection, reply: []const u8) Error!void {
    assert(reply.len >= wire.setup_header_bytes);

    switch (wire.setup_status(reply)) {
        .success => {},
        .failed, .authenticate => return error.Refused,
        _ => return error.ProtocolError,
    }

    connection.setup = wire.setup_parse(reply) orelse return error.ProtocolError;
    connection.input_start += @intCast(reply.len);

    assert(connection.setup.root != 0);
    assert(connection.input_start <= connection.input_end);
}

pub fn display_number(display: []const u8) ?[]const u8 {
    if (display.len == 0) return null;

    const rest = if (std.mem.startsWith(u8, display, "unix:"))
        display["unix:".len..]
    else if (std.mem.startsWith(u8, display, ":"))
        display[1..]
    else
        return null;

    const end = std.mem.findScalar(u8, rest, '.') orelse rest.len;
    const number = rest[0..end];

    if (number.len == 0) return null;
    if (number.len > display_digits_max) return null;

    for (number) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }

    return number;
}

fn authority_read(path: []const u8, number: []const u8) ?authority.Cookie {
    assert(number.len > 0);

    if (path.len == 0) return null;
    if (path.len >= path_bytes_max) return null;

    var terminated: [path_bytes_max:0]u8 = @splat(0);

    @memcpy(terminated[0..path.len], path);

    const opened = linux.open(&terminated, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);

    if (linux.errno(opened) != .SUCCESS) {
        return null;
    }

    const fd: posix.fd_t = @intCast(opened);
    defer _ = linux.close(fd);

    var contents: [authority_bytes_max]u8 = undefined;

    const received = linux.read(fd, &contents, contents.len);

    if (linux.errno(received) != .SUCCESS) {
        return null;
    }

    var host: linux.utsname = undefined;

    if (linux.errno(linux.uname(&host)) != .SUCCESS) {
        return null;
    }

    const nodename = std.mem.sliceTo(&host.nodename, 0);

    return authority.find(contents[0..received], number, nodename);
}

const testing = std.testing;

test display_number {
    try testing.expectEqualStrings("0", display_number(":0") orelse return error.Missing);
    try testing.expectEqualStrings("12", display_number(":12.1") orelse return error.Missing);
    try testing.expectEqualStrings("3", display_number("unix:3") orelse return error.Missing);
    try testing.expect(display_number("remote:0") == null);
    try testing.expect(display_number(":") == null);
    try testing.expect(display_number(":x") == null);
    try testing.expect(display_number(":123456") == null);
    try testing.expect(display_number("") == null);
}

test "a connection takes whole messages and leaves a partial one buffered" {
    const connection = try testing.allocator.create(Connection);
    defer testing.allocator.destroy(connection);

    connection.* = .{};

    var reply: [wire.message_bytes + 4]u8 = @splat(0);

    reply[0] = @backingInt(wire.Code.reply);
    wire.put_u32(&reply, 4, 1);

    @memcpy(connection.input[0..reply.len], &reply);
    @memset(connection.input[reply.len..][0..10], 0);

    connection.input_end = reply.len + 10;

    const taken = connection.take() orelse return error.MessageMissing;

    try testing.expectEqual(@as(usize, 36), taken.len);

    const partial = connection.take();

    try testing.expect(partial == null);
    try testing.expectEqual(@as(u32, 10), connection.input_end - connection.input_start);
}

test "the event queue keeps arrival order and refuses past its bound" {
    const connection = try testing.allocator.create(Connection);
    defer testing.allocator.destroy(connection);

    connection.* = .{};

    var message: [wire.message_bytes]u8 = @splat(0);

    for (0..queue_count_max) |index| {
        message[1] = @intCast(index);

        try connection.queue_push(&message);
    }

    try testing.expectError(error.QueueFull, connection.queue_push(&message));

    var popped: [wire.message_bytes]u8 = undefined;

    try testing.expect(connection.queue_pop(&popped));
    try testing.expectEqual(@as(u8, 0), popped[1]);
    try testing.expect(connection.queue_pop(&popped));
    try testing.expectEqual(@as(u8, 1), popped[1]);
}

test "connecting to a display that is not local fails before any socket work" {
    var connection: Connection = .{};

    try testing.expectError(error.DisplayInvalid, connection.connect("host:0", null));
    try testing.expect(!connection.is_open());
}
