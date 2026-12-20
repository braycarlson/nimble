const std = @import("std");

const client = @import("client.zig");
const fd = @import("fd.zig");
const interface = @import("../../interface.zig");
const uri = @import("../uri.zig");
const wire = @import("wire.zig");

const assert = std.debug.assert;

const linux = std.os.linux;
const posix = std.posix;

const Events = interface.ClipboardEvents;
const Format = interface.ClipboardFormat;
const SocketPath = []const u8;
const Store = interface.ClipboardStore;

pub const Error = error{
    Unsupported,
    NoSeat,
    TransferFailed,
} || client.Error;

pub const Session = struct {
    connection: client.Connection = .{},
    manager: u32 = 0,
    seat: u32 = 0,
    device: u32 = 0,
    source: u32 = 0,
    sources_recent: [source_recent_max]u32 = @splat(0),
    sources_recent_next: u8 = 0,
    input: [input_bytes_max]u8 = undefined,
    input_end: u32 = 0,
    descriptors: [fd.descriptor_count_max]posix.fd_t = @splat(-1),
    descriptor_head: u8 = 0,
    descriptor_count: u8 = 0,
    line: [uri.line_bytes_max]u8 = undefined,

    pub fn is_open(session: *const Session) bool {
        return session.connection.is_open();
    }

    pub fn handle(session: *const Session) posix.fd_t {
        return session.connection.fd;
    }

    pub fn close(session: *Session) void {
        for (0..session.descriptor_count) |_| {
            fd.close(session.descriptor_pop());
        }

        session.connection.close();

        session.manager = 0;
        session.device = 0;
        session.source = 0;
        session.input_end = 0;
        session.sources_recent = @splat(0);

        assert(session.descriptor_count == 0);
        assert(!session.is_open());
    }

    pub fn claim(session: *Session, store: *const Store) Error!void {
        assert(session.is_open());
        assert(session.device >= 2);

        const source = session.connection.allocate_id();

        try session.request_object(session.manager, opcode_manager_create_source, source);

        if (store.has(.text)) {
            for (mime_text) |mime| try session.offer(source, mime);
        }

        if (store.has(.files)) try session.offer(source, mime_uri_list);
        if (store.history == .excluded) try session.offer(source, mime_password_hint);

        try session.request_object(session.device, opcode_device_set_selection, source);

        if (session.source != 0) {
            try session.request_empty(session.source, opcode_source_destroy);

            session.remember(session.source);
        }

        session.source = source;

        assert(session.source >= 2);
    }

    pub fn drain(session: *Session, store: *const Store, events: *Events) Error!void {
        assert(session.is_open());
        assert(events.count == 0);

        try session.receive();

        var offset: u32 = 0;

        for (0..message_count_max) |_| {
            if (events.is_full()) break;

            const available = session.input_end - offset;

            if (available < wire.header_bytes) break;

            var reader = wire.Reader{ .bytes = session.input[offset..session.input_end] };

            const header = reader.read_header() catch return Error.ProtocolError;

            if (header.size > available) break;

            const body = session.input[offset + wire.header_bytes .. offset + header.size];

            try session.dispatch(header, body, store, events);

            offset += header.size;
        }

        session.consume(offset);
    }

    fn dispatch(
        session: *Session,
        header: wire.Header,
        body: []const u8,
        store: *const Store,
        events: *Events,
    ) Error!void {
        assert(header.size >= wire.header_bytes);
        assert(body.len == header.size - wire.header_bytes);

        if (header.object == client.object_display) {
            if (header.opcode == client.event_display_error) return Error.ProtocolError;

            return;
        }

        if (header.object == session.device) {
            if (header.opcode == event_device_finished) return Error.ProtocolError;
            if (header.opcode != event_device_data_offer) return;

            var reader = wire.Reader{ .bytes = body };

            const offer_id = reader.read_u32() catch return Error.ProtocolError;

            return session.request_empty(offer_id, opcode_offer_destroy);
        }

        if (header.object == session.source) {
            return session.dispatch_source(header.opcode, body, store, events);
        }

        if (session.is_recent(header.object)) {
            if (header.opcode == event_source_send) fd.close(session.descriptor_pop());
        }
    }

    fn dispatch_source(
        session: *Session,
        opcode: u16,
        body: []const u8,
        store: *const Store,
        events: *Events,
    ) Error!void {
        if (opcode > event_source_cancelled) return;

        assert(session.source >= 2);
        assert(body.len < input_bytes_max);

        if (opcode == event_source_cancelled) {
            try session.request_empty(session.source, opcode_source_destroy);

            session.remember(session.source);
            session.source = 0;
            events.push(.lost);

            return;
        }

        if (opcode != event_source_send) {
            return;
        }

        var reader = wire.Reader{ .bytes = body };

        const mime = reader.read_string() catch return Error.ProtocolError;
        const descriptor = session.descriptor_pop();

        defer fd.close(descriptor);

        if (descriptor < 0) {
            return Error.ProtocolError;
        }

        const format = session.serve(descriptor, mime, store) orelse return;

        events.push(.{ .read = format });
    }

    fn serve(
        session: *Session,
        descriptor: posix.fd_t,
        mime: []const u8,
        store: *const Store,
    ) ?Format {
        assert(descriptor >= 0);
        assert(mime.len < input_bytes_max);

        if (is_text_mime(mime)) {
            if (!store.has(.text)) return null;

            _ = write_quietly(descriptor, store.text());

            return .text;
        }

        if (std.mem.eql(u8, mime, mime_uri_list)) {
            if (!store.has(.files)) return null;

            for (0..store.path_count) |index| {
                const line = uri.file_line(&session.line, store.path(@intCast(index)));

                if (!write_quietly(descriptor, line)) break;
            }

            return .files;
        }

        if (std.mem.eql(u8, mime, mime_password_hint)) {
            if (store.history == .excluded) _ = write_quietly(descriptor, password_hint_value);
        }

        return null;
    }

    fn receive(session: *Session) Error!void {
        assert(session.input_end <= input_bytes_max);

        const free = session.input[session.input_end..];

        if (free.len == 0) {
            return Error.ProtocolError;
        }

        var received_descriptors: [fd.descriptor_count_max]posix.fd_t = @splat(-1);

        const socket = session.connection.fd;

        const received = fd.receive(socket, free, &received_descriptors) catch |err| {
            return switch (err) {
                error.WouldBlock => {},
                else => Error.ProtocolError,
            };
        };

        if (received.bytes == 0) {
            return Error.ProtocolError;
        }

        session.input_end += @intCast(received.bytes);

        for (received_descriptors[0..received.descriptor_count]) |descriptor| {
            session.descriptor_push(descriptor);
        }

        assert(session.input_end <= input_bytes_max);
    }

    fn consume(session: *Session, offset: u32) void {
        assert(offset <= session.input_end);

        const remaining = session.input_end - offset;

        if (offset > 0) {
            const source = session.input[offset..session.input_end];

            std.mem.copyForwards(u8, session.input[0..remaining], source);
        }

        session.input_end = remaining;

        assert(session.input_end <= input_bytes_max);
    }

    fn descriptor_push(session: *Session, descriptor: posix.fd_t) void {
        assert(descriptor >= 0);

        if (session.descriptor_count == fd.descriptor_count_max) {
            fd.close(descriptor);

            return;
        }

        const slot = (session.descriptor_head + session.descriptor_count) % fd.descriptor_count_max;

        session.descriptors[slot] = descriptor;
        session.descriptor_count += 1;

        assert(session.descriptor_count <= fd.descriptor_count_max);
    }

    fn descriptor_pop(session: *Session) posix.fd_t {
        if (session.descriptor_count == 0) {
            return -1;
        }

        const descriptor = session.descriptors[session.descriptor_head];

        session.descriptors[session.descriptor_head] = -1;
        session.descriptor_head = (session.descriptor_head + 1) % fd.descriptor_count_max;
        session.descriptor_count -= 1;

        return descriptor;
    }

    fn remember(session: *Session, source: u32) void {
        assert(source >= 2);

        session.sources_recent[session.sources_recent_next] = source;
        session.sources_recent_next = (session.sources_recent_next + 1) % source_recent_max;

        assert(session.sources_recent_next < source_recent_max);
    }

    fn is_recent(session: *const Session, object: u32) bool {
        if (object < 2) return false;

        return std.mem.findScalar(u32, &session.sources_recent, object) != null;
    }

    fn offer(session: *Session, source: u32, mime: []const u8) Error!void {
        assert(source >= 2);
        assert(mime.len > 0);

        var writer = wire.Writer{};

        writer.begin(source);
        writer.put_string(mime) catch return Error.TransferFailed;
        writer.seal(opcode_source_offer);

        try session.connection.send_raw(writer.finish());
    }

    fn request_empty(session: *Session, object: u32, opcode: u16) Error!void {
        assert(object >= 2);
        assert(opcode <= opcode_manager_get_device);

        var writer = wire.Writer{};

        writer.begin(object);
        writer.seal(opcode);

        try session.connection.send_raw(writer.finish());
    }

    fn request_object(session: *Session, object: u32, opcode: u16, argument: u32) Error!void {
        assert(object >= 2);
        assert(opcode <= opcode_manager_get_device);
        assert(argument >= 2);

        var writer = wire.Writer{};

        writer.begin(object);
        writer.put_u32(argument);
        writer.seal(opcode);

        try session.connection.send_raw(writer.finish());
    }
};

