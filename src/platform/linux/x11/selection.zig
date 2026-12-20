const std = @import("std");

const Connection = @import("connection.zig");
const interface = @import("../../interface.zig");
const uri = @import("../uri.zig");
const wire = @import("wire.zig");

const assert = std.debug.assert;
const posix = std.posix;

const Events = interface.ClipboardEvents;
const Store = interface.ClipboardStore;

connection: Connection = .{},
window: u32 = 0,
atoms: Atoms = .{},
time_claimed: u32 = 0,
owned: bool = false,
line: [uri.line_bytes_max]u8 = undefined,

const Selection = @This();

pub const Error = Connection.Error || error{ClaimFailed};

const Atoms = struct {
    clipboard: u32 = 0,
    targets: u32 = 0,
    timestamp: u32 = 0,
    utf8_string: u32 = 0,
    text: u32 = 0,
    text_plain_utf8: u32 = 0,
    uri_list: u32 = 0,
    password_hint: u32 = 0,
    time_property: u32 = 0,
};

const atom_names = [_][]const u8{
    "CLIPBOARD",
    "TARGETS",
    "TIMESTAMP",
    "UTF8_STRING",
    "TEXT",
    "text/plain;charset=utf-8",
    "text/uri-list",
    "x-kde-passwordManagerHint",
    "NIMBLE_CLIPBOARD_TIME",
};

const messages_per_drain_max: u32 = 2048;
const password_hint_value = "secret";
const property_notify_count_max: u32 = 64;
const target_count_max: usize = 9;

comptime {
    assert(atom_names.len == @typeInfo(Atoms).@"struct".field_names.len);
    assert(target_count_max >= 2 + 3 + 1 + 1);
    assert(messages_per_drain_max >= interface.clipboard_event_count_max);
}

pub fn open(selection: *Selection, display: []const u8, authority_path: ?[]const u8) Error!void {
    if (authority_path) |path| assert(path.len > 0);

    assert(display.len > 0);
    assert(!selection.connection.is_open());

    try selection.connection.connect(display, authority_path);
    errdefer selection.close();

    try selection.intern();

    selection.window = selection.connection.allocate_id();

    var request: [wire.create_window_bytes]u8 = undefined;

    const root = selection.connection.setup.root;
    const mask = wire.event_mask_property_change;
    const bytes = wire.create_window(&request, selection.window, root, mask);

    _ = try selection.connection.send(bytes, "");

    selection.owned = false;

    assert(selection.window != 0);
    assert(selection.atoms.clipboard != wire.atom_none);
}

pub fn close(selection: *Selection) void {
    selection.connection.close();

    selection.window = 0;
    selection.owned = false;
    selection.time_claimed = 0;

    assert(!selection.connection.is_open());
}

pub fn handle(selection: *const Selection) posix.fd_t {
    return selection.connection.fd;
}

pub fn claim(selection: *Selection) Error!void {
    assert(selection.connection.is_open());
    assert(selection.window != 0);

    const time = try selection.server_time();

    var owner_request: [wire.set_selection_owner_bytes]u8 = undefined;
    var query_request: [wire.get_selection_owner_bytes]u8 = undefined;

    const clipboard = selection.atoms.clipboard;
    const owner = wire.set_selection_owner(&owner_request, selection.window, clipboard, time);

    _ = try selection.connection.send(owner, "");

    const query = wire.get_selection_owner(&query_request, clipboard);
    const sequence = try selection.connection.send(query, "");
    const reply = try selection.connection.await_reply(sequence);

    if (wire.get_u32(reply, 8) != selection.window) {
        selection.owned = false;

        return error.ClaimFailed;
    }

    selection.time_claimed = time;
    selection.owned = true;

    assert(selection.owned);
}

pub fn drain(selection: *Selection, store: *const Store, events: *Events) Error!void {
    assert(selection.connection.is_open());
    assert(events.count == 0);

    var queued: [wire.message_bytes]u8 = undefined;

    for (0..messages_per_drain_max) |_| {
        if (events.is_full()) return;
        if (!selection.connection.queue_pop(&queued)) break;

        try selection.dispatch(&queued, store, events);
    }

    _ = try selection.connection.fill(0);

    for (0..messages_per_drain_max) |_| {
        if (events.is_full()) return;

        const message = selection.connection.take() orelse return;

        try selection.dispatch(message, store, events);
    }
}

fn dispatch(
    selection: *Selection,
    message: []const u8,
    store: *const Store,
    events: *Events,
) Error!void {
    assert(message.len >= wire.message_bytes);
    assert(!events.is_full());

    switch (wire.code_of(message)) {
        .selection_request => {
            const request = wire.selection_request(message);

            try selection.answer(&request, store, events);
        },
        .selection_clear => {
            const clear = wire.selection_clear(message);

            if (clear.selection != selection.atoms.clipboard) return;
            if (!selection.owned) return;

            selection.owned = false;
            events.push(.lost);
        },
        else => {},
    }
}

