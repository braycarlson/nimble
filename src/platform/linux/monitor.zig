const std = @import("std");

const client = @import("wayland.zig").client;
const Display = @import("display.zig");
const monitor_module = @import("../../monitor.zig");
const output = @import("wayland.zig").output;
const position_module = @import("../../position.zig");
const sync = @import("sync.zig");
const time = @import("time.zig");
const x11 = @import("x11.zig");

const assert = std.debug.assert;

const MonitorList = monitor_module.Monitor.List;
const Position = position_module.Position;

cursor: Position = .zero,
display: *const Display = &Display.none,
cache: MonitorList = .{ .monitors = undefined, .count = 0 },
refreshed_ms: ?i64 = null,
connection: x11.Connection = .{},
mutex: sync.Mutex = .{},

const Monitor = @This();

pub const Extent = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

const Rectangle = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    primary: bool,
};

pub const cache_ms_max: i64 = 1000;

comptime {
    assert(monitor_module.count_max > 0);
    assert(output.count_max <= monitor_module.count_max);
    assert(x11.randr.count_max <= monitor_module.count_max);
    assert(cache_ms_max > 0);
}

pub fn invalidate(monitor: *Monitor) void {
    monitor.mutex.lock();
    defer monitor.mutex.unlock();

    monitor.clear();
}

fn clear(monitor: *Monitor) void {
    monitor.refreshed_ms = null;
    monitor.cache.count = 0;

    assert(monitor.cache.count == 0);
}

fn refresh(monitor: *Monitor) void {
    const now_ms = time.now_ms();

    if (monitor.refreshed_ms) |refreshed_ms| {
        if (now_ms - refreshed_ms < cache_ms_max) return;
    }

    monitor.clear();
    monitor.refreshed_ms = now_ms;

    if (monitor.display.wayland_socket()) |path| {
        monitor.refresh_wayland(path);
    }

    if (monitor.cache.count > 0) return;

    if (monitor.display.x11_name()) |name| {
        monitor.refresh_x11(name, monitor.display.x11_authority());
    }

    assert(monitor.cache.count <= monitor_module.count_max);
}

fn refresh_wayland(monitor: *Monitor, path: []const u8) void {
    assert(path.len > 0);
    assert(monitor.cache.count == 0);

    var list = output.List{};

    query_wayland(path, &list) catch |err| switch (err) {
        error.DisplayUnavailable => return,
    };

    for (list.outputs[0..list.count]) |*item| {
        assert(item.object > 0);

        monitor.cache.push(bounds_of(.{
            .x = item.x,
            .y = item.y,
            .width = item.width,
            .height = item.height,
            .primary = item.primary,
        }));
    }

    assert(monitor.cache.count <= monitor_module.count_max);
}

fn query_wayland(path: []const u8, list: *output.List) error{DisplayUnavailable}!void {
    assert(path.len > 0);
    assert(list.count == 0);

    var connection = client.connect(path) catch return error.DisplayUnavailable;
    defer connection.close();

    connection.get_registry() catch return error.DisplayUnavailable;
    connection.roundtrip() catch return error.DisplayUnavailable;
    output.enumerate(&connection, list) catch return error.DisplayUnavailable;
}

fn refresh_x11(monitor: *Monitor, name: []const u8, authority: ?[]const u8) void {
    assert(name.len > 0);
    if (authority) |path| assert(path.len > 0);
    assert(monitor.cache.count == 0);

    var list = x11.randr.List{};

    monitor.query_x11(name, authority, &list) catch |err| switch (err) {
        error.DisplayUnavailable => return,
    };

    for (list.slice()) |item| {
        monitor.cache.push(bounds_of(.{
            .x = item.x,
            .y = item.y,
            .width = item.width,
            .height = item.height,
            .primary = item.primary,
        }));
    }

    assert(monitor.cache.count <= list.count);
}

fn query_x11(
    monitor: *Monitor,
    name: []const u8,
    authority: ?[]const u8,
    list: *x11.randr.List,
) error{DisplayUnavailable}!void {
    assert(name.len > 0);
    if (authority) |path| assert(path.len > 0);
    assert(list.count == 0);

    monitor.connection.connect(name, authority) catch return error.DisplayUnavailable;
    defer monitor.connection.close();

    x11.randr.enumerate(&monitor.connection, list) catch return error.DisplayUnavailable;
}

fn bounds_of(rectangle: Rectangle) monitor_module.Monitor {
    const right = rectangle.x +| rectangle.width;
    const bottom = rectangle.y +| rectangle.height;

    const result: monitor_module.Monitor = .{
        .left = rectangle.x,
        .top = rectangle.y,
        .right = right,
        .bottom = bottom,
        .work_left = rectangle.x,
        .work_top = rectangle.y,
        .work_right = right,
        .work_bottom = bottom,
        .primary = rectangle.primary,
    };

    if (rectangle.width >= 0) assert(result.right >= result.left);
    if (rectangle.height >= 0) assert(result.bottom >= result.top);

    return result;
}

pub fn extent(monitor: *Monitor) ?Extent {
    monitor.mutex.lock();
    defer monitor.mutex.unlock();

    monitor.refresh();

    return extent_of(monitor.cache.monitors[0..monitor.cache.count]);
}

