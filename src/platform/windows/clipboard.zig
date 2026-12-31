const std = @import("std");

const interface = @import("../interface.zig");
const keycode = @import("../../keycode.zig");
const modifier = @import("../../modifier.zig");
const simulate_key = @import("simulate.zig").key;
const win32 = @import("win32.zig");

const assert = std.debug.assert;

const Event = interface.ClipboardEvent;
const Events = interface.ClipboardEvents;
const Format = interface.ClipboardFormat;
const Keycode = keycode.Keycode;
const Observer = interface.ClipboardObserver;
const Offer = interface.ClipboardOffer;
const Store = interface.ClipboardStore;

window: ?win32.HWND = null,
registered: bool = false,
store: Store = .{},
observer: ?Observer = null,
offered: bool = false,
emptying: bool = false,
generation: u32 = 0,
rendered_text: bool = false,
rendered_files: bool = false,
pending: Events = .{},
format_exclude: u32 = 0,
format_history: u32 = 0,
format_cloud: u32 = 0,

const Clipboard = @This();

pub const Error = error{
    ClipboardUnavailable,
    CountInvalid,
    SendFailed,
    TransferFailed,
};

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("nimble_clipboard");
const name_cloud = std.unicode.utf8ToUtf16LeStringLiteral("CanUploadToCloudClipboard");
const name_exclude = std.unicode.utf8ToUtf16LeStringLiteral(
    "ExcludeClipboardContentFromMonitorProcessing",
);
const name_history = std.unicode.utf8ToUtf16LeStringLiteral("CanIncludeInClipboardHistory");
const message_deliver: u32 = win32.WM_APP + 0x51;
const open_attempt_max: u32 = 20;
const open_retry_ms: u32 = 5;
const select_count_max: u32 = 1024;
const settle_ms: u32 = 20;

comptime {
    assert(open_attempt_max > 0);
    assert(message_deliver > win32.WM_APP);
    assert(@sizeOf(win32.DROPFILES) == 20);
}

pub fn close(clipboard: *Clipboard) void {
    if (clipboard.window) |window| {
        _ = win32.DestroyWindow(window);
    }

    if (clipboard.registered) {
        _ = win32.UnregisterClassW(class_name, win32.GetModuleHandleW(null));
    }

    clipboard.window = null;
    clipboard.registered = false;
    clipboard.offered = false;
    clipboard.observer = null;
    clipboard.pending = .{};
    clipboard.store.clear();

    assert(clipboard.window == null);
}

pub fn offer(clipboard: *Clipboard, content: *const Offer, observer: ?Observer) Error!void {
    assert(content.text.len <= interface.clipboard_text_bytes_max);
    assert(content.files.len <= interface.clipboard_file_count_max);

    const window = try clipboard.open();

    clipboard.store.fill(content);
    clipboard.observer = observer;
    clipboard.offered = false;
    clipboard.rendered_text = false;
    clipboard.rendered_files = false;
    clipboard.generation +%= 1;

    clipboard.claim(window) catch |err| {
        clipboard.observer = null;
        clipboard.store.clear();

        return err;
    };

    clipboard.offered = true;

    assert(clipboard.window != null);
}

fn claim(clipboard: *Clipboard, window: win32.HWND) Error!void {
    assert(clipboard.store.has(.text) or clipboard.store.has(.files));

    if (!open_clipboard(window)) {
        return Error.ClipboardUnavailable;
    }

    defer _ = win32.CloseClipboard();

    clipboard.emptying = true;

    const emptied = win32.EmptyClipboard() != 0;

    clipboard.emptying = false;

    if (!emptied) {
        return Error.TransferFailed;
    }

    if (clipboard.store.has(.text)) {
        _ = win32.SetClipboardData(@backingInt(win32.CF_UNICODETEXT), null);
    }

    if (clipboard.store.has(.files)) {
        _ = win32.SetClipboardData(@backingInt(win32.CF_HDROP), null);
    }

    if (clipboard.store.history == .excluded) {
        clipboard.exclude_from_history();
    }
}

fn exclude_from_history(clipboard: *const Clipboard) void {
    assert(clipboard.store.history == .excluded);

    const formats = [_]u32{
        clipboard.format_exclude,
        clipboard.format_history,
        clipboard.format_cloud,
    };

    for (formats) |format| {
        if (format == 0) continue;

        const handle = global_dword(0) orelse continue;

        if (win32.SetClipboardData(format, @ptrFromInt(@as(usize, @bitCast(handle)))) == null) {
            _ = win32.GlobalFree(handle);
        }
    }
}