fn answer(
    selection: *Selection,
    request: *const wire.SelectionRequest,
    store: *const Store,
    events: *Events,
) Error!void {
    assert(request.requestor != 0);

    const property = if (request.property == wire.atom_none) request.target else request.property;
    const served = try selection.serve(request, property, store, events);

    var buffer: [wire.send_event_bytes]u8 = undefined;

    const answered = if (served) property else wire.atom_none;
    const notify = wire.selection_notify(&buffer, request, answered);

    _ = try selection.connection.send(notify, "");
}

fn serve(
    selection: *Selection,
    request: *const wire.SelectionRequest,
    property: u32,
    store: *const Store,
    events: *Events,
) Error!bool {
    assert(property != wire.atom_none);

    if (!selection.accepts(request)) {
        return false;
    }

    const atoms = &selection.atoms;
    const target = request.target;
    const requestor = request.requestor;

    if (target == atoms.targets) {
        try selection.put_targets(requestor, property, store);

        return true;
    }

    if (target == atoms.timestamp) {
        var time: [4]u8 = undefined;

        std.mem.writeInt(u32, &time, selection.time_claimed, .little);

        try selection.put(requestor, property, wire.atom_integer, 32, &time, .replace);

        return true;
    }

    if (selection.is_text_target(target)) {
        return selection.serve_text(requestor, property, target, store, events);
    }

    if (target == atoms.uri_list) {
        return selection.serve_files(requestor, property, store, events);
    }

    if (target == atoms.password_hint) {
        if (store.history != .excluded) return false;

        try selection.put(requestor, property, target, 8, password_hint_value, .replace);

        return true;
    }

    return false;
}

fn accepts(selection: *const Selection, request: *const wire.SelectionRequest) bool {
    assert(selection.window != 0);

    if (!selection.owned) return false;
    if (request.selection != selection.atoms.clipboard) return false;
    if (request.time == wire.time_current) return true;

    const age = selection.time_claimed -% request.time;

    return age == 0 or age > std.math.maxInt(i32);
}

fn is_text_target(selection: *const Selection, target: u32) bool {
    const atoms = &selection.atoms;

    if (target == atoms.utf8_string) return true;
    if (target == atoms.text_plain_utf8) return true;
    if (target == atoms.text) return true;

    return target == wire.atom_string;
}

fn serve_text(
    selection: *Selection,
    requestor: u32,
    property: u32,
    target: u32,
    store: *const Store,
    events: *Events,
) Error!bool {
    assert(selection.is_text_target(target));

    if (!store.has(.text)) {
        return false;
    }

    const text = store.text();

    if (target == wire.atom_string) {
        if (!is_ascii(text)) return false;
    }

    const kind = if (target == selection.atoms.text) selection.atoms.utf8_string else target;

    try selection.put(requestor, property, kind, 8, text, .replace);

    events.push(.{ .read = .text });

    return true;
}

fn is_ascii(text: []const u8) bool {
    assert(text.len <= interface.clipboard_text_bytes_max);

    for (text) |byte| {
        if (!std.ascii.isAscii(byte)) return false;
    }

    return true;
}

fn serve_files(
    selection: *Selection,
    requestor: u32,
    property: u32,
    store: *const Store,
    events: *Events,
) Error!bool {
    assert(property != wire.atom_none);

    if (!store.has(.files)) {
        return false;
    }

    const kind = selection.atoms.uri_list;

    for (0..store.path_count) |index| {
        const line = uri.file_line(&selection.line, store.path(@intCast(index)));
        const mode: wire.PropertyMode = if (index == 0) .replace else .append;

        try selection.put(requestor, property, kind, 8, line, mode);
    }

    events.push(.{ .read = .files });

    return true;
}

fn put_targets(
    selection: *Selection,
    requestor: u32,
    property: u32,
    store: *const Store,
) Error!void {
    assert(property != wire.atom_none);

    const atoms = &selection.atoms;

    var targets: [target_count_max]u32 = undefined;
    var count: usize = 2;

    targets[0] = atoms.targets;
    targets[1] = atoms.timestamp;

    if (store.has(.text)) {
        targets[count] = atoms.utf8_string;
        targets[count + 1] = atoms.text_plain_utf8;
        targets[count + 2] = atoms.text;
        count += 3;
    }

    if (store.has(.files)) {
        targets[count] = atoms.uri_list;
        count += 1;
    }

    if (store.history == .excluded) {
        targets[count] = atoms.password_hint;
        count += 1;
    }

    assert(count <= target_count_max);

    var bytes: [target_count_max * 4]u8 = undefined;

    for (targets[0..count], 0..) |atom, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], atom, .little);
    }

    try selection.put(requestor, property, wire.atom_atom, 32, bytes[0 .. count * 4], .replace);
}

