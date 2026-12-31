const std = @import("std");

const platform = @import("platform.zig");

const assert = std.debug.assert;

pub const Event = platform.ClipboardEvent;
pub const Format = platform.ClipboardFormat;
pub const History = platform.ClipboardHistory;
pub const Offer = platform.ClipboardOffer;
pub const PathStyle = platform.ClipboardPathStyle;

pub const CapacityError = error{
    FilesTooMany,
    PathTooLong,
    TextTooLong,
};

pub const PlatformError = error{
    ClipboardUnavailable,
    SendFailed,
    TransferFailed,
};

pub const RequestError = error{
    CountInvalid,
    OfferEmpty,
    PathInvalid,
    TextInvalid,
};

pub const Error = CapacityError || PlatformError || RequestError;

pub const file_count_max = platform.clipboard_file_count_max;
pub const path_bytes_max = platform.clipboard_path_bytes_max;
pub const text_bytes_max = platform.clipboard_text_bytes_max;

pub fn offer(
    comptime Platform: type,
    backend: *Platform,
    comptime Owner: type,
    owner: *Owner,
    content: *const Offer,
    comptime callback: fn (*Owner, Event) void,
) Error!void {
    comptime assert(Platform.capabilities.clipboard);

    try validate(Platform.clipboard_path_style, content);

    const Trampoline = struct {
        fn invoke(context: *anyopaque, event: Event) void {
            const typed: *Owner = @ptrCast(@alignCast(context));

            callback(typed, event);
        }
    };

    return backend.clipboard_offer(content, .{ .context = owner, .invoke = Trampoline.invoke });
}

pub fn paste(comptime Platform: type, backend: *Platform) bool {
    comptime assert(Platform.capabilities.clipboard);

    return backend.clipboard_paste();
}

pub fn replace(
    comptime Platform: type,
    backend: *Platform,
    select_count: u32,
    text: []const u8,
) Error!void {
    comptime assert(Platform.capabilities.clipboard);

    assert(select_count >= 1);
    assert(text.len >= 1);

    try validate(Platform.clipboard_path_style, &.{ .text = text });

    return backend.clipboard_replace(select_count, text);
}

pub fn set(comptime Platform: type, backend: *Platform, text: []const u8) Error!void {
    comptime assert(Platform.capabilities.clipboard);

    assert(text.len >= 1);

    const content = Offer{ .text = text };

    try validate(Platform.clipboard_path_style, &content);

    return backend.clipboard_offer(&content, null);
}

pub fn validate(style: PathStyle, content: *const Offer) (CapacityError || RequestError)!void {
    if (content.text.len == 0) {
        if (content.files.len == 0) return error.OfferEmpty;
    }

    if (content.text.len > text_bytes_max) return error.TextTooLong;
    if (content.files.len > file_count_max) return error.FilesTooMany;
    if (!std.unicode.utf8ValidateSlice(content.text)) return error.TextInvalid;
    if (std.mem.findScalar(u8, content.text, 0) != null) return error.TextInvalid;

    for (content.files) |path| {
        try validate_path(style, path);
    }

    assert(content.text.len <= text_bytes_max);
    assert(content.files.len <= file_count_max);
}

fn validate_path(style: PathStyle, path: []const u8) (CapacityError || RequestError)!void {
    if (path.len > path_bytes_max) return error.PathTooLong;
    if (!is_absolute(style, path)) return error.PathInvalid;
    if (std.mem.findAny(u8, path, "\x00\r\n") != null) return error.PathInvalid;
    if (!std.unicode.utf8ValidateSlice(path)) return error.PathInvalid;

    assert(path.len > 0);
}

pub fn is_absolute(style: PathStyle, path: []const u8) bool {
    if (path.len == 0) {
        return false;
    }

    return switch (style) {
        .posix => path[0] == '/',
        .windows => is_absolute_windows(path),
    };
}

fn is_absolute_windows(path: []const u8) bool {
    assert(path.len > 0);

    if (std.mem.startsWith(u8, path, "\\\\")) return path.len > 2;
    if (path.len < 3) return false;
    if (!std.ascii.isAlphabetic(path[0])) return false;
    if (path[1] != ':') return false;

    return path[2] == '\\' or path[2] == '/';
}

const testing = std.testing;

const Fake = platform.Fake;

const Watcher = struct {
    reads_text: u32 = 0,
    reads_files: u32 = 0,
    lost: u32 = 0,

    fn on_clipboard(watcher: *Watcher, event: Event) void {
        switch (event) {
            .read => |format| switch (format) {
                .text => watcher.reads_text += 1,
                .files => watcher.reads_files += 1,
            },
            .lost => watcher.lost += 1,
        }
    }
};

fn fake_create() !*Fake {
    const fake = try testing.allocator.create(Fake);
    errdefer testing.allocator.destroy(fake);

    try fake.init(.{});

    return fake;
}

