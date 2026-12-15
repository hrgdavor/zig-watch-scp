// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const Config = @import("src/config.zig").Config;
const SshSession = @import("src/ssh.zig").SshSession;
const ChecksumDb = @import("src/checksum_db.zig").ChecksumDb;
const Scanner = @import("src/scanner.zig").Scanner;
const ssh_worker = @import("src/ssh_worker.zig");
const local_worker = @import("src/local_worker.zig");
const console = @import("src/console.zig");
const db_loc = @import("src/db_path.zig");

/// Upper bound for reading a checksum database (local or downloaded).
const max_db_size: u64 = 10 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    try SshSession.libInit();
    defer SshSession.libExit();

    const allocator = init.gpa;

    var parse_arena = std.heap.ArenaAllocator.init(allocator);
    defer parse_arena.deinit();

    const args = try init.minimal.args.toSlice(parse_arena.allocator());
    // skip executable name
    const app_args = if (args.len > 1) args[1..] else &[_][]const u8{};

    // Parse configuration
    var config = Config.parseArgs(parse_arena.allocator(), init, app_args) catch |err| {
        switch (err) {
            error.MissingArguments => {
                std.debug.print("Error: -c/--config is required for sync mode.\n", .{});
                std.process.exit(1);
            },
            error.MissingArgValue => {
                std.debug.print("Error: Missing argument value.\n", .{});
                std.process.exit(1);
            },
            error.UnknownArgument => {
                std.debug.print("Error: Unknown argument.\n", .{});
                std.process.exit(1);
            },
            // The detailed message was already printed while expanding the value.
            error.UndefinedConfigVariable,
            error.EmptyConfigVariable,
            error.InvalidVariableName,
            error.UnclosedVariableBrace,
            error.ForbiddenVariableName,
            error.SecretFileUnreadable,
            error.SecretFileInvalid,
            error.SecretCommandFailed,
            error.SecretCommandInvalid,
            => std.process.exit(1),
            else => {},
        }
        return err;
    };

    // Output is compact by default: scripts, tools and redirected logs get one
    // line per event. A terminal also gets transient, in-place progress lines
    // that the next permanent line overwrites.
    const interactive = std.Io.File.isTty(std.Io.File.stderr(), init.io) catch false;
    if (interactive) {
        // Old Windows consoles keep VT processing disabled; without this the
        // in-place updates would be printed as literal escape sequences.
        std.Io.File.enableAnsiEscapeCodes(std.Io.File.stderr(), init.io) catch {};
    }
    console.setup(init.io, .{
        .color = config.color,
        .interactive = interactive,
    });
    console.setVerbose(config.verbose);
    // An error returned from `main` is printed after the function returns;
    // without this the message would be glued to a transient progress line.
    defer console.clearTemp();

    // Check for standalone create mode
    if (config.create_folder) |create_path| {
        try handleCreateDb(allocator, init.io, &config, create_path);
        return;
    }

    if (config.folders.len == 0 and config.local_copy_workers.len == 0 and config.get_file == null and config.put_file == null) {
        std.debug.print("Error: No sync folders or local copy workers configured.\n", .{});
        return;
    }

    // Every folder must keep its own database. Two folders resolving to the
    // same file would overwrite each other's entries, so each run would see an
    // empty database and re-upload that folder in full, forever.
    validateDatabaseTargets(allocator, &config) catch |err| switch (err) {
        error.DatabaseLocationConflict => std.process.exit(1),
        else => return err,
    };

    if (config.watch_backend == .fsmeta and
        (config.folders.len > 0 or config.local_copy_workers.len > 0))
    {
        std.debug.print(
            "Error: the fs-meta Unix-socket watcher backend is not implemented yet (socket: {s}).\n" ++
                "Use watch_backend=nightwatch for now.\n",
            .{config.fsmeta_socket orelse "<unset>"},
        );
        std.process.exit(1);
    }

    // Initialize local copy workers (they don't need SSH)
    var local_workers = try allocator.alloc(local_worker.LocalCopyWorker, config.local_copy_workers.len);
    defer {
        for (local_workers) |*lw| lw.deinit();
        allocator.free(local_workers);
    }

    for (config.local_copy_workers, 0..) |*lw_config, i| {
        local_workers[i] = try local_worker.LocalCopyWorker.init(allocator, init.io, &config, lw_config);
        try local_workers[i].performInitialSync();
    }

    if (config.folders.len == 0) {
        if (config.get_file != null or config.put_file != null) {
            // continue to SSH part if get/put is requested
        } else if (config.local_copy_workers.len > 0) {
            // Only local copy workers, start them and wait
            console.line("Starting local copy workers...", .{});
            var threads = try allocator.alloc(std.Thread, local_workers.len);
            defer allocator.free(threads);

            for (local_workers, 0..) |*lw, i| {
                threads[i] = try std.Thread.spawn(.{}, local_worker.watchLocalCopyThread, .{lw});
            }

            for (threads) |thread| thread.join();
            return;
        }
    }

    console.note("Connecting to {s}@{s}...", .{ config.username, config.host });

    // Connect to SSH
    var ssh = try SshSession.init(allocator, init.io, init.minimal.environ, config.host, config.username, config.password, config.key_path, config.passphrase, config.compress, config.file_mode, config.dir_mode, config.verbose);
    defer ssh.deinit();

    console.detail("Connected successfully!", .{});

    if (config.get_file) |gf| {
        const remote_path = gf[0];
        const local_path = gf[1];
        if (config.dry_run) {
            console.line("Dry-run: Would download {s} to {s}", .{ remote_path, local_path });
            return;
        }
        console.line("Downloading {s} to {s}...", .{ remote_path, local_path });
        try ssh.downloadFile(remote_path, local_path);
        console.line("Downloaded successfully.", .{});
        return;
    }

    if (config.put_file) |pf| {
        const local_path = pf[0];
        const remote_path = pf[1];

        if (config.dry_run) {
            console.line("Dry-run: Would upload {s} to {s}", .{ local_path, remote_path });
            return;
        }

        // Ensure remote directory exists
        if (std.mem.lastIndexOfScalar(u8, remote_path, '/')) |last_slash| {
            const remote_dir = remote_path[0..last_slash];
            ssh.createRemoteDir(remote_dir) catch |err| {
                console.warn("Warning: Failed to create remote dir {s}: {s}", .{ remote_dir, @errorName(err) });
            };
        }

        console.line("Uploading {s} to {s}...", .{ local_path, remote_path });
        try ssh.uploadFile(local_path, remote_path, config.simple_log);
        console.line("Uploaded successfully.", .{});
        return;
    }

    // Initialize all folders
    var folder_syncs = try allocator.alloc(ssh_worker.FolderSync, config.folders.len);
    var folder_syncs_count: usize = 0;
    defer {
        for (folder_syncs[0..folder_syncs_count]) |*fs| {
            fs.remote_db.deinit();
            if (fs.remote_db_path.len > 0) allocator.free(fs.remote_db_path);
            if (fs.db_rels.len > 0) db_loc.freeRelPaths(allocator, fs.db_rels);
            fs.watcher.deinit();
        }
        allocator.free(folder_syncs);
    }

    var any_changes = false;
    for (config.folders) |*folder| {
        // Interactive: the header is a transient line that the folder's final
        // summary overwrites. Compact mode gets only that summary (plus, when
        // nothing changed, the direct-children report printed by the sync).
        console.temp("=== Initializing folder: {s} ===", .{folder.local_dir});

        // A missing local directory is created instead of aborting the whole
        // run; build output folders (target/classes, dist, ...) regularly do
        // not exist yet on a fresh checkout.
        if (!ensureLocalDir(init.io, folder.local_dir, config.dry_run)) continue;

        // Setup DB path and load database. `db_loc.resolve` is the single
        // source of truth: the same value is used to save the database later.
        var db_path: []const u8 = ""; // empty default (literal, no allocation)
        var remote_db = ChecksumDb.init(allocator);

        if (!folder.no_db) {
            const resolved = try db_loc.resolve(allocator, folder);
            db_path = resolved.path;

            if (resolved.kind == .local) {
                if (std.Io.Dir.cwd().readFileAlloc(init.io, db_path, allocator, std.Io.Limit.limited(max_db_size))) |content| {
                    defer allocator.free(content);
                    remote_db.deinit();
                    remote_db = try ChecksumDb.deserialize(allocator, content);
                    console.note("Loaded local database: {s} ({} entries)", .{ db_path, remote_db.entries.count() });
                    if (remote_db.entries.count() == 0) {
                        console.warn("Database {s} is empty; treating the folder as not synced.", .{db_path});
                    }
                } else |err| {
                    if (err == error.FileNotFound) {
                        console.note("No local database found at {s}, starting fresh.", .{db_path});
                    } else {
                        console.warn("Warning: cannot read local database {s} ({s}); starting fresh.", .{ db_path, @errorName(err) });
                    }
                }
            } else {
                console.detail("Downloading remote checksum database from {s}...", .{db_path});
                var random_id: u64 = undefined;
                init.io.random(std.mem.asBytes(&random_id));
                var tmp_name: [64]u8 = undefined;
                const tmp_path = try std.fmt.bufPrint(&tmp_name, ".scpdb.{x}.tmp", .{random_id});

                ssh_worker.ssh_mutex.lock(init.io) catch {};
                if (ssh.downloadFile(db_path, tmp_path)) |_| {
                    ssh_worker.ssh_mutex.unlock(init.io);
                    if (std.Io.Dir.cwd().readFileAlloc(init.io, tmp_path, allocator, std.Io.Limit.limited(max_db_size))) |content| {
                        defer std.Io.Dir.cwd().deleteFile(init.io, tmp_path) catch {};
                        defer allocator.free(content);
                        remote_db.deinit();
                        remote_db = try ChecksumDb.deserialize(allocator, content);
                        console.detail("Loaded remote database with {} entries.", .{remote_db.entries.count()});
                        if (remote_db.entries.count() == 0) {
                            console.warn("Database {s} is empty; treating the folder as not synced.", .{db_path});
                        }
                    } else |err| {
                        console.warn("Warning: cannot read downloaded database {s} ({s}); starting fresh.", .{ db_path, @errorName(err) });
                    }
                } else |err| {
                    ssh_worker.ssh_mutex.unlock(init.io);
                    if (err == error.RemoteFileOpenFailed) {
                        console.note("No database found on the server at {s}; syncing this folder in full once.", .{db_path});
                    } else {
                        remote_db.deinit();
                        if (db_path.len > 0) allocator.free(db_path);
                        return err;
                    }
                }
            }
        } else {
            console.detail("Skipping database (no_db mode enabled).", .{});
        }

        // Perform initial sync with timing. It prints one permanent line per
        // uploaded file; the summary below closes the folder in both modes.
        const t0 = std.Io.Timestamp.now(init.io, .boot);
        const synced_files = try ssh_worker.performInitialSync(allocator, init.io, init.minimal.environ, &config, folder, &ssh, &remote_db, db_path);
        any_changes = any_changes or (synced_files > 0);
        if (config.dry_run) {
            // A dry run uploads nothing, so a throughput rate would be
            // meaningless; report the would-be count instead.
            console.line("Dry-run: {d} file(s) would sync for {s}.", .{ synced_files, folder.local_dir });
        } else {
            const elapsed_ns = t0.durationTo(std.Io.Timestamp.now(init.io, .boot)).nanoseconds;
            const sync_seconds = @as(f64, @floatFromInt(@as(i64, @intCast(elapsed_ns)))) / @as(f64, @floatFromInt(std.time.ns_per_s));
            // Sub-second runs would otherwise report a meaningless rate; their
            // throughput is measured against one second.
            const files_per_second: u64 = @intFromFloat(@as(f64, @floatFromInt(synced_files)) / @max(sync_seconds, 1.0));
            console.line(
                "Initial sync completed in {d:.2} seconds {d} file/s for {s}.",
                .{ sync_seconds, files_per_second, folder.local_dir },
            );
        }

        // Initialize watcher
        var watcher_inst = try ssh_worker.Watcher.init(allocator, init.io, folder.local_dir, .{
            .backend = config.watch_backend,
            .fsmeta_socket = config.fsmeta_socket,
        });
        console.detail("[{s}] Watch backend {s}: {d} registration(s)", .{
            folder.local_dir,
            @tagName(config.watch_backend),
            watcher_inst.watchCount(),
        });

        folder_syncs[folder_syncs_count] = .{
            .folder = folder,
            .remote_db = remote_db,
            .remote_db_path = db_path,
            .db_rels = db_loc.relPathsInTree(allocator, init.io, config.folders, folder) catch &[_][]const u8{},
            .watcher = watcher_inst,
        };
        folder_syncs_count += 1;
    }

    if (any_changes) {
        try ssh_worker.performVersionFileUpload(allocator, init.io, &config, null, &ssh);
    }

    if (config.watch) {
        const watcher_count = folder_syncs_count + local_workers.len;
        // Start watching all folders
        console.line("Starting file watchers for {} folders...", .{watcher_count});
        console.line("Press Ctrl+C to stop.", .{});

        // For simplicity, we create a thread for each folder watcher
        var threads = try allocator.alloc(std.Thread, watcher_count);
        defer allocator.free(threads);

        for (folder_syncs[0..folder_syncs_count], 0..) |*fs, i| {
            threads[i] = try std.Thread.spawn(.{}, ssh_worker.watchFolderThread, .{ allocator, init.io, &config, &ssh, fs });
        }

        for (local_workers, 0..) |*lw, i| {
            threads[folder_syncs_count + i] = try std.Thread.spawn(.{}, local_worker.watchLocalCopyThread, .{lw});
        }

        // Join threads
        for (threads) |thread| {
            thread.join();
        }
    } else {
        console.line("Sync completed. Watch mode not enabled (-w to enable).", .{});
    }
}

