const std = @import("std");

const assert = std.debug.assert;

pub const Cookie = struct {
    bytes: [cookie_bytes]u8,
};

const Entry = struct {
    family: u16,
    address: []const u8,
    number: []const u8,
    name: []const u8,
    data: []const u8,
};

const Reader = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn field(reader: *Reader) ?[]const u8 {
        assert(reader.offset <= reader.bytes.len);

        const length = reader.number_u16() orelse return null;

        if (reader.offset + length > reader.bytes.len) {
            return null;
        }

        const result = reader.bytes[reader.offset..][0..length];

        reader.offset += length;

        assert(reader.offset <= reader.bytes.len);

        return result;
    }

    fn number_u16(reader: *Reader) ?u16 {
        if (reader.offset + 2 > reader.bytes.len) {
            return null;
        }

        const value = std.mem.readInt(u16, reader.bytes[reader.offset..][0..2], .big);

        reader.offset += 2;

        assert(reader.offset <= reader.bytes.len);

        return value;
    }

    fn entry(reader: *Reader) ?Entry {
        const family = reader.number_u16() orelse return null;
        const address = reader.field() orelse return null;
        const number = reader.field() orelse return null;
        const name = reader.field() orelse return null;
        const data = reader.field() orelse return null;

        return .{
            .family = family,
            .address = address,
            .number = number,
            .name = name,
            .data = data,
        };
    }
};

pub const cookie_bytes: u8 = 16;
pub const cookie_name = "MIT-MAGIC-COOKIE-1";
pub const family_local: u16 = 256;
pub const family_wild: u16 = 65535;

const entry_bytes_min: usize = 10;
const file_bytes_max: usize = 1024 * 1024;
const host_bytes_max: usize = 255;

comptime {
    assert(cookie_name.len == 18);
    assert(entry_bytes_min == 5 * 2);
}

pub fn find(file: []const u8, display: []const u8, host: []const u8) ?Cookie {
    assert(display.len > 0);
    assert(file.len <= file_bytes_max);
    assert(host.len <= host_bytes_max);

    var reader = Reader{ .bytes = file };

    const entry_count_max = @divFloor(file.len, entry_bytes_min) + 1;

    for (0..entry_count_max) |_| {
        const entry = reader.entry() orelse return null;

        if (!matches(&entry, display, host)) continue;

        var cookie = Cookie{ .bytes = undefined };

        @memcpy(&cookie.bytes, entry.data);

        return cookie;
    }

    return null;
}

fn matches(entry: *const Entry, display: []const u8, host: []const u8) bool {
    assert(display.len > 0);
    assert(host.len <= host_bytes_max);

    if (!std.mem.eql(u8, entry.name, cookie_name)) return false;
    if (entry.data.len != cookie_bytes) return false;

    if (entry.number.len > 0) {
        if (!std.mem.eql(u8, entry.number, display)) return false;
    }

    if (entry.family == family_wild) {
        return true;
    }

    if (entry.family != family_local) {
        return false;
    }

    return std.mem.eql(u8, entry.address, host);
}

const testing = std.testing;

fn entry_append(
    buffer: []u8,
    offset: usize,
    family: u16,
    fields: []const []const u8,
) usize {
    assert(fields.len == 4);
    assert(offset < buffer.len);

    var cursor = offset;

    std.mem.writeInt(u16, buffer[cursor..][0..2], family, .big);

    cursor += 2;

    for (fields) |text| {
        std.mem.writeInt(u16, buffer[cursor..][0..2], @intCast(text.len), .big);

        @memcpy(buffer[cursor + 2 ..][0..text.len], text);

        cursor += 2 + text.len;
    }

    assert(cursor <= buffer.len);

    return cursor;
}

test find {
    var buffer: [256]u8 = undefined;

    const cookie: [cookie_bytes]u8 = @splat(0x5A);
    const other: [cookie_bytes]u8 = @splat(0x11);

    const elsewhere = "elsewhere";

    var length = entry_append(&buffer, 0, family_local, &.{ elsewhere, "0", cookie_name, &other });

    length = entry_append(&buffer, length, family_local, &.{ "desk", "1", cookie_name, &other });
    length = entry_append(&buffer, length, family_local, &.{ "desk", "0", cookie_name, &cookie });

    const found = find(buffer[0..length], "0", "desk") orelse return error.CookieMissing;

    try testing.expectEqualSlices(u8, &cookie, &found.bytes);
    try testing.expect(find(buffer[0..length], "2", "desk") == null);
    try testing.expect(find(buffer[0 .. length - 1], "0", "desk") == null);
}

test "a wildcard entry matches any host and an empty number any display" {
    var buffer: [128]u8 = undefined;

    const cookie: [cookie_bytes]u8 = @splat(0x33);

    const length = entry_append(&buffer, 0, family_wild, &.{ "", "", cookie_name, &cookie });

    const found = find(buffer[0..length], "7", "anywhere") orelse return error.CookieMissing;

    try testing.expectEqualSlices(u8, &cookie, &found.bytes);
}

test "an entry for another protocol or a short cookie never matches" {
    var buffer: [128]u8 = undefined;

    const short: [4]u8 = @splat(0x44);
    const protocol = "XDM-AUTHORIZATION-1";

    var length = entry_append(&buffer, 0, family_wild, &.{ "", "0", protocol, &short });

    length = entry_append(&buffer, length, family_wild, &.{ "", "0", cookie_name, &short });

    try testing.expect(find(buffer[0..length], "0", "desk") == null);
    try testing.expect(find("", "0", "desk") == null);
}
