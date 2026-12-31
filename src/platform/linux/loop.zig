const std = @import("std");

const Absolute = @import("device.zig").Absolute;
const Clipboard = @import("clipboard.zig");
const Copy = @import("copy.zig");
const Device = @import("device.zig").Device;
const Pointer = @import("device.zig").Pointer;
const evdev = @import("evdev.zig");
const frame_module = @import("frame.zig");
const Hotplug = @import("hotplug.zig");
const key_event = @import("../../event.zig").key;
const Keyboard = @import("keyboard.zig");
const mapping = @import("keycode.zig");
const Monitor = @import("monitor.zig");
const Mouse = @import("mouse.zig");
const mouse_event = @import("../../event.zig").mouse;
const position_module = @import("../../position.zig");
const Rescue = @import("rescue.zig");
const response_module = @import("../../response.zig");
const Runtime = @import("runtime.zig");
const time = @import("time.zig");
const Timer = @import("timer.zig");

const assert = std.debug.assert;
const linux = std.os.linux;
const log = std.log.scoped(.nimble);
const posix = std.posix;

const Axes = frame_module.Axes;
const Key = key_event.Key;
const Keycode = @import("../../keycode.zig").Keycode;
const MouseEvent = mouse_event.MouseEvent;
const MouseButton = MouseEvent.Button;
const Position = position_module.Position;
const Stamp = MouseEvent.Stamp;

frame: Frame = .{},
stopped: bool = false,
peers: Peers,

const Loop = @This();

pub const Peers = struct {
    clipboard: *Clipboard,
    hotplug: *Hotplug,
    keyboard: *Keyboard,
    monitor: *Monitor,
    mouse: *Mouse,
    rescue: *Rescue,
    runtime: *Runtime,
    timer: *Timer,
};

const event_batch_max: u16 = 64;
const frame_event_max: u16 = 64;
const wake_event_max: u16 = 16;
const drain_reads_max: u16 = 64;
const poll_timeout_ms_default: u32 = 10;
const interrupt_retry_max: u8 = 8;

const PointerFrame = struct {
    motion: ?MouseEvent.Motion = null,
    wheel: ?MouseEvent.Wheel = null,
    position: ?Position = null,

    fn is_valid(pointer: *const PointerFrame) bool {
        const motion = pointer.motion orelse return true;

        return std.meta.eql(motion.position, pointer.position);
    }
};

const PointerTag = std.meta.Tag(Pointer);

const Frame = struct {
    events: [frame_event_max]evdev.Event = undefined,
    keep: [frame_event_max]bool = @splat(true),
    count: u16 = 0,
    source: ?*Device = null,
    virtual: bool = false,
    resyncing: bool = false,
    dropped: bool = false,

    fn is_valid(frame: *const Frame) bool {
        if (frame.resyncing) {
            if (frame.count != 0) return false;
        }

        return frame.count <= frame_event_max;
    }
};

comptime {
    assert(event_batch_max > 0);
    assert(frame_event_max > 0);
    assert(wake_event_max > 0);
    assert(drain_reads_max > 0);
    assert(poll_timeout_ms_default > 0);
    assert(interrupt_retry_max > 0);
}

pub fn run(loop: *Loop) void {
    assert(loop.peers.runtime.is_open());

    loop.stopped = false;

    assert(true);

    while (loop.poll(poll_timeout_ms_default)) {
        assert(loop.peers.runtime.is_open());
    }

    assert(loop.stopped or !loop.peers.runtime.is_open());
}

pub fn stop(loop: *Loop) void {
    loop.stopped = true;

    assert(loop.stopped);
}

pub fn poll(loop: *Loop, timeout_ms: u32) bool {
    assert(timeout_ms <= std.math.maxInt(i32));

    const session = &loop.peers.runtime.session;

    if (loop.stopped) return false;
    if (!session.opened) return false;

    assert(session.epoll >= 0);

    loop.peers.runtime.suspend_if_requested();
    loop.peers.runtime.regrab_if_requested();
    loop.peers.runtime.reselect_if_due();

    var wakes: [wake_event_max]linux.epoll_event = undefined;
    var attempt: u8 = 0;
    var ready: usize = 0;

    while (attempt < interrupt_retry_max) : (attempt += 1) {
        const count = linux.epoll_wait(session.epoll, &wakes, wake_event_max, @intCast(timeout_ms));
        const errno = linux.errno(count);

        if (errno == .SUCCESS) {
            ready = @intCast(count);

            break;
        }

        if (errno != .INTR) {
            loop.peers.runtime.release_grab();
            loop.stop();

            return false;
        }
    }

    assert(attempt <= interrupt_retry_max);

    if (attempt == interrupt_retry_max) {
        return !loop.stopped;
    }

    assert(ready <= wake_event_max);

    var index: usize = 0;

    while (index < ready) : (index += 1) {
        loop.drain(wakes[index].data.fd);
    }

    assert(index == ready);

    loop.rescue_local(time.now_ms());
    loop.rescue_shared();

    return !loop.stopped;
}