fn put(
    selection: *Selection,
    requestor: u32,
    property: u32,
    kind: u32,
    format: u8,
    data: []const u8,
    mode: wire.PropertyMode,
) Error!void {
    assert(format == 8 or format == 32);
    assert(data.len % (format / 8) == 0);

    const units_max: usize = selection.connection.setup.request_units_max;
    const chunk_bytes = (units_max * 4 - wire.change_property_header_bytes) / 4 * 4;
    const chunk_count = @max(1, @divCeil(data.len, chunk_bytes));

    assert(chunk_bytes > 0);

    var header: [wire.change_property_header_bytes]u8 = undefined;
    var offset: usize = 0;

    for (0..chunk_count) |index| {
        const size = @min(data.len - offset, chunk_bytes);
        const chunk_mode: wire.PropertyMode = if (index == 0) mode else .append;
        const chunk = data[offset..][0..size];

        const bytes = wire.change_property_header(
            &header,
            chunk_mode,
            requestor,
            property,
            kind,
            format,
            size,
        );

        _ = try selection.connection.send(bytes, chunk);

        offset += size;
    }

    assert(offset == data.len);
}

fn intern(selection: *Selection) Error!void {
    assert(selection.connection.is_open());

    var sequences: [atom_names.len]u16 = undefined;
    var header: [wire.intern_atom_header_bytes]u8 = undefined;

    for (atom_names, 0..) |name, index| {
        const bytes = wire.intern_atom_header(&header, name.len);

        sequences[index] = try selection.connection.send(bytes, name);
    }

    var values: [atom_names.len]u32 = undefined;

    for (sequences, 0..) |sequence, index| {
        const reply = try selection.connection.await_reply(sequence);
        const atom = wire.get_u32(reply, 8);

        if (atom == wire.atom_none) return error.ProtocolError;

        values[index] = atom;
    }

    selection.atoms = .{
        .clipboard = values[0],
        .targets = values[1],
        .timestamp = values[2],
        .utf8_string = values[3],
        .text = values[4],
        .text_plain_utf8 = values[5],
        .uri_list = values[6],
        .password_hint = values[7],
        .time_property = values[8],
    };
}

fn server_time(selection: *Selection) Error!u32 {
    assert(selection.window != 0);

    var header: [wire.change_property_header_bytes]u8 = undefined;

    const window = selection.window;
    const property = selection.atoms.time_property;

    const bytes = wire.change_property_header(
        &header,
        .append,
        window,
        property,
        wire.atom_integer,
        8,
        0,
    );

    _ = try selection.connection.send(bytes, "");

    for (0..property_notify_count_max) |_| {
        const message = try selection.connection.await_event(.property_notify);
        const notify = wire.property_notify(message);

        if (notify.window != window) continue;
        if (notify.atom != property) continue;

        return notify.time;
    }

    return error.Timeout;
}

const testing = std.testing;

test "a request older than the claim is refused and a current one accepted" {
    const selection = try testing.allocator.create(Selection);
    defer testing.allocator.destroy(selection);

    selection.* = .{ .window = 9, .owned = true, .time_claimed = 1000 };
    selection.atoms.clipboard = 300;

    var request = wire.SelectionRequest{
        .time = 999,
        .owner = 9,
        .requestor = 4,
        .selection = 300,
        .target = 1,
        .property = 2,
    };

    try testing.expect(!selection.accepts(&request));

    request.time = 1000;

    try testing.expect(selection.accepts(&request));

    request.time = 5000;

    try testing.expect(selection.accepts(&request));

    request.time = wire.time_current;

    try testing.expect(selection.accepts(&request));

    request.selection = 1;

    try testing.expect(!selection.accepts(&request));

    selection.owned = false;
    request.selection = 300;

    try testing.expect(!selection.accepts(&request));
}

test "the text targets cover the modern and legacy names" {
    const selection = try testing.allocator.create(Selection);
    defer testing.allocator.destroy(selection);

    selection.* = .{};
    selection.atoms = .{ .utf8_string = 40, .text_plain_utf8 = 41, .text = 42, .uri_list = 43 };

    try testing.expect(selection.is_text_target(40));
    try testing.expect(selection.is_text_target(41));
    try testing.expect(selection.is_text_target(42));
    try testing.expect(selection.is_text_target(wire.atom_string));
    try testing.expect(!selection.is_text_target(43));
}