/// Make sure a folder's local directory exists. A missing directory is created
/// (build output folders often do not exist yet); a path that cannot be used is
/// reported and the folder is skipped instead of aborting the whole run.
fn ensureLocalDir(io: std.Io, dir: []const u8, dry_run: bool) bool {
    const stat = std.Io.Dir.cwd().statFile(io, dir, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            if (dry_run) {
                // A dry run changes nothing: report the missing directory
                // instead of creating it, and skip the folder like any other
                // unusable path.
                console.note("[{s}] Local directory does not exist; would create it (dry run: skipped).", .{dir});
                return false;
            }
            console.note("[{s}] Local directory does not exist; creating it.", .{dir});
            std.Io.Dir.cwd().createDirPath(io, dir) catch |create_err| {
                console.warn(
                    "Warning: cannot create local_dir '{s}' ({s}); skipping this folder.",
                    .{ dir, @errorName(create_err) },
                );
                return false;
            };
            return true;
        },
        else => {
            console.warn(
                "Warning: local_dir '{s}' is not accessible ({s}); skipping this folder.",
                .{ dir, @errorName(err) },
            );
            return false;
        },
    };
    if (stat.kind != .directory) {
        std.debug.print("Warning: local_dir '{s}' is not a directory; skipping this folder.\n", .{dir});
        return false;
    }
    return true;
}