fn rescue_local(loop: *Loop, now_ms: i64) void {
    assert(now_ms >= 0);

    if (!loop.rescues()) {
        return;
    }

    if (!loop.peers.rescue.poll(now_ms)) {
        return;
    }

    log.info("rescue: chord held, releasing and signalling siblings", .{});

    loop.peers.rescue.share_signal(now_ms);

    loop.peers.runtime.release_grab();
    loop.peers.runtime.schedule_regrab();
}

pub fn rescues(loop: *const Loop) bool {
    const session = &loop.peers.runtime.session;
    return session.options.rescue and session.grabs();
}

fn rescue_shared(loop: *Loop) void {
    const session = &loop.peers.runtime.session;

    if (!session.options.rescue) {
        return;
    }

    if (!loop.peers.rescue.share_tripped()) {
        return;
    }

    log.info("rescue: sibling signalled, releasing", .{});

    loop.peers.runtime.release_grab();
    loop.peers.runtime.schedule_regrab();
}

fn drain(loop: *Loop, fd: posix.fd_t) void {
    assert(fd >= 0);

    if (fd == loop.peers.timer.handle()) {
        _ = loop.peers.timer.drain();

        return;
    }

    if (fd == loop.peers.hotplug.handle()) {
        if (loop.peers.hotplug.drain()) {
            loop.peers.runtime.refresh();
        }

        return;
    }

    if (fd == loop.peers.clipboard.handle()) {
        loop.peers.clipboard.drain();

        return;
    }

    const inputs = &loop.peers.runtime.session.inputs;

    if (inputs.find_copy(fd)) |source| {
        if (!source.copy.drain_lights(source.fd)) {
            log.warn("drain: copy of {s} failed, refreshing", .{source.name()});

            loop.peers.runtime.refresh();
        }

        return;
    }

    const source = inputs.find(fd) orelse {
        loop.peers.runtime.unwatch(fd);

        return;
    };

    if (!loop.drain_device(source)) {
        log.warn("drain: source {s} is dead, refreshing", .{source.name()});

        loop.peers.runtime.refresh();
    }
}

fn drain_device(loop: *Loop, source: *Device) bool {
    assert(source.is_open());
    assert(!loop.frame.resyncing);
    assert(!loop.frame.dropped);

    loop.frame.virtual = is_synthetic(source);
    loop.frame.source = source;

    var reads: u16 = 0;
    var alive = true;

    while (reads < drain_reads_max) : (reads += 1) {
        var batch: [event_batch_max]evdev.Event = undefined;

        const count = evdev.read_events(source.fd, &batch) catch {
            alive = false;

            break;
        };

        assert(count <= event_batch_max);

        if (count == 0) {
            break;
        }

        var index: usize = 0;

        while (index < count) : (index += 1) {
            loop.push(&batch[index]);
        }

        assert(index == count);
    }

    assert(reads <= drain_reads_max);

    loop.flush();

    if (loop.frame.dropped) {
        log.warn("drain: kernel dropped events on {s}, resyncing", .{source.name()});

        source.resync();
    }

    loop.frame.resyncing = false;
    loop.frame.dropped = false;

    assert(!loop.frame.resyncing);
    assert(!loop.frame.dropped);

    loop.frame.source = null;

    return alive;
}

fn push(loop: *Loop, raw: *const evdev.Event) void {
    assert(loop.frame.is_valid());

    if (raw.type == evdev.EV_SYN) {
        if (raw.code == evdev.SYN_DROPPED) {
            loop.push_dropped();

            return;
        }

        if (raw.code == evdev.SYN_REPORT) {
            loop.push_report();

            return;
        }
    }

    if (loop.frame.resyncing) {
        return;
    }

    if (loop.frame.count == frame_event_max) {
        loop.flush();
    }

    assert(loop.frame.count < frame_event_max);

    loop.frame.events[loop.frame.count] = raw.*;
    loop.frame.keep[loop.frame.count] = true;
    loop.frame.count += 1;
}

fn push_dropped(loop: *Loop) void {
    assert(loop.frame.is_valid());

    loop.frame.count = 0;
    loop.frame.resyncing = true;
    loop.frame.dropped = true;

    assert(loop.frame.count == 0);
    assert(loop.frame.resyncing);
    assert(loop.frame.is_valid());
}

fn push_report(loop: *Loop) void {
    assert(loop.frame.is_valid());

    if (!loop.frame.resyncing) {
        loop.flush();

        return;
    }

    loop.frame.count = 0;
    loop.frame.resyncing = false;

    assert(!loop.frame.resyncing);
    assert(loop.frame.is_valid());
}

