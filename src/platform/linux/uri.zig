const std = @import("std");

const interface = @import("../interface.zig");

const assert = std.debug.assert;

pub const line_bytes_max: usize = scheme.len + 3 * interface.clipboard_path_bytes_max + 2;

const hex_digits = "0123456789ABCDEF";
const scheme = "file://";

comptime {
    assert(hex_digits.len == 16);
    assert(line_bytes_max > interface.clipboard_path_bytes_max);
}

pub fn file_line(buffer: *[line_bytes_max]u8, path: []const u8) []const u8 {
    assert(path.len > 0);
    assert(path.len <= interface.clipboard_path_bytes_max);
    assert(path[0] == '/');

    @memcpy(buffer[0..scheme.len], scheme);

    var length: usize = scheme.len;

    for (path) |byte| {
        if (is_unreserved(byte)) {
            buffer[length] = byte;
            length += 1;

            continue;
        }

        buffer[length] = '%';
        buffer[length + 1] = hex_digits[byte >> 4];
        buffer[length + 2] = hex_digits[byte & 0x0F];
        length += 3;
    }

    buffer[length] = '\r';
    buffer[length + 1] = '\n';
    length += 2;

    assert(length <= line_bytes_max);
    assert(length >= scheme.len + path.len + 2);

    return buffer[0..length];
}

fn is_unreserved(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;

    return switch (byte) {
        '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

const testing = std.testing;

fn decode(line: []const u8, target: []u8) ![]const u8 {
    assert(target.len > 0);

    if (!std.mem.startsWith(u8, line, scheme)) return error.SchemeMissing;
    if (!std.mem.endsWith(u8, line, "\r\n")) return error.TerminatorMissing;

    const encoded = line[scheme.len .. line.len - 2];

    var length: usize = 0;
    var index: usize = 0;

    while (index < encoded.len) : (length += 1) {
        if (encoded[index] != '%') {
            target[length] = encoded[index];
            index += 1;

            continue;
        }

        target[length] = try std.fmt.parseInt(u8, encoded[index + 1 ..][0..2], 16);
        index += 3;
    }

    return target[0..length];
}

test file_line {
    const buffer = try testing.allocator.create([line_bytes_max]u8);
    defer testing.allocator.destroy(buffer);

    try testing.expectEqualStrings(
        "file:///home/a/ziggy.png\r\n",
        file_line(buffer, "/home/a/ziggy.png"),
    );

    try testing.expectEqualStrings(
        "file:///tmp/my%20file%2B%25.png\r\n",
        file_line(buffer, "/tmp/my file+%.png"),
    );

    try testing.expectEqualStrings("file:///caf%C3%A9\r\n", file_line(buffer, "/café"));
}

test "every byte of a path survives the encoding" {
    const buffer = try testing.allocator.create([line_bytes_max]u8);
    defer testing.allocator.destroy(buffer);

    var path: [256]u8 = undefined;
    var decoded: [256]u8 = undefined;

    path[0] = '/';

    for (path[1..], 1..) |*byte, value| {
        byte.* = @intCast(value);
    }

    const line = file_line(buffer, &path);

    try testing.expectEqualSlices(u8, &path, try decode(line, &decoded));
    try testing.expect(std.mem.findAny(u8, line[0 .. line.len - 2], " \r\n%\x00") != null);
    try testing.expect(std.mem.findAny(u8, line[0 .. line.len - 2], " \r\n\x00") == null);
}

test "the longest path fits the line buffer" {
    const buffer = try testing.allocator.create([line_bytes_max]u8);
    defer testing.allocator.destroy(buffer);

    var path: [interface.clipboard_path_bytes_max]u8 = @splat(' ');

    path[0] = '/';

    const line = file_line(buffer, &path);

    try testing.expectEqual(line_bytes_max - 2, line.len);
}