pub const interface_ext = "ext_data_control_manager_v1";
pub const interface_seat = "wl_seat";
pub const interface_wlr = "zwlr_data_control_manager_v1";

const event_device_data_offer: u16 = 0;
const event_device_finished: u16 = 2;
const event_source_cancelled: u16 = 1;
const event_source_send: u16 = 0;
const input_bytes_max: u32 = 16 * 1024;
const message_count_max: u32 = 1024;
const mime_password_hint = "x-kde-passwordManagerHint";
const mime_text = [_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING" };
const mime_uri_list = "text/uri-list";
const opcode_device_set_selection: u16 = 0;
const opcode_manager_create_source: u16 = 0;
const opcode_manager_get_device: u16 = 1;
const opcode_offer_destroy: u16 = 1;
const opcode_source_destroy: u16 = 1;
const opcode_source_offer: u16 = 0;
const password_hint_value = "secret";
const source_recent_max: u8 = 8;
const version_manager: u32 = 1;
const version_seat: u32 = 1;
const write_attempt_max: u32 = 100;
const write_wait_ms: i32 = 20;

comptime {
    assert(input_bytes_max >= 4096);
    assert(message_count_max >= interface.clipboard_event_count_max);
    assert(source_recent_max > 0);
    assert(write_attempt_max * write_wait_ms <= 2000);
}

pub fn open(session: *Session, path: SocketPath) Error!void {
    assert(!session.is_open());

    session.connection = try client.connect(path);
    errdefer session.close();

    try session.connection.get_registry();
    try session.connection.roundtrip();

    const manager_global = session.connection.find(interface_ext) orelse
        session.connection.find(interface_wlr) orelse return Error.Unsupported;

    const seat_global = session.connection.find(interface_seat) orelse return Error.NoSeat;

    session.manager = try session.connection.bind(manager_global, version_manager);
    session.seat = try session.connection.bind(seat_global, version_seat);
    session.device = session.connection.allocate_id();

    var writer = wire.Writer{};

    writer.begin(session.manager);
    writer.put_u32(session.device);
    writer.put_u32(session.seat);
    writer.seal(opcode_manager_get_device);

    try session.connection.send_raw(writer.finish());

    assert(session.device >= 2);
}

fn is_text_mime(mime: []const u8) bool {
    assert(mime.len < input_bytes_max);

    for (mime_text) |text| {
        if (std.mem.eql(u8, mime, text)) return true;
    }

    return false;
}

fn write_quietly(descriptor: posix.fd_t, bytes: []const u8) bool {
    assert(descriptor >= 0);
    assert(bytes.len > 0);

    var blocked = linux.sigemptyset();
    var previous = linux.sigemptyset();

    linux.sigaddset(&blocked, .PIPE);

    _ = linux.sigprocmask(linux.SIG.BLOCK, &blocked, &previous);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &previous, null);

    const flags = linux.fcntl(descriptor, linux.F.GETFL, 0);
    const nonblock: usize = @backingInt(linux.O{ .NONBLOCK = true });

    if (linux.errno(flags) == .SUCCESS) {
        _ = linux.fcntl(descriptor, linux.F.SETFL, flags | nonblock);
    }

    const complete = write_bounded(descriptor, bytes);

    if (!complete) {
        consume_pending_pipe(&blocked);
    }

    return complete;
}