fn flush(loop: *Loop) void {
    assert(loop.frame.is_valid());

    const count = loop.frame.count;

    if (count == 0) {
        return;
    }

    loop.frame.count = 0;

    const stamp = Stamp{ .injected = loop.frame.virtual, .time_ms = time.now_ms() };
    const pointer = loop.track_pointer(count);

    var axes = Axes{};
    var index: u16 = 0;

    while (index < count) : (index += 1) {
        const raw = &loop.frame.events[index];

        if (raw.type == evdev.EV_KEY) {
            if (loop.frame.source) |source| source.track_held(raw);

            loop.frame.keep[index] = !loop.dispatch_key(raw, &pointer, stamp);

            continue;
        }

        axes.add(raw);
    }

    assert(index == count);

    const motion = if (pointer.motion) |event|
        MouseEvent.from_motion(event, stamp)
    else
        axes.motion_event(stamp);

    const wheel = if (pointer.wheel) |event|
        MouseEvent.from_wheel(event, stamp)
    else
        axes.wheel_event(stamp);

    const block_motion = loop.blocks(motion);
    const block_wheel = loop.blocks(wheel);

    loop.mark_pointer_axes(count, block_motion, block_wheel);
    loop.refeed(count, block_motion or block_wheel);
}

fn track_pointer(loop: *Loop, count: u16) PointerFrame {
    assert(count <= frame_event_max);

    const source = loop.frame.source orelse return .{};
    const events = loop.frame.events[0..count];

    switch (source.pointer) {
        .relative => return .{},
        .absolute, .touchscreen, .pen => |*absolute| {
            const tracked = track_absolute(absolute, events);
            const position = loop.place(absolute);

            if (!tracked) return .{ .position = position };
            return .{ .motion = .{ .position = position }, .position = position };
        },
        .touchpad => |*touchpad| {
            for (events) |*raw| touchpad.track(raw);

            return switch (touchpad.report()) {
                .none => .{},
                .motion => |motion| .{
                    .motion = .{ .delta_x = motion.delta_x, .delta_y = motion.delta_y },
                },
                .wheel => |wheel| .{
                    .wheel = .{
                        .steps_vertical = wheel.steps_vertical,
                        .steps_horizontal = wheel.steps_horizontal,
                    },
                },
            };
        },
    }
}

fn track_absolute(absolute: *Absolute, events: []const evdev.Event) bool {
    assert(absolute.x.is_valid());
    assert(events.len <= frame_event_max);

    var tracked = false;

    for (events) |*raw| {
        if (raw.type != evdev.EV_ABS) continue;
        if (absolute.track(raw)) tracked = true;
    }

    return tracked;
}

fn place(loop: *Loop, absolute: *const Absolute) ?Position {
    assert(absolute.x.is_valid());
    assert(absolute.y.is_valid());

    const extent = loop.peers.monitor.extent() orelse return null;

    const position = Position{
        .x = frame_module.position_of(&absolute.x, extent.left, extent.right),
        .y = frame_module.position_of(&absolute.y, extent.top, extent.bottom),
    };

    assert(position.x >= extent.left);
    assert(position.y >= extent.top);

    loop.peers.monitor.set_cursor_position(position);

    return position;
}

fn blocks(loop: *Loop, event: ?MouseEvent) bool {
    if (event) |value| assert(value.is_valid());

    const value = event orelse return false;
    return loop.feed(value);
}

fn mark_pointer_axes(loop: *Loop, count: u16, block_motion: bool, block_wheel: bool) void {
    assert(count <= frame_event_max);

    var index: u16 = 0;

    while (index < count) : (index += 1) {
        const raw = &loop.frame.events[index];

        if (raw.type == evdev.EV_ABS) {
            loop.frame.keep[index] = !block_motion;

            continue;
        }

        if (raw.type != evdev.EV_REL) {
            continue;
        }

        if (Axes.is_motion_axis(raw.code)) {
            loop.frame.keep[index] = !block_motion;
        }

        if (Axes.is_wheel_axis(raw.code)) {
            loop.frame.keep[index] = !block_wheel;
        }
    }

    assert(index == count);
}

fn dispatch_key(
    loop: *Loop,
    raw: *const evdev.Event,
    pointer: *const PointerFrame,
    stamp: Stamp,
) bool {
    assert(raw.type == evdev.EV_KEY);
    assert(pointer.is_valid());
    assert(stamp.is_valid());

    const tag: PointerTag = if (loop.frame.source) |source| source.pointer else .relative;

    if (button_of(raw.code, tag)) |button| {
        return loop.dispatch_button(button, raw, pointer, stamp);
    }

    const mouse_button = raw.code >= evdev.BTN_MOUSE and raw.code < evdev.BTN_JOYSTICK;
    const digitizer_tool = raw.code >= evdev.BTN_DIGI and raw.code < evdev.BTN_WHEEL;

    if (mouse_button) {
        return loop.feed(.{ .kind = .other, .injected = stamp.injected, .time_ms = stamp.time_ms });
    }

    if (digitizer_tool) {
        return false;
    }

    const code = key_of(raw.code);
    const down = raw.value != evdev.value_up;

    if (loop.rescues()) {
        _ = loop.peers.rescue.observe(code, down, time.now_ms());
    }

    const key = Key{
        .value = code,
        .down = down,
        .injected = stamp.injected,
        .time_ms = stamp.time_ms,
    };

    const response = loop.peers.keyboard.feed(&key);

    assert(response.is_valid());

    return response.should_block();
}

