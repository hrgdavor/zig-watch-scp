// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const builtin = @import("builtin");
const ansi = @import("ansi.zig");

/// Longest message that keeps its timestamp/color decoration.
const max_message = 4096;
/// Transient lines are rewritten in place, so they must not wrap: a wrapped
/// line can only be erased on its last row. Longer messages are shortened in
/// the middle, which keeps the folder prefix and the file name readable.
const max_temp_width = 100;

/// `struct tm` as libc lays it out. Only the clock fields are read; the POSIX
/// tail is declared so libc never writes past the end of the buffer.
const Tm = if (builtin.os.tag == .windows) extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
} else extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

/// `time_t` for the 64-bit targets this project builds.
const c_time_t = if (builtin.os.tag == .windows) i64 else c_long;

/// Local wall-clock time. Not thread-safe by itself (it returns a pointer to a
/// static buffer), but every call is made while the console mutex is held.
extern "c" fn localtime(timep: *const c_time_t) ?*Tm;

pub const Options = struct {
    color: bool = false,
    /// A terminal is attached: transient lines can be rewritten in place.
    interactive: bool = false,
    /// Prefix permanent lines with the local `[HH:MM:SS]` time.
    timestamps: bool = true,
};

/// Process-wide console output, modelled on the JS `ConsoleLogger` it replaces.
///
/// Two modes:
///  * interactive (`printTemp` in the JS class): a transient line is written
///    without a newline and the next write erases it, so the screen shows what
///    is happening while the scrollback stays short;
///  * compact (default when the output is piped or redirected: scripting, CI,
///    a tool collecting the result): transient lines are dropped and only one
///    final line per event is written.
///
/// Permanent lines carry the local `[HH:MM:SS]` timestamp.
pub const Console = struct {
    io: std.Io,
    color_enabled: bool = false,
    interactive: bool = false,
    timestamps: bool = true,
    /// `-v`: extra permanent detail (scanner counts, up-to-date and
    /// watch-event messages) on top of the per-file final lines.
    verbose: bool = false,

    mutex: std.Io.Mutex = .init,
    /// A transient line is on screen and must be erased by the next write.
    temp_active: bool = false,
    stamp_buf: [16]u8 = undefined,

    pub fn setup(self: *Console, io: std.Io, options: Options) void {
        self.* = .{
            .io = io,
            .color_enabled = options.color,
            .interactive = options.interactive,
            .timestamps = options.timestamps,
        };
    }

    /// Transient line, rewritten in place by the next console write.
    /// A no-op in compact (non-interactive) mode.
    pub fn temp(self: *Console, comptime fmt: []const u8, args: anytype) void {
        if (!self.interactive) return;
        var msg_buf: [max_message]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.emitTemp(msg);
    }

    /// Permanent line, timestamped, printed in both modes.
    pub fn line(self: *Console, comptime fmt: []const u8, args: anytype) void {
        self.emitLine(null, fmt, args);
    }

    /// Permanent line wrapped in a color (ignored when color is disabled).
    pub fn linec(self: *Console, comptime color: ansi.Color, comptime fmt: []const u8, args: anytype) void {
        self.emitLine(color, fmt, args);
    }

    /// Progress in interactive mode, a permanent line with `-v`, and nothing
    /// in compact mode. Use it for current work that should not grow the log.
    pub fn note(self: *Console, comptime fmt: []const u8, args: anytype) void {
        if (self.verbose) {
            self.line(fmt, args);
        } else {
            self.temp(fmt, args);
        }
    }

    /// Permanent line only with `-v`.
    pub fn detail(self: *Console, comptime fmt: []const u8, args: anytype) void {
        if (!self.verbose) return;
        self.line(fmt, args);
    }

    pub fn warn(self: *Console, comptime fmt: []const u8, args: anytype) void {
        self.emitLine(.yellow, fmt, args);
    }

    pub fn err(self: *Console, comptime fmt: []const u8, args: anytype) void {
        self.emitLine(.red, fmt, args);
    }

    /// Erase a transient line still on screen, so a following message (for
    /// example an error printed after `main` returns) starts on its own line.
    pub fn clearTemp(self: *Console) void {
        if (!self.temp_active) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.temp_active) return;
        std.debug.print("\r\x1b[K", .{});
        self.temp_active = false;
    }

    fn emitLine(self: *Console, comptime color: ?ansi.Color, comptime fmt: []const u8, args: anytype) void {
        var msg_buf: [max_message]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch {
            // Longer than any real path: still print it, just plain.
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.emitOversize(fmt, args);
            return;
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: [max_message + 128]u8 = undefined;
        var n: usize = 0;

        const had_temp = self.temp_active;
        if (had_temp) {
            n += copySlice(out[n..], "\r\x1b[K");
        }

        const time_prefix = self.stamp();
        n += copySlice(out[n..], time_prefix);

        const esc: []const u8 = if (color) |c| c.escape() else "";
        const color_on = self.color_enabled and esc.len > 0;
        if (color_on) n += copySlice(out[n..], esc);

        n += copySlice(out[n..], msg);

        if (color_on) n += copySlice(out[n..], ansi.Color.reset.escape());

        n += copySlice(out[n..], "\n");

        std.debug.print("{s}", .{out[0..n]});
        self.temp_active = false;
    }

    fn emitTemp(self: *Console, msg: []const u8) void {
        var shortened: [max_temp_width]u8 = undefined;
        const shown = shorten(msg, &shortened);

        var out: [max_temp_width + 16]u8 = undefined;
        var n: usize = 0;
        // Carriage return to the start of the line, then erase to end of line:
        // a shorter replacement leaves nothing of the previous line behind.
        n += copySlice(out[n..], "\r\x1b[K");
        n += copySlice(out[n..], shown);

        std.debug.print("{s}", .{out[0..n]});
        self.temp_active = true;
    }

    fn emitOversize(self: *Console, comptime fmt: []const u8, args: anytype) void {
        if (self.temp_active) std.debug.print("\r\x1b[K", .{});
        std.debug.print(fmt ++ "\n", args);
        self.temp_active = false;
    }

    /// `[HH:MM:SS] ` prefix; empty when timestamps are disabled or the local
    /// time cannot be resolved.
    fn stamp(self: *Console) []const u8 {
        if (!self.timestamps) return "";
        const secs = std.Io.Timestamp.now(self.io, .real).toSeconds();
        var t: c_time_t = @intCast(secs);
        const tm = localtime(&t) orelse return "";
        return std.fmt.bufPrint(&self.stamp_buf, "[{d:0>2}:{d:0>2}:{d:0>2}] ", .{
            @as(u32, @intCast(@mod(tm.tm_hour, 24))),
            @as(u32, @intCast(@mod(tm.tm_min, 60))),
            @as(u32, @intCast(@mod(tm.tm_sec, 60))),
        }) catch "";
    }
};