/// Reject configurations where two folders would share one checksum database.
/// Each folder must keep its own database: a shared file makes the folders
/// overwrite each other's entries, so every run re-uploads both in full.
fn validateDatabaseTargets(allocator: std.mem.Allocator, config: *const Config) !void {
    if (config.folders.len < 2) return;

    var seen = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        seen.deinit();
    }

    var conflicts: usize = 0;
    for (config.folders) |*folder| {
        if (folder.no_db) continue;

        const resolved = db_loc.resolve(allocator, folder) catch continue;
        const key = try std.fmt.allocPrint(allocator, "{s}:{s}", .{
            if (resolved.kind == .local) "local" else "remote",
            resolved.path,
        });

        if (seen.get(key)) |first| {
            std.debug.print(
                "Config error: folders '{s}' and '{s}' would share one checksum database.\n" ++
                    "  Database location: {s}\n" ++
                    "  Each folder must keep its own .scpdb, otherwise they overwrite each\n" ++
                    "  other's entries and every run re-uploads every file. Give each folder a\n" ++
                    "  distinct 'scpdb' value, for example:\n" ++
                    "    [folder]\n" ++
                    "    local_dir = {s}\n" ++
                    "    scpdb = .scpdb.<unique-name>\n",
                .{ first, folder.local_dir, resolved.path, folder.local_dir },
            );
            allocator.free(resolved.path);
            allocator.free(key);
            conflicts += 1;
            continue;
        }

        allocator.free(resolved.path);
        try seen.put(key, folder.local_dir);
    }

    if (conflicts > 0) return error.DatabaseLocationConflict;
}