fn dispatch_button(
    loop: *Loop,
    button: MouseButton,
    raw: *const evdev.Event,
    pointer: *const PointerFrame,
    stamp: Stamp,
) bool {
    assert(raw.type == evdev.EV_KEY);
    assert(pointer.is_valid());
    assert(stamp.is_valid());

    const event = MouseEvent.ButtonEvent{
        .button = button,
        .down = raw.value != evdev.value_up,
        .position = pointer.position,
    };

    return loop.feed(MouseEvent.from_button(event, stamp));
}

fn feed(loop: *Loop, event: MouseEvent) bool {
    assert(event.is_valid());

    const response = loop.peers.mouse.feed(&event);

    assert(response.is_valid());

    return response.should_block();
}

pub fn button_of(code: u16, pointer: PointerTag) ?MouseButton {
    const stylus = pointer == .pen;
    const direct = stylus or pointer == .touchscreen;

    return switch (code) {
        evdev.BTN_LEFT => .left,
        evdev.BTN_RIGHT => .right,
        evdev.BTN_MIDDLE => .middle,
        evdev.BTN_SIDE, evdev.BTN_BACK => .x1,
        evdev.BTN_EXTRA, evdev.BTN_FORWARD => .x2,
        evdev.BTN_TOUCH => if (direct) .left else null,
        evdev.BTN_STYLUS => if (stylus) .right else null,
        evdev.BTN_STYLUS2 => if (stylus) .middle else null,
        else => null,
    };
}

pub fn key_of(code: u16) Keycode {
    assert(code <= evdev.KEY_MAX);

    if (code > std.math.maxInt(u8)) return .unidentified;
    return mapping.from_native(@intCast(code)) orelse .unidentified;
}

fn refeed(loop: *Loop, count: u16, blocked_pointer: bool) void {
    assert(count <= frame_event_max);

    const session = &loop.peers.runtime.session;

    if (session.options.mode == .observe) {
        return;
    }

    const source = loop.frame.source orelse return;

    if (!source.copy.is_attached()) {
        return;
    }

    const events = loop.frame.events[0..count];
    const keeps = loop.frame.keep[0..count];

    switch (source.copy.mode) {
        .event => source.copy.forward(events, keeps),
        .frame => {
            const blocked_key = std.mem.findScalar(bool, keeps, false) != null;

            const verdict = Copy.Verdict{
                .blocked = blocked_pointer or blocked_key,
                .idle = source.is_idle(),
            };

            source.copy.relay(source.fd, events, verdict);
        },
    }
}

fn is_synthetic(source: *const Device) bool {
    assert(source.origin != .own);

    return source.virtual and source.origin == .direct;
}

const testing = std.testing;

const Harness = struct {
    clipboard: Clipboard = .{},
    hotplug: Hotplug = .{},
    keyboard: Keyboard = .{},
    monitor: Monitor = .{},
    mouse: Mouse = .{},
    rescue: Rescue = .{},
    runtime: Runtime = .{ .peers = undefined },
    timer: Timer = .{},
    loop: Loop = .{ .peers = undefined },

    fn wire(harness: *Harness) *Loop {
        harness.loop = .{
            .peers = .{
                .clipboard = &harness.clipboard,
                .hotplug = &harness.hotplug,
                .keyboard = &harness.keyboard,
                .monitor = &harness.monitor,
                .mouse = &harness.mouse,
                .rescue = &harness.rescue,
                .runtime = &harness.runtime,
                .timer = &harness.timer,
            },
        };

        assert(!harness.runtime.is_open());

        return &harness.loop;
    }
};

fn relative(code: u16, value: i32) evdev.Event {
    assert(code <= evdev.REL_MAX);
    assert(value != 0);

    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_REL,
        .code = code,
        .value = value,
    };
}

test "polling a closed runtime is inert and reports the loop unrunnable" {
    var harness = Harness{};

    const loop = harness.wire();

    try testing.expect(!harness.runtime.is_open());
    try testing.expect(!loop.poll(0));
}

test "stop makes the loop unrunnable" {
    var harness = Harness{};

    const loop = harness.wire();

    loop.stop();

    try testing.expect(!loop.poll(0));
}

