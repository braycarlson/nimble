const std = @import("std");

const interface = @import("../interface.zig");

const assert = std.debug.assert;

const Format = interface.ClipboardFormat;
const Observer = interface.ClipboardObserver;
const Offer = interface.ClipboardOffer;
const Store = interface.ClipboardStore;

store: Store = .{},
observer: ?Observer = null,
offered: bool = false,
read_count: u32 = 0,

const Clipboard = @This();

pub const Error = error{
    ClipboardUnavailable,
    CountInvalid,
    SendFailed,
};

pub const select_count_max: u32 = 1024;

comptime {
    assert(select_count_max > 0);
}

pub fn offer(clipboard: *Clipboard, content: *const Offer, observer: ?Observer) void {
    assert(content.text.len <= interface.clipboard_text_bytes_max);
    assert(content.files.len <= interface.clipboard_file_count_max);

    clipboard.store.fill(content);
    clipboard.observer = observer;
    clipboard.offered = true;

    assert(clipboard.store.has(.text) or clipboard.store.has(.files));
}

pub fn read(clipboard: *Clipboard, format: Format) bool {
    if (!clipboard.offered) return false;
    if (!clipboard.store.has(format)) return false;

    clipboard.read_count += 1;

    assert(clipboard.read_count > 0);

    const observer = clipboard.observer orelse return true;

    observer.invoke(observer.context, .{ .read = format });

    return true;
}

pub fn take(clipboard: *Clipboard) void {
    if (!clipboard.offered) {
        return;
    }

    const observer = clipboard.observer;

    clipboard.offered = false;
    clipboard.observer = null;
    clipboard.store.clear();

    assert(!clipboard.store.has(.text));

    const lost = observer orelse return;

    lost.invoke(lost.context, .lost);
}

const testing = std.testing;

const Tally = struct {
    reads: u32 = 0,
    lost: u32 = 0,

    fn invoke(context: *anyopaque, event: interface.ClipboardEvent) void {
        const tally: *Tally = @ptrCast(@alignCast(context));

        switch (event) {
            .read => tally.reads += 1,
            .lost => tally.lost += 1,
        }
    }
};

test "the fake clipboard serves what was offered and reports a takeover" {
    const clipboard = try testing.allocator.create(Clipboard);
    defer testing.allocator.destroy(clipboard);

    clipboard.* = .{};

    var tally = Tally{};

    try testing.expect(!clipboard.read(.text));

    clipboard.offer(&.{ .text = "nimble" }, .{ .context = &tally, .invoke = Tally.invoke });

    try testing.expectEqualStrings("nimble", clipboard.store.text());
    try testing.expect(clipboard.read(.text));
    try testing.expect(!clipboard.read(.files));

    clipboard.take();
    clipboard.take();

    try testing.expect(!clipboard.read(.text));
    try testing.expectEqual(@as(u32, 1), tally.reads);
    try testing.expectEqual(@as(u32, 1), tally.lost);
}