fn write_bounded(descriptor: posix.fd_t, bytes: []const u8) bool {
    assert(descriptor >= 0);
    assert(bytes.len > 0);

    var offset: usize = 0;

    for (0..write_attempt_max) |_| {
        if (offset == bytes.len) return true;

        const remaining = bytes[offset..];
        const written = linux.write(descriptor, remaining.ptr, remaining.len);

        switch (linux.errno(written)) {
            .SUCCESS => offset += written,
            .INTR => {},
            .AGAIN => wait_writable(descriptor),
            else => return false,
        }
    }

    return offset == bytes.len;
}

fn wait_writable(descriptor: posix.fd_t) void {
    assert(descriptor >= 0);

    var descriptors = [1]linux.pollfd{
        .{ .fd = descriptor, .events = linux.POLL.OUT, .revents = 0 },
    };

    _ = linux.poll(&descriptors, 1, write_wait_ms);
}

fn consume_pending_pipe(blocked: *const linux.sigset_t) void {
    var immediately = linux.timespec{ .sec = 0, .nsec = 0 };

    _ = linux.syscall4(
        .rt_sigtimedwait,
        @intFromPtr(blocked),
        0,
        @intFromPtr(&immediately),
        linux.NSIG / 8,
    );
}

const testing = std.testing;

