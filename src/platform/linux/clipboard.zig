const std = @import("std");

const data_control = @import("wayland.zig").data_control;
const Display = @import("display.zig");
const interface = @import("../interface.zig");
const keycode = @import("../../keycode.zig");
const modifier = @import("../../modifier.zig");
const simulate_key = @import("simulate.zig").key;
const time = @import("time.zig");
const Timer = @import("timer.zig");
const uinput = @import("uinput.zig");
const x11 = @import("x11.zig");

const assert = std.debug.assert;
const posix = std.posix;

const Device = uinput.Device;
const Event = interface.ClipboardEvent;
const Events = interface.ClipboardEvents;
const Keycode = keycode.Keycode;
const Observer = interface.ClipboardObserver;
const Offer = interface.ClipboardOffer;
const Store = interface.ClipboardStore;
const Watch = Timer.Watch;

mechanism: Mechanism = .none,
store: Store = .{},
observer: ?Observer = null,
offered: bool = false,
generation: u32 = 0,
watch: ?Watch = null,
display: *const Display = &Display.none,

const Clipboard = @This();

pub const Mechanism = union(enum) {
    none,
    data_control: data_control.Session,
    x11: x11.Selection,
};

pub const Error = error{
    ClipboardUnavailable,
    CountInvalid,
    SendFailed,
    TransferFailed,
};

const claim_attempt_max: u32 = 2;
const drain_round_max: u32 = 16;
const select_count_max: u32 = 1024;
const settle_ms: u32 = 20;

const ctrl = modifier.Set.from(.{ .ctrl = true });

comptime {
    assert(claim_attempt_max >= 2);
    assert(drain_round_max > 0);
    assert(select_count_max > 0);
}

pub fn reset(clipboard: *Clipboard) void {
    clipboard.disconnect();

    clipboard.offered = false;
    clipboard.observer = null;
    clipboard.store.clear();

    assert(!clipboard.offered);
    assert(clipboard.mechanism == .none);
}

pub fn set_watch(clipboard: *Clipboard, watch: Watch) void {
    assert(clipboard.mechanism == .none);

    clipboard.watch = watch;
}

pub fn clear_watch(clipboard: *Clipboard) void {
    clipboard.disconnect();
    clipboard.watch = null;

    assert(clipboard.mechanism == .none);
}

pub fn handle(clipboard: *const Clipboard) posix.fd_t {
    return switch (clipboard.mechanism) {
        .none => -1,
        .data_control => |*session| session.handle(),
        .x11 => |*selection| selection.handle(),
    };
}

pub fn offer(clipboard: *Clipboard, content: *const Offer, observer: ?Observer) Error!void {
    assert(content.text.len <= interface.clipboard_text_bytes_max);
    assert(content.files.len <= interface.clipboard_file_count_max);

    clipboard.store.fill(content);
    clipboard.observer = observer;
    clipboard.offered = false;
    clipboard.generation +%= 1;

    clipboard.claim_with_retry() catch |err| {
        clipboard.observer = null;
        clipboard.store.clear();

        return err;
    };

    clipboard.offered = true;

    assert(clipboard.mechanism != .none);
}

pub fn drain(clipboard: *Clipboard) void {
    for (0..drain_round_max) |_| {
        var events = Events{};
        var healthy = true;

        clipboard.drain_once(&events) catch |err| switch (err) {
            error.TransferFailed => healthy = false,
        };

        const full = events.is_full();

        clipboard.deliver(events.slice());

        if (!healthy) {
            clipboard.fail();

            return;
        }

        if (!full) return;
    }
}

fn drain_once(clipboard: *Clipboard, events: *Events) error{TransferFailed}!void {
    switch (clipboard.mechanism) {
        .none => {},
        .data_control => |*session| session.drain(&clipboard.store, events) catch {
            return error.TransferFailed;
        },
        .x11 => |*selection| selection.drain(&clipboard.store, events) catch {
            return error.TransferFailed;
        },
    }
}

fn deliver(clipboard: *Clipboard, events: []const Event) void {
    assert(events.len <= interface.clipboard_event_count_max);

    const generation = clipboard.generation;

    for (events) |event| {
        if (clipboard.generation != generation) return;
        if (!clipboard.offered) return;

        switch (event) {
            .lost => {
                clipboard.lose();

                return;
            },
            .read => {
                const observer = clipboard.observer orelse continue;

                observer.invoke(observer.context, event);
            },
        }
    }
}