test "the rescue runs only when it is requested and the devices are grabbed" {
    var harness = Harness{};

    const loop = harness.wire();
    const session = &harness.runtime.session;

    session.opened = true;
    session.options = .{ .mode = .grab, .rescue = true };

    try testing.expect(loop.rescues());

    session.options = .{ .mode = .grab, .rescue = false };

    try testing.expect(!loop.rescues());

    session.options = .{ .mode = .observe, .rescue = true };

    try testing.expect(!loop.rescues());

    session.opened = false;
    session.options = .{ .mode = .grab, .rescue = true };

    try testing.expect(!loop.rescues());
}

test "button codes map onto neutral buttons" {
    try testing.expectEqual(MouseButton.left, button_of(evdev.BTN_LEFT, .relative).?);
    try testing.expectEqual(MouseButton.right, button_of(evdev.BTN_RIGHT, .relative).?);
    try testing.expectEqual(MouseButton.middle, button_of(evdev.BTN_MIDDLE, .relative).?);
    try testing.expectEqual(MouseButton.x1, button_of(evdev.BTN_SIDE, .relative).?);
    try testing.expectEqual(MouseButton.x2, button_of(evdev.BTN_EXTRA, .relative).?);
    try testing.expect(button_of(30, .relative) == null);
    try testing.expect(button_of(0x999, .relative) == null);
}

test "back and forward buttons fold onto the side buttons, a tip onto the left button" {
    try testing.expectEqual(MouseButton.x1, button_of(evdev.BTN_BACK, .relative).?);
    try testing.expectEqual(MouseButton.x2, button_of(evdev.BTN_FORWARD, .relative).?);
    try testing.expectEqual(MouseButton.left, button_of(evdev.BTN_TOUCH, .touchscreen).?);
    try testing.expectEqual(MouseButton.left, button_of(evdev.BTN_TOUCH, .pen).?);
    try testing.expectEqual(MouseButton.right, button_of(evdev.BTN_STYLUS, .pen).?);
    try testing.expectEqual(MouseButton.middle, button_of(evdev.BTN_STYLUS2, .pen).?);
    try testing.expect(button_of(evdev.BTN_TOUCH, .touchpad) == null);
    try testing.expect(button_of(evdev.BTN_STYLUS, .touchscreen) == null);
}

test "every key code outside the named table reaches hooks as unidentified" {
    try testing.expectEqual(Keycode.a, key_of(30));
    try testing.expectEqual(Keycode.enter, key_of(28));
    try testing.expectEqual(Keycode.enter, key_of(96));
    try testing.expectEqual(Keycode.unidentified, key_of(117));
    try testing.expectEqual(Keycode.unidentified, key_of(225));
    try testing.expectEqual(Keycode.unidentified, key_of(evdev.KEY_OK));
    try testing.expectEqual(Keycode.unidentified, key_of(evdev.BTN_0));
    try testing.expectEqual(Keycode.unidentified, key_of(evdev.KEY_MAX));
}

test "a sibling source is relayed hardware input, not synthetic input" {
    const hardware = Device{ .virtual = false, .origin = .direct };
    const foreign = Device{ .virtual = true, .origin = .direct };
    const sibling = Device{ .virtual = true, .origin = .sibling };

    try testing.expect(!is_synthetic(&hardware));
    try testing.expect(is_synthetic(&foreign));
    try testing.expect(!is_synthetic(&sibling));
}

fn key_event_raw(code: u16, value: i32) evdev.Event {
    assert(code <= evdev.KEY_MAX);
    assert(value >= evdev.value_up);
    assert(value <= evdev.value_repeat);

    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_KEY,
        .code = code,
        .value = value,
    };
}

test "a frame accumulates relative axes until its report arrives" {
    var harness = Harness{};

    const loop = harness.wire();

    const axes = [_]evdev.Event{
        relative(evdev.REL_X, 3),
        relative(evdev.REL_Y, -2),
        relative(evdev.REL_X, 4),
    };

    for (&axes) |*raw| {
        loop.push(raw);
    }

    try testing.expectEqual(@as(u16, 3), loop.frame.count);

    const report = evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_SYN,
        .code = evdev.SYN_REPORT,
        .value = 0,
    };

    loop.push(&report);

    try testing.expectEqual(@as(u16, 0), loop.frame.count);
}

const Recorder = struct {
    last: ?MouseEvent = null,
    response: response_module.Response,

    pub fn process(recorder: *Recorder, event: *const MouseEvent) response_module.Response {
        recorder.last = event.*;

        return recorder.response;
    }
};

fn absolute_raw(code: u16, value: i32) evdev.Event {
    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_ABS,
        .code = code,
        .value = value,
    };
}

