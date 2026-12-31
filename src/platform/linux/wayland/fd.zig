const std = @import("std");

const assert = std.debug.assert;

const linux = std.os.linux;
const posix = std.posix;

const Descriptor = posix.fd_t;

pub const SCM_RIGHTS: i32 = 1;
pub const SOL_SOCKET: i32 = 1;
pub const descriptor_count_max: u8 = 28;
const control_bytes: usize = 24;
const header_bytes: usize = 16;
const align_bytes: usize = @sizeOf(usize);
const receive_control_bytes: usize = header_bytes + align_up(descriptor_count_max * @sizeOf(i32));

pub const Error = error{
    SendFailed,
    ReceiveFailed,
    NoDescriptor,
    PipeFailed,
    WouldBlock,
};

pub const Received = struct {
    bytes: usize,
    descriptor_count: u8,
};

const Cmsghdr = extern struct {
    len: usize,
    level: i32,
    kind: i32,
};

comptime {
    assert(@sizeOf(Cmsghdr) == header_bytes);
    assert(align_bytes == 8);
    assert(control_bytes == header_bytes + align_up(@sizeOf(i32)));
    assert(receive_control_bytes >= header_bytes + descriptor_count_max * @sizeOf(i32));
}

pub fn align_up(size: usize) usize {
    assert(size <= std.math.maxInt(usize) - (align_bytes - 1));

    const result = (size + align_bytes - 1) & ~(align_bytes - 1);

    assert(result >= size);
    assert(result % align_bytes == 0);

    return result;
}

pub fn send(socket: posix.fd_t, bytes: []const u8, descriptor: posix.fd_t) Error!void {
    assert(socket >= 0);
    assert(descriptor >= 0);
    assert(bytes.len > 0);

    var control: [control_bytes]u8 align(align_bytes) = @splat(0);
    const header: *Cmsghdr = @ptrCast(@alignCast(&control));

    header.len = header_bytes + @sizeOf(i32);
    header.level = SOL_SOCKET;
    header.kind = SCM_RIGHTS;

    @memcpy(control[header_bytes..][0..@sizeOf(i32)], std.mem.asBytes(&descriptor));

    var vector = [_]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};

    const message = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &vector,
        .iovlen = 1,
        .control = &control,
        .controllen = control_bytes,
        .flags = 0,
    };

    const sent = linux.sendmsg(socket, &message, linux.MSG.NOSIGNAL);

    if (linux.errno(sent) != .SUCCESS) {
        return Error.SendFailed;
    }
}

pub fn receive(
    socket: posix.fd_t,
    buffer: []u8,
    descriptors: *[descriptor_count_max]posix.fd_t,
) Error!Received {
    assert(socket >= 0);
    assert(buffer.len > 0);

    var control: [receive_control_bytes]u8 align(align_bytes) = @splat(0);
    var vector = [_]posix.iovec{.{ .base = buffer.ptr, .len = buffer.len }};

    var message = linux.msghdr{
        .name = null,
        .namelen = 0,
        .iov = &vector,
        .iovlen = 1,
        .control = &control,
        .controllen = receive_control_bytes,
        .flags = 0,
    };

    const flags = linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC;
    const received = linux.recvmsg(socket, &message, flags);

    switch (linux.errno(received)) {
        .SUCCESS => {},
        .AGAIN, .INTR => return Error.WouldBlock,
        else => return Error.ReceiveFailed,
    }

    const count = extract(&control, message.controllen, descriptors);

    if ((message.flags & linux.MSG.CTRUNC) != 0) {
        for (descriptors[0..count]) |descriptor| close(descriptor);

        return Error.ReceiveFailed;
    }

    assert(received <= buffer.len);
    assert(count <= descriptor_count_max);

    return .{ .bytes = received, .descriptor_count = count };
}