fn fail(clipboard: *Clipboard) void {
    clipboard.disconnect();

    if (clipboard.offered) {
        clipboard.lose();
    }

    assert(!clipboard.offered);
    assert(clipboard.mechanism == .none);
}

fn lose(clipboard: *Clipboard) void {
    assert(clipboard.offered);

    const observer = clipboard.observer;

    clipboard.offered = false;
    clipboard.observer = null;
    clipboard.store.clear();

    const lost = observer orelse return;

    lost.invoke(lost.context, .lost);
}

fn claim_with_retry(clipboard: *Clipboard) Error!void {
    for (0..claim_attempt_max) |_| {
        try clipboard.connect();

        clipboard.claim() catch |err| switch (err) {
            error.TransferFailed => {
                clipboard.disconnect();

                continue;
            },
        };

        return;
    }

    return Error.TransferFailed;
}

fn claim(clipboard: *Clipboard) error{TransferFailed}!void {
    assert(clipboard.mechanism != .none);

    switch (clipboard.mechanism) {
        .none => return error.TransferFailed,
        .data_control => |*session| session.claim(&clipboard.store) catch {
            return error.TransferFailed;
        },
        .x11 => |*selection| selection.claim() catch return error.TransferFailed,
    }
}

fn connect(clipboard: *Clipboard) Error!void {
    if (clipboard.mechanism != .none) {
        return;
    }

    if (clipboard.display.wayland_socket()) |path| {
        if (clipboard.connect_data_control(path)) return;
    }

    if (clipboard.display.x11_name()) |name| {
        if (clipboard.connect_x11(name, clipboard.display.x11_authority())) return;
    }

    assert(clipboard.mechanism == .none);

    return Error.ClipboardUnavailable;
}

fn connect_data_control(clipboard: *Clipboard, path: []const u8) bool {
    assert(path.len > 0);
    assert(clipboard.mechanism == .none);

    clipboard.mechanism = .{ .data_control = .{} };

    const session = &clipboard.mechanism.data_control;

    data_control.open(session, path) catch {
        clipboard.mechanism = .none;

        return false;
    };

    if (!clipboard.watch_add(session.handle())) {
        session.close();
        clipboard.mechanism = .none;

        return false;
    }

    return true;
}

fn connect_x11(clipboard: *Clipboard, name: []const u8, authority: ?[]const u8) bool {
    assert(name.len > 0);
    if (authority) |path| assert(path.len > 0);
    assert(clipboard.mechanism == .none);

    clipboard.mechanism = .{ .x11 = .{} };

    const selection = &clipboard.mechanism.x11;

    selection.open(name, authority) catch {
        clipboard.mechanism = .none;

        return false;
    };

    if (!clipboard.watch_add(selection.handle())) {
        selection.close();
        clipboard.mechanism = .none;

        return false;
    }

    return true;
}

fn disconnect(clipboard: *Clipboard) void {
    const descriptor = clipboard.handle();

    if (descriptor >= 0) {
        clipboard.watch_remove(descriptor);
    }

    switch (clipboard.mechanism) {
        .none => {},
        .data_control => |*session| session.close(),
        .x11 => |*selection| selection.close(),
    }

    clipboard.mechanism = .none;
}

fn watch_add(clipboard: *const Clipboard, descriptor: posix.fd_t) bool {
    assert(descriptor >= 0);

    const watch = clipboard.watch orelse return true;

    watch.add(watch.context, descriptor) catch |err| switch (err) {
        error.WatchFailed => return false,
    };

    return true;
}

fn watch_remove(clipboard: *const Clipboard, descriptor: posix.fd_t) void {
    assert(descriptor >= 0);

    const watch = clipboard.watch orelse return;

    watch.remove(watch.context, descriptor);
}

pub fn paste(out: *Device) bool {
    return simulate_key.combination(out, &ctrl, .v);
}

pub fn replace(
    clipboard: *Clipboard,
    out: *Device,
    select_count: u32,
    text: []const u8,
) Error!void {
    assert(select_count > 0);
    assert(text.len > 0);

    try select_left(out, select_count);

    time.sleep_ms(settle_ms);

    try clipboard.offer(&.{ .text = text }, null);

    time.sleep_ms(settle_ms);

    if (!paste(out)) {
        return Error.SendFailed;
    }
}

