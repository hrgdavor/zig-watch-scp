// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const Config = @import("config.zig").Config;
const LocalSource = @import("config.zig").LocalSource;
const LocalCopyWorkerConfig = @import("config.zig").LocalCopyWorkerConfig;
pub const Watcher = @import("watcher.zig").Watcher;
const WatcherOptions = @import("watcher.zig").Options;
const Scanner = @import("scanner.zig").Scanner;
const ChecksumDb = @import("checksum_db.zig").ChecksumDb;
const checksum_utils = @import("checksum_db.zig");
const ansi = @import("ansi.zig");
const console = @import("console.zig");

pub const LocalSourceSync = struct {
    source: *const LocalSource,
    watcher: Watcher,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        source: *const LocalSource,
        options: WatcherOptions,
    ) !LocalSourceSync {
        return .{
            .source = source,
            .watcher = try Watcher.init(allocator, io, source.local_dir, options),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *LocalSourceSync) void {
        self.watcher.deinit();
    }
};

pub const LocalCopyWorker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: *const Config,
    lw_config: *const LocalCopyWorkerConfig,
    source_syncs: []LocalSourceSync,
    checksum_db: ChecksumDb,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: *const Config, lw_config: *const LocalCopyWorkerConfig) !LocalCopyWorker {
        var sources = try allocator.alloc(LocalSourceSync, lw_config.sources.len);
        errdefer allocator.free(sources);

        for (lw_config.sources, 0..) |*source, i| {
            sources[i] = try LocalSourceSync.init(allocator, io, source, .{
                .backend = config.watch_backend,
                .fsmeta_socket = config.fsmeta_socket,
            });
        }

        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .lw_config = lw_config,
            .source_syncs = sources,
            .checksum_db = ChecksumDb.init(allocator),
        };
    }

    pub fn deinit(self: *LocalCopyWorker) void {
        self.checksum_db.deinit();
        for (self.source_syncs) |*ss| ss.deinit();
        self.allocator.free(self.source_syncs);
    }

    pub fn performInitialSync(self: *LocalCopyWorker) !void {
        const started = std.Io.Timestamp.now(self.io, .boot);
        console.temp("Local copy: initial sync to {s}", .{self.lw_config.dest_dir});

        // Ensure destination exists; a dry run leaves it untouched.
        if (self.config.dry_run) {
            console.note("Local copy: dry run; destination {s} is left untouched.", .{self.lw_config.dest_dir});
        } else {
            try std.Io.Dir.cwd().createDirPath(self.io, self.lw_config.dest_dir);
        }

        var copied: usize = 0;

        for (self.lw_config.sources) |*source| {
            console.detail("  Source: {s}", .{source.local_dir});

            var iter_dir = try std.Io.Dir.cwd().openDir(self.io, source.local_dir, .{ .iterate = true });
            defer iter_dir.close(self.io);

            var walker = try iter_dir.walk(self.allocator);
            defer walker.deinit();

            while (try walker.next(self.io)) |entry| {
                if (entry.kind != .file) continue;

                if (self.shouldCopyFile(entry.path, source)) {
                    const full_source = try std.fs.path.join(self.allocator, &[_][]const u8{ source.local_dir, entry.path });
                    defer self.allocator.free(full_source);

                    const is_text = checksum_utils.isTextFile(entry.path, self.config.text_extensions);
                    const hash = try checksum_utils.calculateFileChecksum(self.allocator, self.io, full_source, is_text);

                    const stat = try std.Io.Dir.cwd().statFile(self.io, full_source, .{});
                    const mtime: i64 = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms));

                    const full_dest = try std.fs.path.join(self.allocator, &[_][]const u8{ self.lw_config.dest_dir, entry.path });
                    defer self.allocator.free(full_dest);

                    var skip = false;
                    if (self.checksum_db.get(entry.path)) |existing| {
                        if (existing.hash == hash) skip = true;
                    }

                    if (!skip) {
                        // Check if file already exists in destination and has same hash
                        if (std.Io.Dir.cwd().statFile(self.io, full_dest, .{})) |dest_stat| {
                            if (dest_stat.size == stat.size) {
                                const dest_hash = checksum_utils.calculateFileChecksum(self.allocator, self.io, full_dest, is_text) catch 0;
                                if (dest_hash == hash) skip = true;
                            }
                        } else |_| {}
                    }

                    if (!skip) {
                        if (self.config.dry_run) {
                            console.linec(.yellow, "[{s}] Dry-run: Would copy: {s}", .{ self.lw_config.dest_dir, entry.path });
                        } else {
                            try self.copyFile(source.local_dir, entry.path);
                        }
                        copied += 1;
                    }
                    // A dry run records nothing: a touched in-memory database
                    // would make later watch events look already synced.
                    if (!self.config.dry_run) try self.checksum_db.put(entry.path, hash, mtime, stat.size);
                }
            }
        }

        // One permanent summary line per worker, mirroring a folder's
        // "Initial sync completed" line.
        if (self.config.dry_run) {
            console.line("Dry-run: {d} file(s) would be copied to {s}.", .{ copied, self.lw_config.dest_dir });
        } else {
            const elapsed_ns = started.durationTo(std.Io.Timestamp.now(self.io, .boot)).nanoseconds;
            const seconds = @as(f64, @floatFromInt(@as(i64, @intCast(elapsed_ns)))) / @as(f64, @floatFromInt(std.time.ns_per_s));
            console.line(
                "Local copy completed in {d:.2} seconds ({} file(s) copied) to {s}.",
                .{ seconds, copied, self.lw_config.dest_dir },
            );
        }
    }

    pub fn shouldCopyFile(self: *LocalCopyWorker, rel_path: []const u8, source: *const LocalSource) bool {
        _ = self;
        for (source.exclude_patterns) |pattern| {
            if (Scanner.matchPattern(rel_path, pattern)) return false;
        }
        if (source.include_patterns.len > 0) {
            for (source.include_patterns) |pattern| {
                if (Scanner.matchPattern(rel_path, pattern)) return true;
            }
            return false;
        }
        return true;
    }

    pub fn copyFile(self: *LocalCopyWorker, source_dir: []const u8, rel_path: []const u8) !void {
        const full_source = try std.fs.path.join(self.allocator, &[_][]const u8{ source_dir, rel_path });
        defer self.allocator.free(full_source);

        const full_dest = try std.fs.path.join(self.allocator, &[_][]const u8{ self.lw_config.dest_dir, rel_path });
        defer self.allocator.free(full_dest);

        // Ensure dest parent dir exists
        if (std.fs.path.dirname(full_dest)) |parent| {
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
        }

        // Transient progress; the permanent line below is what the log keeps.
        console.temp("[{s}] Copying: {s}", .{ self.lw_config.dest_dir, rel_path });

        // Copy file
        try std.Io.Dir.cwd().copyFile(full_source, std.Io.Dir.cwd(), full_dest, self.io, .{});

        // Initial copy and watch mode both end with one permanent line per
        // copied file.
        console.linec(.yellow, "[{s}] Copied: {s}", .{ self.lw_config.dest_dir, rel_path });
    }
};