fn open(clipboard: *Clipboard) Error!win32.HWND {
    if (clipboard.window) |window| {
        return window;
    }

    const instance = win32.GetModuleHandleW(null);

    if (!clipboard.registered) {
        try register_class(instance);

        clipboard.registered = true;
    }

    const parent: win32.HWND = @ptrFromInt(@as(usize, @bitCast(win32.HWND_MESSAGE)));

    const window = win32.CreateWindowExW(
        0,
        class_name,
        null,
        0,
        0,
        0,
        0,
        0,
        parent,
        null,
        instance,
        clipboard,
    ) orelse return Error.ClipboardUnavailable;

    clipboard.window = window;
    clipboard.format_exclude = win32.RegisterClipboardFormatW(name_exclude);
    clipboard.format_history = win32.RegisterClipboardFormatW(name_history);
    clipboard.format_cloud = win32.RegisterClipboardFormatW(name_cloud);

    return window;
}

fn register_class(instance: ?win32.HINSTANCE) Error!void {
    if (instance == null) return Error.ClipboardUnavailable;

    const class = win32.WNDCLASSEXW{
        .cbSize = @sizeOf(win32.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = procedure,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name,
        .hIconSm = null,
    };

    if (win32.RegisterClassExW(&class) != 0) {
        return;
    }

    switch (win32.GetLastError()) {
        .CLASS_ALREADY_EXISTS => {},
        else => return Error.ClipboardUnavailable,
    }
}

fn open_clipboard(window: win32.HWND) bool {
    for (0..open_attempt_max) |_| {
        if (win32.OpenClipboard(window) != 0) return true;

        win32.Sleep(open_retry_ms);
    }

    return false;
}

fn procedure(
    window: win32.HWND,
    message: u32,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.c) win32.LRESULT {
    if (message == win32.WM_NCCREATE) {
        const create: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const context: isize = @bitCast(@intFromPtr(create.lpCreateParams));

        _ = win32.SetWindowLongPtrW(window, win32.GWLP_USERDATA, context);

        return win32.DefWindowProcW(window, message, wparam, lparam);
    }

    const stored = win32.GetWindowLongPtrW(window, win32.GWLP_USERDATA);

    if (stored == 0) {
        return win32.DefWindowProcW(window, message, wparam, lparam);
    }

    const clipboard: *Clipboard = @ptrFromInt(@as(usize, @bitCast(stored)));

    switch (message) {
        win32.WM_RENDERFORMAT => _ = clipboard.render(@intCast(wparam)),
        win32.WM_RENDERALLFORMATS => clipboard.render_all(window),
        win32.WM_DESTROYCLIPBOARD => clipboard.destroyed(window),
        message_deliver => clipboard.deliver(),
        else => return win32.DefWindowProcW(window, message, wparam, lparam),
    }

    return 0;
}

fn render(clipboard: *Clipboard, format: u32) bool {
    if (format == 0) return false;
    if (!clipboard.offered) return false;

    const kind = format_of(format) orelse return false;
    const handle = clipboard.global_of(kind) orelse return false;

    if (win32.SetClipboardData(format, @ptrFromInt(@as(usize, @bitCast(handle)))) == null) {
        _ = win32.GlobalFree(handle);

        return false;
    }

    switch (kind) {
        .text => clipboard.rendered_text = true,
        .files => clipboard.rendered_files = true,
    }

    clipboard.queue(.{ .read = kind });

    return true;
}

fn render_all(clipboard: *Clipboard, window: win32.HWND) void {
    if (!clipboard.offered) return;
    if (!open_clipboard(window)) return;

    defer _ = win32.CloseClipboard();

    if (win32.GetClipboardOwner() != window) {
        return;
    }

    const formats = [_]Format{ .text, .files };

    for (formats) |kind| {
        if (!clipboard.store.has(kind)) continue;
        if (clipboard.is_rendered(kind)) continue;

        const handle = clipboard.global_of(kind) orelse continue;
        const format = format_native(kind);

        if (win32.SetClipboardData(format, @ptrFromInt(@as(usize, @bitCast(handle)))) == null) {
            _ = win32.GlobalFree(handle);
        }
    }
}

fn destroyed(clipboard: *Clipboard, window: win32.HWND) void {
    assert(clipboard.window == window);

    if (clipboard.emptying) return;
    if (!clipboard.offered) return;

    clipboard.offered = false;
    clipboard.queue(.lost);
}

fn queue(clipboard: *Clipboard, event: Event) void {
    if (clipboard.pending.is_full()) {
        return;
    }

    clipboard.pending.push(event);

    const window = clipboard.window orelse return;

    _ = win32.PostMessageW(window, message_deliver, clipboard.generation, 0);
}

fn deliver(clipboard: *Clipboard) void {
    const events = clipboard.pending;

    clipboard.pending = .{};

    const generation = clipboard.generation;

    for (events.slice()) |event| {
        if (clipboard.generation != generation) return;

        const observer = clipboard.observer orelse return;

        switch (event) {
            .lost => {
                clipboard.observer = null;
                clipboard.store.clear();

                observer.invoke(observer.context, event);

                return;
            },
            .read => {
                if (!clipboard.offered) return;

                observer.invoke(observer.context, event);
            },
        }
    }
}

fn is_rendered(clipboard: *const Clipboard, kind: Format) bool {
    return switch (kind) {
        .text => clipboard.rendered_text,
        .files => clipboard.rendered_files,
    };
}

fn format_of(format: u32) ?Format {
    if (format == @backingInt(win32.CF_UNICODETEXT)) return .text;
    if (format == @backingInt(win32.CF_HDROP)) return .files;

    return null;
}

fn format_native(kind: Format) u32 {
    return switch (kind) {
        .text => @backingInt(win32.CF_UNICODETEXT),
        .files => @backingInt(win32.CF_HDROP),
    };
}

fn global_of(clipboard: *const Clipboard, kind: Format) ?isize {
    if (!clipboard.store.has(kind)) {
        return null;
    }

    return switch (kind) {
        .text => global_text(clipboard.store.text()),
        .files => global_files(&clipboard.store),
    };
}

fn global_dword(value: u32) ?isize {
    const handle = win32.GlobalAlloc(win32.GMEM_MOVEABLE, @sizeOf(u32));

    if (handle == 0) {
        return null;
    }

    const memory = win32.GlobalLock(handle) orelse {
        _ = win32.GlobalFree(handle);

        return null;
    };

    const target: [*]u8 = @ptrCast(memory);

    std.mem.writeInt(u32, target[0..4], value, .little);

    _ = win32.GlobalUnlock(handle);

    return handle;
}

fn unit_count_of(text: []const u8) ?usize {
    assert(text.len > 0);

    const units = std.unicode.calcUtf16LeLen(text) catch |err| switch (err) {
        error.Utf8CodepointTooLarge,
        error.Utf8EncodesSurrogateHalf,
        error.Utf8ExpectedContinuation,
        error.Utf8InvalidStartByte,
        error.Utf8OverlongEncoding,
        => return null,
    };

    assert(units <= text.len);

    return units;
}

fn global_text(text: []const u8) ?isize {
    assert(text.len > 0);

    const units = unit_count_of(text) orelse return null;
    const handle = win32.GlobalAlloc(win32.GMEM_MOVEABLE, (units + 1) * 2);

    if (handle == 0) {
        return null;
    }

    const memory = win32.GlobalLock(handle) orelse {
        _ = win32.GlobalFree(handle);

        return null;
    };

    const target: [*]u16 = @ptrCast(@alignCast(memory));
    const written = std.unicode.utf8ToUtf16Le(target[0..units], text) catch units;

    target[units] = 0;

    _ = win32.GlobalUnlock(handle);

    assert(written == units);

    return handle;
}

fn global_files(store: *const Store) ?isize {
    assert(store.path_count > 0);

    var units: usize = 1;

    for (0..store.path_count) |index| {
        const path = store.path(@intCast(index));
        const path_units = unit_count_of(path) orelse return null;

        units += path_units + 1;
    }

    const header_bytes = @sizeOf(win32.DROPFILES);
    const flags = win32.GMEM_MOVEABLE | win32.GMEM_ZEROINIT;
    const handle = win32.GlobalAlloc(flags, header_bytes + units * 2);

    if (handle == 0) {
        return null;
    }

    const memory = win32.GlobalLock(handle) orelse {
        _ = win32.GlobalFree(handle);

        return null;
    };

    const bytes: [*]u8 = @ptrCast(memory);
    const header: *win32.DROPFILES = @ptrCast(@alignCast(memory));

    header.* = .{ .pFiles = header_bytes, .pt = .{ .x = 0, .y = 0 }, .fNC = 0, .fWide = 1 };

    const target: [*]u16 = @ptrCast(@alignCast(bytes + header_bytes));
    const written = encode_paths(store, target[0..units]);

    _ = win32.GlobalUnlock(handle);

    assert(written == units);

    return handle;
}

fn encode_paths(store: *const Store, target: []u16) usize {
    assert(target.len > store.path_count);

    var cursor: usize = 0;

    for (0..store.path_count) |index| {
        const path = store.path(@intCast(index));

        const written = std.unicode.utf8ToUtf16Le(target[cursor..], path) catch |err| switch (err) {
            error.InvalidUtf8 => return 0,
        };

        cursor += written;
        target[cursor] = 0;
        cursor += 1;
    }

    target[cursor] = 0;
    cursor += 1;

    assert(cursor <= target.len);

    return cursor;
}

pub fn paste() bool {
    return simulate_key.combination(&modifier.Set.from(.{ .ctrl = true }), .v);
}

fn select_left(count: u32) Error!void {
    assert(count > 0);

    if (count > select_count_max) {
        return Error.CountInvalid;
    }

    if (!simulate_key.key_down(Keycode.shift_left)) {
        return Error.SendFailed;
    }

    var index: u32 = 0;

    while (index < count) : (index += 1) {
        if (!simulate_key.press(Keycode.arrow_left)) {
            _ = simulate_key.key_up(Keycode.shift_left);

            return Error.SendFailed;
        }
    }

    if (!simulate_key.key_up(Keycode.shift_left)) {
        return Error.SendFailed;
    }
}

pub fn replace(clipboard: *Clipboard, select_count: u32, text: []const u8) Error!void {
    assert(select_count > 0);
    assert(text.len > 0);

    try select_left(select_count);

    win32.Sleep(settle_ms);

    try clipboard.offer(&.{ .text = text }, null);

    win32.Sleep(settle_ms);

    if (!paste()) {
        return Error.SendFailed;
    }
}

const testing = std.testing;

const Tally = struct {
    reads: u32 = 0,
    lost: u32 = 0,

    fn invoke(context: *anyopaque, event: Event) void {
        const tally: *Tally = @ptrCast(@alignCast(context));

        switch (event) {
            .read => tally.reads += 1,
            .lost => tally.lost += 1,
        }
    }
};

test "the file list encodes each path and a closing terminator" {
    const store = try testing.allocator.create(Store);
    defer testing.allocator.destroy(store);

    store.* = .{};

    const files = [_][]const u8{ "C:\\a.png", "D:\\caf\xc3\xa9.png" };

    store.fill(&.{ .files = &files });

    var target: [32]u16 = @splat(0xFFFF);

    const written = encode_paths(store, &target);

    try testing.expectEqual(@as(usize, 9 + 12 + 1), written);
    try testing.expectEqual(@as(u16, 'C'), target[0]);
    try testing.expectEqual(@as(u16, 0), target[8]);
    try testing.expectEqual(@as(u16, 0xE9), target[15]);
    try testing.expectEqual(@as(u16, 0), target[20]);
    try testing.expectEqual(@as(u16, 0), target[21]);
    try testing.expectEqual(@as(u16, 0xFFFF), target[22]);
}

test "a delivery reports reads and stops at a loss" {
    const clipboard = try testing.allocator.create(Clipboard);
    defer testing.allocator.destroy(clipboard);

    clipboard.* = .{};

    var tally = Tally{};

    clipboard.store.fill(&.{ .text = "prompt" });
    clipboard.observer = .{ .context = &tally, .invoke = Tally.invoke };
    clipboard.offered = true;
    clipboard.pending.push(.{ .read = .text });
    clipboard.pending.push(.lost);
    clipboard.pending.push(.{ .read = .text });

    clipboard.deliver();
    clipboard.deliver();

    try testing.expectEqual(@as(u32, 1), tally.reads);
    try testing.expectEqual(@as(u32, 1), tally.lost);
    try testing.expect(clipboard.observer == null);
}

test "the native formats map to the offer formats and back" {
    const text = format_of(format_native(.text)) orelse return error.FormatMissing;
    const files = format_of(format_native(.files)) orelse return error.FormatMissing;

    try testing.expectEqual(Format.text, text);
    try testing.expectEqual(Format.files, files);
    try testing.expect(format_of(1) == null);
}

test "selecting left rejects an oversized count" {
    try testing.expectError(Error.CountInvalid, select_left(select_count_max + 1));
}