fn select_left(out: *Device, count: u32) Error!void {
    assert(count > 0);

    if (count > select_count_max) {
        return Error.CountInvalid;
    }

    if (!simulate_key.key_down(out, Keycode.shift_left)) {
        return Error.SendFailed;
    }

    var index: u32 = 0;

    while (index < count) : (index += 1) {
        if (!simulate_key.press(out, .arrow_left)) {
            _ = simulate_key.key_up(out, Keycode.shift_left);

            return Error.SendFailed;
        }
    }

    assert(index == count);

    if (!simulate_key.key_up(out, Keycode.shift_left)) {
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

fn clipboard_create() !*Clipboard {
    const clipboard = try testing.allocator.create(Clipboard);

    clipboard.* = .{};

    return clipboard;
}

test reset {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var tally = Tally{};

    clipboard.store.fill(&.{ .text = "prompt" });
    clipboard.observer = .{ .context = &tally, .invoke = Tally.invoke };
    clipboard.offered = true;

    clipboard.reset();

    try testing.expect(!clipboard.offered);
    try testing.expect(clipboard.observer == null);
    try testing.expect(!clipboard.store.has(.text));
    try testing.expectEqual(@as(u32, 0), tally.lost);
}

test "an offer falls through every unreachable display before it fails" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    const display = try testing.allocator.create(Display);
    defer testing.allocator.destroy(display);

    display.* = .{};
    display.wayland_len = 23;
    display.x11_len = 6;

    @memcpy(display.wayland[0..23], "/nonexistent/wayland-73");
    @memcpy(display.x11[0..6], ":65000");

    clipboard.display = display;

    try testing.expectError(Error.ClipboardUnavailable, clipboard.offer(&.{ .text = "x" }, null));
    try testing.expect(clipboard.mechanism == .none);
    try testing.expect(!clipboard.store.has(.text));
}

test "an offer with no display configured fails and keeps nothing" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var tally = Tally{};

    const observer = Observer{ .context = &tally, .invoke = Tally.invoke };
    const refused = clipboard.offer(&.{ .text = "x" }, observer);

    try testing.expectError(Error.ClipboardUnavailable, refused);
    try testing.expect(!clipboard.offered);
    try testing.expect(clipboard.observer == null);
    try testing.expect(!clipboard.store.has(.text));
}

test "delivery stops at a loss and reports it once" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var tally = Tally{};

    clipboard.store.fill(&.{ .text = "prompt" });
    clipboard.observer = .{ .context = &tally, .invoke = Tally.invoke };
    clipboard.offered = true;

    const events = [_]Event{ .{ .read = .text }, .lost, .{ .read = .text } };

    clipboard.deliver(&events);
    clipboard.deliver(&events);

    try testing.expectEqual(@as(u32, 1), tally.reads);
    try testing.expectEqual(@as(u32, 1), tally.lost);
    try testing.expect(!clipboard.offered);
    try testing.expect(!clipboard.store.has(.text));
}

test "a failed connection reports the offer lost" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var tally = Tally{};

    clipboard.store.fill(&.{ .text = "prompt" });
    clipboard.observer = .{ .context = &tally, .invoke = Tally.invoke };
    clipboard.offered = true;

    clipboard.fail();
    clipboard.fail();

    try testing.expectEqual(@as(u32, 1), tally.lost);
    try testing.expect(!clipboard.offered);
}

test "clipboard editing declines while synthesis is closed" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var out = Device{};

    try testing.expect(!simulate_key.is_open(&out));
    try testing.expect(!paste(&out));
    try testing.expectError(Error.SendFailed, select_left(&out, 1));

    const refused = clipboard.replace(&out, 1, "x");

    try testing.expectError(Error.SendFailed, refused);
}

test "selection refuses a count past its bound" {
    const clipboard = try clipboard_create();
    defer testing.allocator.destroy(clipboard);

    var out = Device{};

    try testing.expectError(Error.CountInvalid, select_left(&out, select_count_max + 1));

    const refused = clipboard.replace(&out, select_count_max + 1, "x");

    try testing.expectError(Error.CountInvalid, refused);
}