fn fake_destroy(fake: *Fake) void {
    fake.deinit();

    testing.allocator.destroy(fake);
}

test offer {
    const fake = try fake_create();
    defer fake_destroy(fake);

    var watcher = Watcher{};

    const files = [_][]const u8{ "/tmp/ziggy.png", "/tmp/reference.webp" };
    const content = Offer{ .text = "prompt", .files = &files, .history = .excluded };

    try offer(Fake, fake, Watcher, &watcher, &content, Watcher.on_clipboard);

    try testing.expect(fake.clipboard.read(.files));
    try testing.expect(fake.clipboard.read(.text));
    try testing.expectEqualStrings("/tmp/reference.webp", fake.clipboard.store.path(1));
    try testing.expectEqual(History.excluded, fake.clipboard.store.history);

    fake.clipboard.take();

    try testing.expect(!fake.clipboard.read(.files));
    try testing.expectEqual(@as(u32, 1), watcher.reads_files);
    try testing.expectEqual(@as(u32, 1), watcher.reads_text);
    try testing.expectEqual(@as(u32, 1), watcher.lost);
}

test "replacing your own offer never reports it lost" {
    const fake = try fake_create();
    defer fake_destroy(fake);

    var first = Watcher{};
    var second = Watcher{};

    const files = [_][]const u8{"/tmp/one.png"};

    try offer(Fake, fake, Watcher, &first, &.{ .files = &files }, Watcher.on_clipboard);
    try offer(Fake, fake, Watcher, &second, &.{ .text = "next" }, Watcher.on_clipboard);

    try testing.expect(!fake.clipboard.read(.files));
    try testing.expect(fake.clipboard.read(.text));
    try testing.expectEqual(@as(u32, 0), first.lost);
    try testing.expectEqual(@as(u32, 0), first.reads_files);
    try testing.expectEqual(@as(u32, 1), second.reads_text);
}

test paste {
    const fake = try fake_create();
    defer fake_destroy(fake);

    try testing.expect(paste(Fake, fake));

    const entry = fake.record.last() orelse return error.EntryMissing;

    try testing.expect(entry.kind == .key_combination);
    try testing.expect(entry.modifiers.ctrl());
}

test replace {
    const fake = try fake_create();
    defer fake_destroy(fake);

    try replace(Fake, fake, 6, "hello");

    try testing.expectEqual(@as(u16, 1), fake.record.count_of(.clipboard_offer));
    try testing.expectEqual(@as(u16, 6), fake.record.count_of(.key_press));
    const invalid = replace(Fake, fake, 1, &[_]u8{ 0xC3, 0x28 });

    try testing.expectError(error.TextInvalid, invalid);
}

test set {
    const fake = try fake_create();
    defer fake_destroy(fake);

    try set(Fake, fake, "signature");

    const entry = fake.record.last() orelse return error.EntryMissing;

    try testing.expectEqualStrings("signature", entry.body());
    try testing.expectEqualStrings("signature", fake.clipboard.store.text());

    const long = try testing.allocator.alloc(u8, text_bytes_max + 1);
    defer testing.allocator.free(long);

    @memset(long, 'a');

    const refused = set(Fake, fake, long);

    try testing.expectError(error.TextTooLong, refused);
}

test validate {
    const files: [2][]const u8 = @splat("/tmp/a.png");
    const crowded: [file_count_max + 1][]const u8 = @splat("/tmp/a.png");
    const relative = [_][]const u8{"a.png"};
    const broken = [_][]const u8{"/tmp/a\nb.png"};
    const windows = [_][]const u8{"C:\\Users\\a.png"};

    try validate(.posix, &.{ .text = "x" });
    try validate(.posix, &.{ .files = &files });
    try validate(.windows, &.{ .files = &windows });

    try testing.expectError(error.OfferEmpty, validate(.posix, &.{}));
    try testing.expectError(error.FilesTooMany, validate(.posix, &.{ .files = &crowded }));
    try testing.expectError(error.PathInvalid, validate(.posix, &.{ .files = &relative }));
    try testing.expectError(error.PathInvalid, validate(.posix, &.{ .files = &broken }));
    try testing.expectError(error.PathInvalid, validate(.posix, &.{ .files = &windows }));
    try testing.expectError(error.TextInvalid, validate(.posix, &.{ .text = "a\x00b" }));
}

test is_absolute {
    try testing.expect(is_absolute(.posix, "/home/a.png"));
    try testing.expect(!is_absolute(.posix, "home/a.png"));
    try testing.expect(!is_absolute(.posix, ""));
    try testing.expect(is_absolute(.windows, "C:\\a.png"));
    try testing.expect(is_absolute(.windows, "d:/a.png"));
    try testing.expect(is_absolute(.windows, "\\\\server\\share\\a.png"));
    try testing.expect(!is_absolute(.windows, "C:a.png"));
    try testing.expect(!is_absolute(.windows, "\\\\"));
    try testing.expect(!is_absolute(.windows, "/a.png"));
}