test "a closed session reports itself closed" {
    var session = Session{};

    try testing.expect(!session.is_open());

    session.close();

    try testing.expectEqual(@as(u32, 0), session.manager);
}

test "opening against an empty path fails before any protocol work" {
    var session = Session{};

    try testing.expectError(client.Error.NoDisplay, open(&session, ""));
}

test "the text mimes cover the names Wayland clients ask for" {
    try testing.expect(is_text_mime("text/plain;charset=utf-8"));
    try testing.expect(is_text_mime("text/plain"));
    try testing.expect(is_text_mime("UTF8_STRING"));
    try testing.expect(!is_text_mime("text/uri-list"));
    try testing.expect(!is_text_mime("text/html"));
}

test "descriptors leave the queue in the order they arrived" {
    const session = try testing.allocator.create(Session);
    defer testing.allocator.destroy(session);

    session.* = .{};

    var read_end: posix.fd_t = -1;
    var write_end: posix.fd_t = -1;

    try fd.make_pipe(&read_end, &write_end);

    session.descriptor_push(read_end);
    session.descriptor_push(write_end);

    try testing.expectEqual(read_end, session.descriptor_pop());
    try testing.expectEqual(write_end, session.descriptor_pop());
    try testing.expectEqual(@as(posix.fd_t, -1), session.descriptor_pop());

    fd.close(read_end);
    fd.close(write_end);
}

test "a write to a pipe whose reader is gone fails without killing the process" {
    var read_end: posix.fd_t = -1;
    var write_end: posix.fd_t = -1;

    try fd.make_pipe(&read_end, &write_end);
    defer fd.close(write_end);

    fd.close(read_end);

    try testing.expect(!write_quietly(write_end, "nimble"));
}

test "a write that fits the pipe arrives whole" {
    var read_end: posix.fd_t = -1;
    var write_end: posix.fd_t = -1;

    try fd.make_pipe(&read_end, &write_end);
    defer fd.close(read_end);
    defer fd.close(write_end);

    try testing.expect(write_quietly(write_end, "clipboard"));

    var buffer: [16]u8 = undefined;

    const size = try posix.read(read_end, &buffer);

    try testing.expectEqualStrings("clipboard", buffer[0..size]);
}

test "a source remembered after replacement is still recognised" {
    const session = try testing.allocator.create(Session);
    defer testing.allocator.destroy(session);

    session.* = .{};

    try testing.expect(!session.is_recent(5));

    for (0..source_recent_max + 1) |index| {
        session.remember(@intCast(5 + index));
    }

    try testing.expect(!session.is_recent(5));
    try testing.expect(session.is_recent(6));
    try testing.expect(session.is_recent(5 + source_recent_max));
}