test "an absolute frame reports a screen position and follows the hook verdict" {
    var harness = Harness{};
    var recorder = Recorder{ .response = .consume };

    var source = Device{
        .kind = .mouse,
        .pointer = .{
            .absolute = .{
                .x = .{ .minimum = 0, .maximum = 32767, .value = 0 },
                .y = .{ .minimum = 0, .maximum = 32767, .value = 0 },
            },
        },
    };

    const absolute = &source.pointer.absolute;

    const loop = harness.wire();

    harness.monitor.cache.monitors[0] = .{
        .left = -1280,
        .top = 0,
        .right = 1920,
        .bottom = 1080,
        .work_left = -1280,
        .work_top = 0,
        .work_right = 1920,
        .work_bottom = 1080,
        .primary = true,
    };

    harness.monitor.cache.count = 1;
    harness.monitor.refreshed_ms = time.now_ms();
    loop.frame.source = &source;

    try harness.mouse.install(Recorder, &recorder);
    defer harness.mouse.remove();

    loop.push(&absolute_raw(evdev.ABS_X, 16384));
    loop.push(&absolute_raw(evdev.ABS_Y, 32767));
    loop.push(&absolute_raw(evdev.ABS_Y, 32767));
    loop.flush();

    const event = recorder.last orelse return error.Missing;
    const position = event.position() orelse return error.Missing;

    try testing.expectEqual(MouseEvent.Kind.move, event.kind);
    try testing.expectEqual(@as(i32, -1280 + 1600), position.x);
    try testing.expectEqual(@as(i32, 1079), position.y);
    try testing.expectEqual(@as(i32, 16384), absolute.x.value);
    try testing.expect(harness.monitor.get_cursor_position().eql(position));
    try testing.expect(!loop.frame.keep[0]);
    try testing.expect(!loop.frame.keep[1]);

    loop.push(&key_event_raw(evdev.BTN_LEFT, evdev.value_down));
    loop.flush();

    const click = recorder.last orelse return error.Missing;

    try testing.expectEqual(MouseEvent.Kind.left_down, click.kind);
    try testing.expect(position.eql(click.position() orelse return error.Missing));

    recorder.response = .pass;
    harness.monitor.invalidate();

    loop.push(&absolute_raw(evdev.ABS_X, 0));
    loop.flush();

    const unplaced = recorder.last orelse return error.Missing;

    try testing.expect(unplaced.position() == null);
    try testing.expect(loop.frame.keep[0]);
}

test "a touchpad frame reports finger travel as motion normalized to 1000 dpi" {
    var harness = Harness{};
    var recorder = Recorder{ .response = .pass };

    var source = Device{
        .kind = .mouse,
        .pointer = .{ .touchpad = .{ .resolution_x = 40, .resolution_y = 20, .slot_count = 2 } },
    };

    const loop = harness.wire();

    loop.frame.source = &source;

    try harness.mouse.install(Recorder, &recorder);
    defer harness.mouse.remove();

    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_down));
    loop.push(&key_event_raw(evdev.BTN_TOOL_FINGER, evdev.value_down));
    loop.push(&absolute_raw(evdev.ABS_X, 2000));
    loop.push(&absolute_raw(evdev.ABS_Y, 1000));
    loop.flush();

    const landing = recorder.last orelse return error.Missing;

    try testing.expectEqual(MouseEvent.Kind.move, landing.kind);
    try testing.expectEqual(@as(i32, 0), landing.payload.motion.delta_x);
    try testing.expect(landing.position() == null);

    loop.push(&absolute_raw(evdev.ABS_X, 2508));
    loop.push(&absolute_raw(evdev.ABS_Y, 873));
    loop.flush();

    const travel = recorder.last orelse return error.Missing;

    try testing.expectEqual(@as(i32, 500), travel.payload.motion.delta_x);
    try testing.expectEqual(@as(i32, -250), travel.payload.motion.delta_y);

    recorder.last = null;

    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_up));
    loop.push(&key_event_raw(evdev.BTN_TOOL_FINGER, evdev.value_up));
    loop.flush();

    try testing.expect(recorder.last == null);
    try testing.expect(source.is_idle());
}

test "a frame never overruns its bound" {
    var harness = Harness{};

    const loop = harness.wire();

    const raw = relative(evdev.REL_X, 1);

    var index: u16 = 0;

    while (index < frame_event_max * 2 + 1) : (index += 1) {
        loop.push(&raw);

        try testing.expect(loop.frame.is_valid());
    }
}

fn syn_event(code: u16) evdev.Event {
    if (code != evdev.SYN_REPORT) assert(code == evdev.SYN_DROPPED);

    return evdev.Event{
        .time = .{ .sec = 0, .usec = 0 },
        .type = evdev.EV_SYN,
        .code = code,
        .value = 0,
    };
}

test "a dropped packet discards the partial frame the kernel already lost" {
    var harness = Harness{};

    const loop = harness.wire();

    loop.push(&relative(evdev.REL_X, 3));

    try testing.expectEqual(@as(u16, 1), loop.frame.count);

    loop.push(&syn_event(evdev.SYN_DROPPED));

    try testing.expectEqual(@as(u16, 0), loop.frame.count);
    try testing.expect(loop.frame.resyncing);
    try testing.expect(loop.frame.dropped);
    try testing.expect(loop.frame.is_valid());
}