pub fn watchLocalCopyThread(lw: *LocalCopyWorker) void {
    const allocator = lw.allocator;
    const config = lw.config;

    // We need to track pending syncs per source
    var pending_syncs = std.StringHashMap(i64).init(allocator);
    defer {
        var it = pending_syncs.iterator();
        while (it.next()) |entry| allocator.free(entry.key_ptr.*);
        pending_syncs.deinit();
    }

    var ready_paths = std.ArrayList([]const u8).empty;
    defer ready_paths.deinit(allocator);

    while (true) {
        // Poll all watchers
        for (lw.source_syncs) |*ss| {
            ss.watcher.wait(10) catch {};

            while (true) {
                const event = ss.watcher.nextEvent() catch |err| {
                    console.err("LocalWatcher error in {s}: {s}", .{ ss.source.local_dir, @errorName(err) });
                    break;
                } orelse break;

                defer allocator.free(event.path);

                console.detail("LocalWatcher event {s}: {s}", .{ @tagName(event.kind), event.path });

                if (event.kind == .created or event.kind == .modified) {
                    if (!lw.shouldCopyFile(event.path, ss.source)) continue;

                    const target_time = @as(i64, @intCast(@divTrunc(std.Io.Timestamp.now(lw.io, .real).nanoseconds, std.time.ns_per_ms))) + @as(i64, @intCast(config.watch_delay_ms));

                    // Store both source_dir and rel_path to know where it came from
                    const combined_key = std.fs.path.join(allocator, &[_][]const u8{ ss.source.local_dir, event.path }) catch continue;

                    if (pending_syncs.getEntry(combined_key)) |entry| {
                        entry.value_ptr.* = target_time;
                        allocator.free(combined_key);
                    } else {
                        pending_syncs.put(combined_key, target_time) catch {
                            allocator.free(combined_key);
                        };
                    }
                }
            }
        }

        // Check for ready syncs
        const now = @as(i64, @intCast(@divTrunc(std.Io.Timestamp.now(lw.io, .real).nanoseconds, std.time.ns_per_ms)));
        var it = pending_syncs.iterator();
        while (it.next()) |entry| {
            if (now >= entry.value_ptr.*) {
                ready_paths.append(allocator, entry.key_ptr.*) catch {};
            }
        }

        // Process ready syncs
        for (ready_paths.items) |combined_path| {
            _ = pending_syncs.remove(combined_path);

            // Find which source this belongs to
            for (lw.source_syncs) |*ss| {
                if (std.mem.startsWith(u8, combined_path, ss.source.local_dir)) {
                    var rel_path = combined_path[ss.source.local_dir.len..];
                    if (rel_path.len > 0 and (rel_path[0] == '/' or rel_path[0] == '\\')) rel_path = rel_path[1..];

                    // Check if actually a file and get mtime
                    const stat = std.Io.Dir.cwd().statFile(lw.io, combined_path, .{}) catch |err| {
                        if (err != error.FileNotFound) {
                            console.err("Error stating file {s}: {s}", .{ rel_path, @errorName(err) });
                        }
                        break;
                    };
                    if (stat.kind == .directory) {
                        const full_dest = std.fs.path.join(allocator, &[_][]const u8{ lw.lw_config.dest_dir, rel_path }) catch break;
                        defer allocator.free(full_dest);
                        if (config.dry_run) {
                            console.line("[{s}] Dry-run: Would create directory: {s}", .{ lw.lw_config.dest_dir, rel_path });
                        } else {
                            std.Io.Dir.cwd().createDirPath(lw.io, full_dest) catch |err| {
                                console.err("Error creating directory {s}: {s}", .{ full_dest, @errorName(err) });
                            };
                        }
                        break;
                    }

                    const mtime: i64 = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms));

                    // Check hash before copying
                    const is_text = checksum_utils.isTextFile(rel_path, config.text_extensions);
                    const hash = checksum_utils.calculateFileChecksum(allocator, lw.io, combined_path, is_text) catch |err| {
                        console.err("Error calculating hash for {s}: {s}", .{ rel_path, @errorName(err) });
                        break;
                    };

                    const full_dest = std.fs.path.join(allocator, &[_][]const u8{ lw.lw_config.dest_dir, rel_path }) catch |err| {
                        console.err("Error joining path for {s}: {s}", .{ rel_path, @errorName(err) });
                        break;
                    };
                    defer allocator.free(full_dest);

                    var skip = false;
                    if (lw.checksum_db.get(rel_path)) |existing| {
                        if (existing.hash == hash) {
                            skip = true;
                        }
                    }

                    if (!skip) {
                        // Check if file already exists in destination and has same hash
                        if (std.Io.Dir.cwd().statFile(lw.io, full_dest, .{})) |dest_stat| {
                            if (dest_stat.size == stat.size) {
                                const dest_hash = checksum_utils.calculateFileChecksum(allocator, lw.io, full_dest, is_text) catch 0;
                                if (dest_hash == hash) skip = true;
                            }
                        } else |_| {}
                    }

                    if (!skip) {
                        if (config.dry_run) {
                            console.line("[{s}] Dry-run: Would copy: {s}", .{ lw.lw_config.dest_dir, rel_path });
                        } else {
                            lw.copyFile(ss.source.local_dir, rel_path) catch |err| {
                                console.err("Error copying {s}: {s}", .{ rel_path, @errorName(err) });
                            };
                        }
                    }
                    if (!config.dry_run) lw.checksum_db.put(rel_path, hash, mtime, stat.size) catch {};
                    break;
                }
            }

            allocator.free(combined_path);
        }
        ready_paths.clearRetainingCapacity();

        lw.io.sleep(.{ .nanoseconds = 50 * std.time.ns_per_ms }, .real) catch {};
    }
}