fn extent_of(monitors: []const monitor_module.Monitor) ?Extent {
    assert(monitors.len <= monitor_module.count_max);

    if (monitors.len == 0) return null;

    var result = Extent{
        .left = std.math.maxInt(i32),
        .top = std.math.maxInt(i32),
        .right = std.math.minInt(i32),
        .bottom = std.math.minInt(i32),
    };

    for (monitors) |item| {
        result.left = @min(result.left, item.left);
        result.top = @min(result.top, item.top);
        result.right = @max(result.right, item.right);
        result.bottom = @max(result.bottom, item.bottom);
    }

    if (result.right <= result.left) return null;
    if (result.bottom <= result.top) return null;
    return result;
}

pub fn enumerate(monitor: *Monitor, list: *MonitorList) void {
    assert(list.count == 0);

    monitor.mutex.lock();
    defer monitor.mutex.unlock();

    monitor.refresh();

    for (monitor.cache.monitors[0..monitor.cache.count]) |item| {
        list.push(item);
    }

    assert(list.count == monitor.cache.count);
}

pub fn get_cursor_position(monitor: *Monitor) Position {
    monitor.mutex.lock();
    defer monitor.mutex.unlock();

    return monitor.cursor;
}

pub fn set_cursor_position(monitor: *Monitor, position: Position) void {
    monitor.mutex.lock();
    defer monitor.mutex.unlock();

    monitor.cursor = position;

    assert(monitor.cursor.eql(position));
}

const testing = std.testing;

fn monitor_at(left: i32, primary: bool) monitor_module.Monitor {
    assert(left >= 0);

    return .{
        .left = left,
        .top = 0,
        .right = left + 1920,
        .bottom = 1080,
        .work_left = left,
        .work_top = 0,
        .work_right = left + 1920,
        .work_bottom = 1080,
        .primary = primary,
    };
}

test "monitor queries report absence when no display is reachable" {
    var monitor: Monitor = .{};

    var list: MonitorList = .{ .monitors = undefined, .count = 0 };

    monitor.enumerate(&list);

    try testing.expectEqual(@as(u8, 0), list.count);
    try testing.expect(list.primary() == null);
    try testing.expect(monitor.refreshed_ms != null);
}

test "an enumeration copies the cached outputs into the caller's list" {
    var monitor: Monitor = .{};

    monitor.refreshed_ms = time.now_ms();

    monitor.cache.push(monitor_at(0, true));
    monitor.cache.push(monitor_at(1920, false));

    var list: MonitorList = .{ .monitors = undefined, .count = 0 };

    monitor.enumerate(&list);

    try testing.expectEqual(@as(u8, 2), list.count);
    try testing.expectEqual(@as(i32, 0), list.primary().?.left);
    try testing.expectEqual(@as(i32, 1920), list.at(.{ .x = 2000, .y = 10 }).?.left);
    try testing.expect(list.at(.{ .x = 5000, .y = 10 }) == null);
}

test "a cache older than its lifetime is queried again" {
    var monitor: Monitor = .{};

    monitor.refreshed_ms = time.now_ms() - cache_ms_max - 1;

    monitor.cache.push(monitor_at(0, true));

    var list: MonitorList = .{ .monitors = undefined, .count = 0 };

    monitor.enumerate(&list);

    try testing.expectEqual(@as(u8, 0), list.count);
    try testing.expectEqual(@as(u8, 0), monitor.cache.count);
}

test "the cursor position follows the last synthesized move" {
    var monitor: Monitor = .{};

    monitor.set_cursor_position(.{ .x = 40, .y = 60 });

    try testing.expect(monitor.get_cursor_position().eql(.{ .x = 40, .y = 60 }));

    monitor.set_cursor_position(.zero);
}

test "an output at the edge of the coordinate space saturates instead of overflowing" {
    const edge: Rectangle = .{
        .x = std.math.maxInt(i32) - 10,
        .y = 100,
        .width = 4096,
        .height = std.math.maxInt(i32),
        .primary = false,
    };

    const bounds = bounds_of(edge);

    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), bounds.right);
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), bounds.bottom);
    try testing.expectEqual(edge.x, bounds.left);
    try testing.expectEqual(bounds.right, bounds.work_right);
}

test extent_of {
    var list: MonitorList = .{ .monitors = undefined, .count = 0 };

    try testing.expect(extent_of(list.monitors[0..list.count]) == null);

    list.push(.{
        .left = -1280,
        .top = 200,
        .right = 0,
        .bottom = 1224,
        .work_left = -1280,
        .work_top = 200,
        .work_right = 0,
        .work_bottom = 1224,
        .primary = false,
    });

    list.push(.{
        .left = 0,
        .top = 0,
        .right = 1920,
        .bottom = 1080,
        .work_left = 0,
        .work_top = 0,
        .work_right = 1920,
        .work_bottom = 1080,
        .primary = true,
    });

    const expected = Extent{ .left = -1280, .top = 0, .right = 1920, .bottom = 1224 };

    try testing.expectEqual(expected, extent_of(list.monitors[0..list.count]).?);
}