test "events between a drop and its report never reach the frame" {
    var harness = Harness{};

    const loop = harness.wire();

    loop.push(&syn_event(evdev.SYN_DROPPED));
    loop.push(&relative(evdev.REL_X, 9));
    loop.push(&relative(evdev.REL_Y, 9));

    try testing.expectEqual(@as(u16, 0), loop.frame.count);
    try testing.expect(loop.frame.resyncing);

    loop.push(&syn_event(evdev.SYN_REPORT));

    try testing.expectEqual(@as(u16, 0), loop.frame.count);
    try testing.expect(!loop.frame.resyncing);
    try testing.expect(loop.frame.dropped);
}

test "the frame buffers again once a drop closes" {
    var harness = Harness{};

    const loop = harness.wire();

    loop.push(&syn_event(evdev.SYN_DROPPED));
    loop.push(&syn_event(evdev.SYN_REPORT));
    loop.push(&relative(evdev.REL_X, 2));
    loop.push(&relative(evdev.REL_Y, 2));

    try testing.expectEqual(@as(u16, 2), loop.frame.count);
    try testing.expect(!loop.frame.resyncing);
    try testing.expect(loop.frame.is_valid());
}

test "a resyncing frame holding events is invalid" {
    var probe = Frame{};

    probe.resyncing = true;
    probe.count = 1;

    try testing.expect(!probe.is_valid());

    probe.count = 0;

    try testing.expect(probe.is_valid());

    probe.resyncing = false;
    probe.count = frame_event_max;

    try testing.expect(probe.is_valid());
}

const Journal = struct {
    events: [journal_count_max]MouseEvent = undefined,
    count: u8 = 0,
    response: response_module.Response = .pass,

    const journal_count_max: u8 = 16;

    pub fn process(journal: *Journal, event: *const MouseEvent) response_module.Response {
        assert(journal.count < journal_count_max);

        journal.events[journal.count] = event.*;
        journal.count += 1;

        return journal.response;
    }

    fn kinds(
        journal: *const Journal,
        buffer: *[journal_count_max]MouseEvent.Kind,
    ) []const MouseEvent.Kind {
        for (journal.events[0..journal.count], 0..) |event, index| buffer[index] = event.kind;

        return buffer[0..journal.count];
    }
};

const KeyJournal = struct {
    last: ?Key = null,
    response: response_module.Response = .pass,

    pub fn process(journal: *KeyJournal, key: *const Key) response_module.Response {
        journal.last = key.*;

        return journal.response;
    }
};

fn place_monitor(harness: *Harness) void {
    harness.monitor.cache.monitors[0] = .{
        .left = 0,
        .top = 0,
        .right = 1000,
        .bottom = 1000,
        .work_left = 0,
        .work_top = 0,
        .work_right = 1000,
        .work_bottom = 1000,
        .primary = true,
    };

    harness.monitor.cache.count = 1;
    harness.monitor.refreshed_ms = time.now_ms();
}

fn screen_axes() Absolute {
    return .{
        .x = .{ .minimum = 0, .maximum = 9999, .value = 0 },
        .y = .{ .minimum = 0, .maximum = 9999, .value = 0 },
    };
}

test "a touchscreen touch presses and releases the left button where it lands" {
    var harness = Harness{};
    var journal = Journal{};
    var source = Device{ .kind = .mouse, .pointer = .{ .touchscreen = screen_axes() } };

    const loop = harness.wire();

    place_monitor(&harness);
    loop.frame.source = &source;

    try harness.mouse.install(Journal, &journal);
    defer harness.mouse.remove();

    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_down));
    loop.push(&absolute_raw(evdev.ABS_X, 2500));
    loop.push(&absolute_raw(evdev.ABS_Y, 5000));
    loop.flush();

    var buffer: [Journal.journal_count_max]MouseEvent.Kind = undefined;
    const landing = [_]MouseEvent.Kind{ .left_down, .move };

    try testing.expectEqualSlices(MouseEvent.Kind, &landing, journal.kinds(&buffer));

    const position = journal.events[0].position() orelse return error.Missing;

    try testing.expect(position.eql(.{ .x = 250, .y = 500 }));
    try testing.expect(!source.is_idle());

    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_up));
    loop.flush();

    try testing.expectEqual(MouseEvent.Kind.left_up, journal.events[2].kind);
    try testing.expect(source.is_idle());
}