fn extract(
    control: *const [receive_control_bytes]u8,
    length: usize,
    descriptors: *[descriptor_count_max]posix.fd_t,
) u8 {
    assert(length <= receive_control_bytes);

    var count: u8 = 0;
    var offset: usize = 0;

    for (0..receive_control_bytes / header_bytes) |_| {
        if (offset + header_bytes > length) break;

        const size = std.mem.readInt(usize, control[offset..][0..@sizeOf(usize)], .little);
        const level = std.mem.readInt(i32, control[offset + 8 ..][0..4], .little);
        const kind = std.mem.readInt(i32, control[offset + 12 ..][0..4], .little);

        if (size < header_bytes) break;
        if (offset + size > length) break;

        if (is_rights(level, kind)) {
            const payload = control[offset + header_bytes .. offset + size];
            const found = payload.len / @sizeOf(i32);

            for (0..found) |index| {
                if (count == descriptor_count_max) break;

                const bytes = payload[index * @sizeOf(i32) ..][0..@sizeOf(i32)];

                descriptors[count] = std.mem.readInt(i32, bytes, .little);
                count += 1;
            }
        }

        offset += align_up(size);
    }

    assert(count <= descriptor_count_max);

    return count;
}

fn is_rights(level: i32, kind: i32) bool {
    if (level != SOL_SOCKET) return false;

    return kind == SCM_RIGHTS;
}

pub fn make_pipe(read_end: *posix.fd_t, write_end: *posix.fd_t) Error!void {
    var pair: [2]i32 = .{ -1, -1 };
    const status = linux.pipe2(&pair, .{ .CLOEXEC = true });

    if (linux.errno(status) != .SUCCESS) {
        return Error.PipeFailed;
    }

    read_end.* = pair[0];
    write_end.* = pair[1];

    assert(read_end.* >= 0);
    assert(write_end.* >= 0);
}

pub fn close(descriptor: Descriptor) void {
    if (descriptor < 0) {
        return;
    }

    _ = linux.close(descriptor);
}

const testing = std.testing;

fn socket_pair() ![2]i32 {
    var pair: [2]i32 = .{ -1, -1 };
    const status = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair);

    if (linux.errno(status) != .SUCCESS) {
        return error.SocketPairUnavailable;
    }

    return pair;
}

test "align_up rounds to the pointer word" {
    try testing.expectEqual(@as(usize, 0), align_up(0));
    try testing.expectEqual(@as(usize, 8), align_up(1));
    try testing.expectEqual(@as(usize, 8), align_up(8));
    try testing.expectEqual(@as(usize, 16), align_up(9));
}

test "an empty control block yields no descriptor" {
    const control: [receive_control_bytes]u8 align(align_bytes) = @splat(0);

    var descriptors: [descriptor_count_max]posix.fd_t = @splat(-1);

    try testing.expectEqual(@as(u8, 0), extract(&control, 0, &descriptors));
    try testing.expectEqual(@as(u8, 0), extract(&control, receive_control_bytes, &descriptors));
}

test "a descriptor received over a socket pair is usable" {
    const pair = try socket_pair();
    defer close(pair[0]);
    defer close(pair[1]);

    var read_end: posix.fd_t = -1;
    var write_end: posix.fd_t = -1;

    try make_pipe(&read_end, &write_end);
    defer close(read_end);

    try send(pair[0], "nimble", write_end);

    close(write_end);

    var buffer: [16]u8 = undefined;
    var descriptors: [descriptor_count_max]posix.fd_t = @splat(-1);

    const received = try receive(pair[1], &buffer, &descriptors);
    defer close(descriptors[0]);

    try testing.expectEqual(@as(usize, 6), received.bytes);
    try testing.expectEqualStrings("nimble", buffer[0..received.bytes]);
    try testing.expectEqual(@as(u8, 1), received.descriptor_count);

    const payload = "clipboard";
    const written = linux.write(descriptors[0], payload, payload.len);

    try testing.expectEqual(@as(usize, payload.len), written);

    var readback: [16]u8 = undefined;
    const size = try posix.read(read_end, &readback);

    try testing.expectEqualStrings(payload, readback[0..size]);
}

test "a receive with nothing waiting reports that it would block" {
    const pair = try socket_pair();
    defer close(pair[0]);
    defer close(pair[1]);

    var buffer: [16]u8 = undefined;
    var descriptors: [descriptor_count_max]posix.fd_t = @splat(-1);

    try testing.expectError(Error.WouldBlock, receive(pair[1], &buffer, &descriptors));
}