fn handleCreateDb(allocator: std.mem.Allocator, io: anytype, config: *const Config, folder_path: []const u8) !void {
    if (config.dry_run) {
        console.line("Dry-run: Would create .scpdb for: {s} (nothing written).", .{folder_path});
        return;
    }
    console.line("Creating .scpdb for: {s}", .{folder_path});

    var temp_folder = @import("src/config.zig").Folder{
        .scpdb = ".scpdb",
        .local_db = true,
        .local_dir = folder_path, // already arena-owned via config
        .remote_dir = ".",
        .include_patterns = config.create_includes,
        .exclude_patterns = config.create_excludes,
        .trigger_from = null,
        .trigger_to = null,
        .version_from = null,
        .version_to = null,
        .version_name = null,
    };

    // Scan directory
    var scanner = Scanner.init(allocator, io, config, &temp_folder);
    defer scanner.deinit();

    try scanner.scanDirectory();
    console.detail("Found {} files matching patterns.", .{scanner.files.items.len});

    // Create database
    var db = ChecksumDb.init(allocator);
    defer db.deinit();

    for (scanner.files.items) |entry| {
        try db.put(entry.path, entry.checksum, entry.mtime, entry.size);
    }

    // Save database
    const db_path = try std.fs.path.join(allocator, &[_][]const u8{ folder_path, ".scpdb" });
    defer allocator.free(db_path);

    const file = try std.Io.Dir.cwd().createFile(io, db_path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try db.serialize(&writer.interface);
    try writer.interface.flush();

    console.line("Successfully created {s}", .{db_path});
}