test "a pen tip, barrel, and second barrel button press left, right, and middle" {
    var harness = Harness{};
    var journal = Journal{};
    var source = Device{ .kind = .mouse, .pointer = .{ .pen = screen_axes() } };

    const loop = harness.wire();

    place_monitor(&harness);
    loop.frame.source = &source;

    try harness.mouse.install(Journal, &journal);
    defer harness.mouse.remove();

    loop.push(&key_event_raw(evdev.BTN_TOOL_PEN, evdev.value_down));
    loop.push(&absolute_raw(evdev.ABS_X, 100));
    loop.flush();
    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_down));
    loop.flush();
    loop.push(&key_event_raw(evdev.BTN_STYLUS, evdev.value_down));
    loop.flush();
    loop.push(&key_event_raw(evdev.BTN_STYLUS2, evdev.value_down));
    loop.flush();

    var buffer: [Journal.journal_count_max]MouseEvent.Kind = undefined;
    const expected = [_]MouseEvent.Kind{ .move, .left_down, .right_down, .middle_down };

    try testing.expectEqualSlices(MouseEvent.Kind, &expected, journal.kinds(&buffer));
}

test "an unnamed mouse button reaches hooks as other and follows their verdict" {
    var harness = Harness{};
    var journal = Journal{ .response = .consume };
    var source = Device{ .kind = .mouse };

    const loop = harness.wire();

    loop.frame.source = &source;

    try harness.mouse.install(Journal, &journal);
    defer harness.mouse.remove();

    loop.push(&key_event_raw(evdev.BTN_BACK + 1, evdev.value_down));
    loop.flush();

    try testing.expectEqual(@as(u8, 1), journal.count);
    try testing.expectEqual(MouseEvent.Kind.other, journal.events[0].kind);
    try testing.expect(!loop.frame.keep[0]);
}

test "a key without a name reaches keyboard hooks as unidentified" {
    var harness = Harness{};
    var journal = KeyJournal{ .response = .consume };
    var source = Device{ .kind = .keyboard };

    const loop = harness.wire();

    loop.frame.source = &source;

    try harness.keyboard.install(KeyJournal, &journal);
    defer harness.keyboard.remove();

    loop.push(&key_event_raw(225, evdev.value_down));
    loop.flush();

    const key = journal.last orelse return error.Missing;

    try testing.expectEqual(Keycode.unidentified, key.value);
    try testing.expect(key.down);
    try testing.expect(!loop.frame.keep[0]);
}

test "two touchpad fingers scroll through the wheel hook" {
    var harness = Harness{};
    var journal = Journal{};

    var source = Device{
        .kind = .mouse,
        .pointer = .{ .touchpad = .{ .resolution_x = 40, .resolution_y = 40, .slot_count = 2 } },
    };

    const loop = harness.wire();

    loop.frame.source = &source;

    try harness.mouse.install(Journal, &journal);
    defer harness.mouse.remove();

    loop.push(&key_event_raw(evdev.BTN_TOUCH, evdev.value_down));
    loop.push(&key_event_raw(evdev.BTN_TOOL_DOUBLETAP, evdev.value_down));

    for ([_]i32{ 0, 1 }) |slot| {
        loop.push(&absolute_raw(evdev.ABS_MT_SLOT, slot));
        loop.push(&absolute_raw(evdev.ABS_MT_TRACKING_ID, slot + 1));
        loop.push(&absolute_raw(evdev.ABS_MT_POSITION_X, 1000 + slot * 1000));
        loop.push(&absolute_raw(evdev.ABS_MT_POSITION_Y, 1000));
    }

    loop.flush();

    for ([_]i32{ 0, 1 }) |slot| {
        loop.push(&absolute_raw(evdev.ABS_MT_SLOT, slot));
        loop.push(&absolute_raw(evdev.ABS_MT_POSITION_Y, 1000 - 254));
    }

    loop.flush();

    var buffer: [Journal.journal_count_max]MouseEvent.Kind = undefined;
    const expected = [_]MouseEvent.Kind{ .move, .wheel };

    try testing.expectEqualSlices(MouseEvent.Kind, &expected, journal.kinds(&buffer));
    try testing.expectEqual(@as(i32, 2), journal.events[1].payload.wheel.steps_vertical);
}

test "a blocked wheel holds back the high resolution wheel events of its frame" {
    var harness = Harness{};
    var journal = Journal{ .response = .consume };
    var source = Device{ .kind = .mouse };

    const loop = harness.wire();

    loop.frame.source = &source;

    try harness.mouse.install(Journal, &journal);
    defer harness.mouse.remove();

    loop.push(&relative(evdev.REL_WHEEL_HI_RES, 60));
    loop.push(&relative(evdev.REL_X, 1));
    loop.flush();

    try testing.expect(!loop.frame.keep[0]);
    try testing.expect(!loop.frame.keep[1]);
    try testing.expectEqual(MouseEvent.Kind.wheel, journal.events[1].kind);
    try testing.expectEqual(@as(i32, 0), journal.events[1].payload.wheel.steps_vertical);
}