fn copySlice(dest: []u8, src: []const u8) usize {
    @memcpy(dest[0..src.len], src);
    return src.len;
}

/// Keep the beginning and the end of an over-long transient message, so both
/// the folder and the file name stay visible.
fn shorten(msg: []const u8, buf: *[max_temp_width]u8) []const u8 {
    if (msg.len <= max_temp_width) return msg;
    const keep_start = max_temp_width / 2 - 2;
    const keep_end = max_temp_width - keep_start - 3;
    var n: usize = 0;
    n += copySlice(buf[n..], msg[0..keep_start]);
    n += copySlice(buf[n..], "...");
    n += copySlice(buf[n..], msg[msg.len - keep_end ..]);
    return buf[0..n];
}

var global: Console = .{
    .io = undefined,
};

/// Configure the process-wide console. Call once, before worker threads start.
pub fn setup(io: std.Io, options: Options) void {
    global.setup(io, options);
}

pub fn setColor(enabled: bool) void {
    global.color_enabled = enabled;
}

pub fn setVerbose(enabled: bool) void {
    global.verbose = enabled;
}

pub fn temp(comptime fmt: []const u8, args: anytype) void {
    global.temp(fmt, args);
}

pub fn line(comptime fmt: []const u8, args: anytype) void {
    global.line(fmt, args);
}

pub fn linec(comptime color: ansi.Color, comptime fmt: []const u8, args: anytype) void {
    global.linec(color, fmt, args);
}

pub fn note(comptime fmt: []const u8, args: anytype) void {
    global.note(fmt, args);
}

pub fn detail(comptime fmt: []const u8, args: anytype) void {
    global.detail(fmt, args);
}

pub fn clearTemp() void {
    global.clearTemp();
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    global.warn(fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    global.err(fmt, args);
}

test "shorten keeps the file name and stays within the transient width" {
    var buf: [max_temp_width]u8 = undefined;
    const msg = "[./target/classes] Syncing 123/456: com/hrg/ucc/server/core/deeply/nested/ServiceInstanceDataExtended.class";
    const shown = shorten(msg, &buf);
    try std.testing.expect(shown.len <= max_temp_width);
    try std.testing.expect(std.mem.endsWith(u8, shown, "ServiceInstanceDataExtended.class"));
    try std.testing.expect(std.mem.startsWith(u8, shown, "[./target/classes]"));
    try std.testing.expect(std.mem.indexOf(u8, shown, "...") != null);
}

test "shorten leaves short messages untouched" {
    var buf: [max_temp_width]u8 = undefined;
    const msg = "[./target/classes] Syncing 1/2";
    try std.testing.expectEqualStrings(msg, shorten(msg, &buf));
}
