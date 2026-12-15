// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const builtin = @import("builtin");
const app_version = @import("app_version.zig");
const path_util = @import("path_util.zig");

pub const CheckMode = enum { hash, mtime_size };

pub const WatchBackend = enum { nightwatch, fsmeta };

pub const Folder = struct {
    scpdb: []const u8,
    local_db: bool,
    local_dir: []const u8,
    remote_dir: []const u8,
    include_patterns: []const []const u8,
    exclude_patterns: []const []const u8,
    trigger_from: ?[]const u8,
    trigger_to: ?[]const u8,
    version_from: ?[]const u8,
    version_to: ?[]const u8,
    version_name: ?[]const u8,
    check: CheckMode = .hash,
    no_db: bool = false,
    /// True for `[file]` sections: one local file mapped to a remote directory.
    single_file: bool = false,
};

pub const LocalSource = struct {
    local_dir: []const u8,
    include_patterns: []const []const u8,
    exclude_patterns: []const []const u8,
};

pub const LocalCopyWorkerConfig = struct {
    dest_dir: []const u8,
    sources: []LocalSource,
};

pub const Config = struct {
    host: []const u8,
    username: []const u8,
    password: []const u8,
    key_path: []const u8,
    passphrase: []const u8,
    parallel_threads: usize,
    watch_delay_ms: u64,
    compress: bool,
    simple_log: bool,
    cleanup: bool,
    dry_run: bool,
    text_extensions: []const []const u8,
    folders: []Folder,
    local_copy_workers: []LocalCopyWorkerConfig,
    exec_cmd: ?[]const u8,
    watch: bool,
    verbose: bool,
    color: bool,
    file_mode: u32,
    dir_mode: u32,
    version_from: ?[]const u8,
    version_to: ?[]const u8,
    version_name: ?[]const u8,

    /// Watcher implementation. `nightwatch` is implemented; `fsmeta` is the
    /// reserved Unix-socket backend for the next integration step.
    watch_backend: WatchBackend = .nightwatch,
    fsmeta_socket: ?[]const u8 = null,

    /// Paths to files holding the secret, so a committed config never contains
    /// the secret itself. A path is not sensitive; the file is (see
    /// `readSecretFile`). Prefer `password_command` (an OS keychain or vault
    /// CLI) over a plaintext file in the home directory.
    password_file: ?[]const u8 = null,
    passphrase_file: ?[]const u8 = null,
    /// Command whose stdout is the secret (one line). Use it to read from the
    /// OS credential store, KeePassXC, 1Password, `pass`, Vault, etc., so no
    /// plaintext secret is stored on disk. Runs with the user's privileges.
    password_command: ?[]const u8 = null,
    passphrase_command: ?[]const u8 = null,

    // Standalone create mode
    create_folder: ?[]const u8,
    create_includes: []const []const u8,
    create_excludes: []const []const u8,

    // Standalone get/put mode
    get_file: ?[2][]const u8,
    put_file: ?[2][]const u8,

    // â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
    // parseArgs  (native â€” no external dependency)
    // â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€

    /// Parse command-line arguments collected by the caller (skip argv[0]).
    /// Supports flags: -c/--config, -x/--compress, --simple-log, --cleanup,
    ///   --dry-run, --watch-delay <ms>, --exec <cmd>, -h/--help
    /// Subcommands: get <remote> <local>  |  put <local> <remote>  |  create <folder>
    pub fn parseArgs(arena_allocator: std.mem.Allocator, init: std.process.Init, raw_args: []const []const u8) !Config {
        var create_folder: ?[]const u8 = null;
        var create_includes = std.ArrayList([]const u8).empty;
        var create_excludes = std.ArrayList([]const u8).empty;
        var get_file: ?[2][]const u8 = null;
        var put_file: ?[2][]const u8 = null;

        var cli_compress: bool = false;
        var cli_simple_log: bool = false;
        var cli_cleanup: bool = false;
        var cli_dry_run: bool = false;
        var cli_watch_delay: ?u64 = null;
        var cli_exec_cmd: ?[]const u8 = null;
        var cli_watch: bool = false;
        var cli_verbose: bool = false;
        var cli_color: ?bool = null;
        var config_path: ?[]const u8 = null;
        var cli_host: ?[]const u8 = null;
        var cli_username: ?[]const u8 = null;
        var cli_password: ?[]const u8 = null;
        var cli_password_file: ?[]const u8 = null;
        var cli_password_command: ?[]const u8 = null;
        var cli_passphrase_file: ?[]const u8 = null;
        var cli_passphrase_command: ?[]const u8 = null;
        var cli_check: ?CheckMode = null;
        var cli_no_db: bool = false;
        // --var VARNAME=value entries: highest priority in variable expansion
        var cli_vars = std.StringHashMap([]const u8).init(arena_allocator);

        // â”€â”€ subcommand / flag scanning â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        // Subcommands recognized: get, put, create.
        // Everything before the subcommand is a flag or positional.
        const Subcmd = enum { none, get, put, create };
        var subcmd: Subcmd = .none;
        // create-subcommand-specific flags
        var create_includes_raw: ?[]const u8 = null;
        var create_excludes_raw: ?[]const u8 = null;
        // positionals collected before/after subcommand
        var positionals = std.ArrayList([]const u8).empty;
        // post-subcommand positionals (paths for get/put/create)
        var sub_positionals = std.ArrayList([]const u8).empty;

        var i: usize = 0;
        while (i < raw_args.len) : (i += 1) {
            const arg = raw_args[i];

            // â”€â”€ detect subcommand â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
            if (subcmd == .none and !std.mem.startsWith(u8, arg, "-")) {
                if (std.mem.eql(u8, arg, "get")) {
                    subcmd = .get;
                    continue;
                }
                if (std.mem.eql(u8, arg, "put")) {
                    subcmd = .put;
                    continue;
                }
                if (std.mem.eql(u8, arg, "create")) {
                    subcmd = .create;
                    continue;
                }
                // plain positional (host / username / password / lone config path)
                try positionals.append(arena_allocator, arg);
                continue;
            }

            // â”€â”€ after subcommand: collect flags + positionals â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
            if (subcmd != .none) {
                if (std.mem.eql(u8, arg, "--includes") or std.mem.eql(u8, arg, "--include")) {
                    i += 1;
                    if (i >= raw_args.len) return error.MissingArgValue;
                    create_includes_raw = raw_args[i];
                    continue;
                }
                if (std.mem.eql(u8, arg, "--excludes") or std.mem.eql(u8, arg, "--exclude")) {
                    i += 1;
                    if (i >= raw_args.len) return error.MissingArgValue;
                    create_excludes_raw = raw_args[i];
                    continue;
                }
                if (!std.mem.startsWith(u8, arg, "-")) {
                    try sub_positionals.append(arena_allocator, arg);
                    continue;
                }
                // fall through to shared flag handling
            }

            // â”€â”€ shared flags â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                printHelp();
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                config_path = raw_args[i];
            } else if (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--compress")) {
                cli_compress = true;
            } else if (std.mem.eql(u8, arg, "--color")) {
                cli_color = true;
            } else if (std.mem.eql(u8, arg, "--no-color")) {
                cli_color = false;
            } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
                cli_verbose = true;
            } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--watch")) {
                cli_watch = true;
            } else if (std.mem.eql(u8, arg, "--simple-log")) {
                cli_simple_log = true;
            } else if (std.mem.eql(u8, arg, "--cleanup")) {
                cli_cleanup = true;
            } else if (std.mem.eql(u8, arg, "--dry-run")) {
                cli_dry_run = true;
            } else if (std.mem.eql(u8, arg, "--watch-delay")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_watch_delay = try std.fmt.parseInt(u64, raw_args[i], 10);
            } else if (std.mem.eql(u8, arg, "--exec")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_exec_cmd = raw_args[i];
            } else if (std.mem.eql(u8, arg, "--check")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                if (std.mem.eql(u8, raw_args[i], "mtime_size")) {
                    cli_check = .mtime_size;
                } else {
                    cli_check = .hash;
                }
            } else if (std.mem.eql(u8, arg, "--no-db")) {
                cli_no_db = true;
            } else if (std.mem.eql(u8, arg, "--password-file")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_password_file = raw_args[i];
            } else if (std.mem.eql(u8, arg, "--password-command")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_password_command = raw_args[i];
            } else if (std.mem.eql(u8, arg, "--passphrase-file")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_passphrase_file = raw_args[i];
            } else if (std.mem.eql(u8, arg, "--passphrase-command")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                cli_passphrase_command = raw_args[i];
            } else if (std.mem.eql(u8, arg, "--var") or std.mem.eql(u8, arg, "-D")) {
                i += 1;
                if (i >= raw_args.len) return error.MissingArgValue;
                const pair = raw_args[i];
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse {
                    std.debug.print("Error: --var expects VARNAME=value, got: {s}\n", .{pair});
                    return error.InvalidArgFormat;
                };
                const vname = pair[0..eq];
                try validateVarName(vname);
                const vval = pair[eq + 1 ..];
                try cli_vars.put(
                    try arena_allocator.dupe(u8, vname),
                    try arena_allocator.dupe(u8, vval),
                );
            } else {
                std.debug.print("Error: Unknown argument: {s}\n", .{arg});
                return error.UnknownArgument;
            }
        }

        // â”€â”€ resolve subcommand results â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        switch (subcmd) {
            .none => {
                // Positional args: single = config path, three = host/user/pass
                if (config_path == null and positionals.items.len == 1) {
                    config_path = positionals.items[0];
                } else {
                    if (positionals.items.len > 0) cli_host = positionals.items[0];
                    if (positionals.items.len > 1) cli_username = positionals.items[1];
                    if (positionals.items.len > 2) cli_password = positionals.items[2];
                }
            },
            .get => {
                if (sub_positionals.items.len < 2) {
                    std.debug.print("Error: 'get' requires <remote-path> <local-path>\n", .{});
                    return error.MissingGetPaths;
                }
                get_file = .{ sub_positionals.items[0], sub_positionals.items[1] };
            },
            .put => {
                if (sub_positionals.items.len < 2) {
                    std.debug.print("Error: 'put' requires <local-path> <remote-path>\n", .{});
                    return error.MissingPutPaths;
                }
                put_file = .{ sub_positionals.items[0], sub_positionals.items[1] };
            },
            .create => {
                if (sub_positionals.items.len < 1) {
                    std.debug.print("Error: 'create' requires <folder-path>\n", .{});
                    return error.MissingCreatePath;
                }
                create_folder = sub_positionals.items[0];
                if (create_includes_raw) |inc| {
                    var it = std.mem.tokenizeAny(u8, inc, ", \t");
                    while (it.next()) |pat| try create_includes.append(arena_allocator, try arena_allocator.dupe(u8, pat));
                }
                if (create_excludes_raw) |exc| {
                    var it = std.mem.tokenizeAny(u8, exc, ", \t");
                    while (it.next()) |pat| try create_excludes.append(arena_allocator, try arena_allocator.dupe(u8, pat));
                }
            },
        }

        // â”€â”€ validation â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        if (config_path == null and create_folder == null and get_file == null and put_file == null and positionals.items.len == 0) {
            // Automatically look for sync.conf in the current directory if no config is provided
            if (std.Io.Dir.accessAbsolute(init.io, "sync.conf", .{})) |_| {
                config_path = "sync.conf";
                std.debug.print("No config specified, using default: sync.conf\n", .{});
            } else |_| {
                return error.MissingArguments;
            }
        } else if (config_path == null and create_folder == null and get_file == null and put_file == null) {
            return error.MissingArguments;
        }

        // â”€â”€ build Config â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        const stdout_file = std.Io.File.stdout();
        const resolved_color = if (cli_color) |cli_color_val| cli_color_val else std.Io.File.isTty(stdout_file, init.io) catch false;
        var config = Config{
            .host = if (cli_host) |h| try arena_allocator.dupe(u8, h) else try arena_allocator.dupe(u8, ""),
            .username = if (cli_username) |u| try arena_allocator.dupe(u8, u) else try arena_allocator.dupe(u8, ""),
            .password = if (cli_password) |p| try arena_allocator.dupe(u8, p) else try arena_allocator.dupe(u8, ""),
            .key_path = try arena_allocator.dupe(u8, ""),
            .passphrase = try arena_allocator.dupe(u8, ""),
            .parallel_threads = 4,
            .watch_delay_ms = cli_watch_delay orelse 200,
            .compress = cli_compress,
            .simple_log = cli_simple_log,
            .cleanup = cli_cleanup,
            .dry_run = cli_dry_run,
            .watch = cli_watch,
            .verbose = cli_verbose,
            .color = resolved_color,
            .exec_cmd = if (cli_exec_cmd) |cmd| try arena_allocator.dupe(u8, cmd) else null,
            .file_mode = 0o644,
            .dir_mode = 0o755,
            .version_from = null,
            .version_to = null,
            .version_name = null,
            .text_extensions = try createDefaultTextExtensions(arena_allocator),
            .folders = try arena_allocator.alloc(Folder, 0),
            .local_copy_workers = try arena_allocator.alloc(LocalCopyWorkerConfig, 0),
            .create_folder = if (create_folder) |f| try path_util.expandHomeAndNormalize(arena_allocator, init.minimal.environ, f) else null,
            .create_includes = try create_includes.toOwnedSlice(arena_allocator),
            .create_excludes = try create_excludes.toOwnedSlice(arena_allocator),
            .get_file = if (get_file) |gf| .{ try arena_allocator.dupe(u8, gf[0]), try path_util.expandHomeAndNormalize(arena_allocator, init.minimal.environ, gf[1]) } else null,
            .put_file = if (put_file) |pf| .{ try path_util.expandHomeAndNormalize(arena_allocator, init.minimal.environ, pf[0]), try arena_allocator.dupe(u8, pf[1]) } else null,
        };

        // Standalone create mode â€“ no SSH config needed
        if (config_path == null and create_folder != null) {
            return config;
        }

        // â”€â”€ read config file â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        if (config_path) |cp| {
            const expanded_cp = try path_util.expandHomeAndNormalize(arena_allocator, init.minimal.environ, cp);
            if (config.verbose) std.debug.print("Loading configuration from: {s}\n", .{expanded_cp});
            // We don't strictly need to free expanded_cp since it's in the arena,
            // but for consistency we use the expanded version.
            try parseIntoConfig(arena_allocator, init.io, init.minimal.environ, cli_vars, &config, expanded_cp);
        }

        // Resolve SSH config before environment fallbacks and validation
        try resolveSshConfig(arena_allocator, init, &config);

        // â”€â”€ resolve credentials â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
        // Secrets never travel through config variables. Highest priority first:
        //   --password-file, --password-command, positional password,
        //   SCP_PASSWORD_FILE, SCP_PASSWORD_COMMAND, SCP_PASSWORD,
        //   password_command, password_file, password.
        config.password = try resolveSecret(arena_allocator, init.io, init.minimal.environ, .{
            .cli_file = cli_password_file,
            .cli_command = cli_password_command,
            .cli_value = cli_password,
            .env_file_name = "SCP_PASSWORD_FILE",
            .env_command_name = "SCP_PASSWORD_COMMAND",
            .env_value_name = "SCP_PASSWORD",
            .config_command = config.password_command,
            .config_file = config.password_file,
            .config_value = config.password,
            .what = "password",
        });
        config.passphrase = try resolveSecret(arena_allocator, init.io, init.minimal.environ, .{
            .cli_file = cli_passphrase_file,
            .cli_command = cli_passphrase_command,
            .cli_value = null,
            .env_file_name = "SCP_PASSPHRASE_FILE",
            .env_command_name = "SCP_PASSPHRASE_COMMAND",
            .env_value_name = "SCP_PASSPHRASE",
            .config_command = config.passphrase_command,
            .config_file = config.passphrase_file,
            .config_value = config.passphrase,
            .what = "passphrase",
        });

        if (config.host.len == 0 and config.local_copy_workers.len == 0) return error.MissingHost;
        if (config.username.len == 0 and config.local_copy_workers.len == 0) return error.MissingUsername;
        if (config.password.len == 0 and config.key_path.len == 0 and config.local_copy_workers.len == 0) return error.MissingCredentials;

        // Auto-enable simple_log when using multiple threads to avoid output conflicts
        if (config.parallel_threads > 1 and !cli_simple_log) {
            config.simple_log = true;
        }

        return config;
    }

    fn printHelp() void {
        app_version.printHeader("sync");
        std.debug.print(
            \\Usage: sync [flags] <config-file>
            \\       sync [flags] <host> <username> <password>
            \\       sync [flags] get <remote-path> <local-path>
            \\       sync [flags] put <local-path> <remote-path>
            \\       sync [flags] create [--include <pat>] [--exclude <pat>] <folder>
            \\
            \\Flags:
            \\  -c, --config <file>       Path to configuration file (use '-' to read from stdin)
            \\  -x, --compress            Enable SSH compression
            \\      --color               Force color output even when stdout is piped or redirected
            \\      --simple-log          Suppress per-file upload progress lines
            \\  -v, --verbose             Permanent per-file detail in the log
            \\      --cleanup             Remove remote files not present locally
            \\      --dry-run             Show what would change without making changes
            \\      --watch-delay <ms>    Delay before syncing after change (default: 200)
            \\      --exec <cmd>          Remote command to run after sync
            \\      --var NAME=value      Define ${{NAME}} for this run (repeatable)
            \\      --password-file <f>   Read the SSH password from a file (one line)
            \\      --password-command <c> Read the SSH password from a command's stdout
            \\      --passphrase-file <f> Read the key passphrase from a file (one line)
            \\      --passphrase-command <c> Read the passphrase from a command's stdout
            \\  -w, --watch               Enable watch mode (continuous sync)
            \\      --no-color            Disable color output
            \\  -h, --help               Show this help
            \\
        , .{});
    }

    pub fn resolveSshConfig(allocator: std.mem.Allocator, init: std.process.Init, config: *Config) !void {
        const ssh_config_path = try path_util.expandHomeAndNormalize(allocator, init.minimal.environ, "~/.ssh/config");
        defer allocator.free(ssh_config_path);

        try resolveSshConfigFile(allocator, init.io, init.minimal.environ, config, ssh_config_path);
    }

    pub fn resolveSshConfigFile(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, config: *Config, path: []const u8) !void {
        if (config.host.len == 0) return;

        const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer allocator.free(content);

        const config_data = content;

        var resolved_hostname: ?[]const u8 = null;
        var resolved_port: ?[]const u8 = null;
        var resolved_user: ?[]const u8 = null;
        var resolved_key: ?[]const u8 = null;

        var current_match = false;
        var lines = std.mem.splitScalar(u8, config_data, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            var tokens = std.mem.tokenizeAny(u8, trimmed, " \t");
            const key = tokens.next() orelse continue;

            if (std.ascii.eqlIgnoreCase(key, "Host")) {
                if (current_match) break; // Already found our match and processed its block
                current_match = false;
                while (tokens.next()) |h| {
                    if (std.mem.eql(u8, h, config.host)) {
                        current_match = true;
                        break;
                    }
                }
            } else if (current_match) {
                const value = std.mem.trim(u8, tokens.rest(), " \t\"");
                if (std.ascii.eqlIgnoreCase(key, "HostName")) {
                    resolved_hostname = try allocator.dupe(u8, value);
                } else if (std.ascii.eqlIgnoreCase(key, "User")) {
                    resolved_user = try allocator.dupe(u8, value);
                } else if (std.ascii.eqlIgnoreCase(key, "Port")) {
                    resolved_port = try allocator.dupe(u8, value);
                } else if (std.ascii.eqlIgnoreCase(key, "IdentityFile")) {
                    resolved_key = try path_util.expandHomeAndNormalize(allocator, environ, value);
                }
            }
        }

        if (current_match) {
            const has_hostname = resolved_hostname != null;
            const target_host = resolved_hostname orelse config.host;
            if (resolved_port) |p| {
                if (std.mem.indexOf(u8, target_host, ":") == null) {
                    const new_host = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ target_host, p });
                    allocator.free(config.host);
                    if (has_hostname) allocator.free(target_host);
                    config.host = new_host;
                    resolved_hostname = null;
                } else if (resolved_hostname) |rh| {
                    allocator.free(config.host);
                    config.host = rh;
                    resolved_hostname = null;
                }
            } else if (resolved_hostname) |rh| {
                allocator.free(config.host);
                config.host = rh;
                resolved_hostname = null;
            }

            if (resolved_user) |u| {
                if (config.username.len == 0) {
                    if (config.verbose) std.debug.print("Resolved username '{s}' from SSH config\n", .{u});
                    allocator.free(config.username);
                    config.username = u;
                } else allocator.free(u);
            }
            if (resolved_key) |k| {
                if (config.key_path.len == 0) {
                    if (config.verbose) std.debug.print("Resolved key_path '{s}' from SSH config\n", .{k});
                    allocator.free(config.key_path);
                    config.key_path = k;
                } else allocator.free(k);
            }
            // Cleanup any leftovers if not used
            if (resolved_hostname) |rh| allocator.free(rh);
            if (resolved_port) |rp| allocator.free(rp);
        }
    }

    fn createDefaultTextExtensions(allocator: std.mem.Allocator) ![]const []const u8 {
        const extensions = [_][]const u8{
            ".txt", ".md",  ".c",    ".h",   ".cpp", ".hpp",  ".java", ".py",
            ".js",  ".ts",  ".html", ".css", ".xml", ".json", ".yaml", ".yml",
            ".sh",  ".bat", ".ps1",  ".zig", ".go",  ".rs",   ".rb",   ".php",
        };
        const result = try allocator.alloc([]const u8, extensions.len);
        for (extensions, 0..) |ext, i| {
            result[i] = try allocator.dupe(u8, ext);
        }
        return result;
    }

    /// Expand `${VARNAME}` placeholders in a config value. Any value in the file
    /// may use them.
    ///
    /// Resolution order: `--var` CLI flag > real environment variable >
    /// `ENV.VARNAME=` default in the config file.
    ///
    /// A variable with no value is error.UndefinedConfigVariable; a variable
    /// whose resolved value is empty is error.EmptyConfigVariable (silently
    /// expanding to nothing produces broken paths such as ":/opt/app/src").
    /// A literal empty value in the file is still allowed. Caller owns the
    /// returned slice.
    fn expandVars(
        allocator: std.mem.Allocator,
        value: []const u8,
        environ: std.process.Environ,
        cli_vars: std.StringHashMap([]const u8),
        env_defaults: *const std.StringHashMap([]const u8),
    ) ![]const u8 {
        if (std.mem.indexOf(u8, value, "${") == null) {
            return allocator.dupe(u8, value);
        }
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);
        var i: usize = 0;
        while (i < value.len) {
            if (i + 1 < value.len and value[i] == '$' and value[i + 1] == '{') {
                const name_start = i + 2;
                const close = std.mem.indexOfScalarPos(u8, value, name_start, '}') orelse {
                    std.debug.print("Config error: unclosed '${{' in value: {s}\n", .{value});
                    return error.UnclosedVariableBrace;
                };
                const var_name = value[name_start..close];
                if (var_name.len == 0) {
                    std.debug.print("Config error: empty variable name in '{s}'\n", .{value});
                    return error.InvalidVariableName;
                }
                // Inline defaults are deliberately not supported: the committed
                // default belongs in an ENV.NAME= line.
                if (std.mem.indexOf(u8, var_name, ":-")) |sep| {
                    std.debug.print(
                        "Config error: '${{{s}}}' uses an inline default, which is not supported.\n" ++
                            "  Declare the default once in the config: ENV.{s}=<value>\n",
                        .{ var_name, var_name[0..sep] },
                    );
                    return error.InvalidVariableName;
                }

                var env_value: ?[]u8 = null;
                defer {
                    if (env_value) |owned| allocator.free(owned);
                }

                // Priority: 1. --var CLI flag  2. real env var  3. ENV.X= default
                const found: ?[]const u8 = blk: {
                    if (cli_vars.get(var_name)) |v| break :blk v;
                    if (environ.getAlloc(allocator, var_name)) |v| {
                        env_value = v;
                        break :blk v;
                    } else |_| {}
                    break :blk env_defaults.get(var_name);
                };

                if (found) |v| {
                    if (v.len > 0) {
                        try result.appendSlice(allocator, v);
                    } else {
                        std.debug.print(
                            "Config error: variable '${{{s}}}' is empty.\n" ++
                                "  Give it a value (--var {s}=value, env var {s}, or ENV.{s}= in the config).\n",
                            .{ var_name, var_name, var_name, var_name },
                        );
                        return error.EmptyConfigVariable;
                    }
                } else {
                    std.debug.print(
                        "Config error: variable '${{{s}}}' is not defined.\n" ++
                            "  Set it via: --var {s}=value  |  env var {s}  |  ENV.{s}= in config\n",
                        .{ var_name, var_name, var_name, var_name },
                    );
                    return error.UndefinedConfigVariable;
                }
                i = close + 1;
            } else {
                try result.append(allocator, value[i]);
                i += 1;
            }
        }
        return result.toOwnedSlice(allocator);
    }

    /// Names that may not be passed through `--var`: the value would appear in
    /// shell history and in the process listing (`ps`, Task Manager), where any
    /// local process can read it. Environment variables and `password_file` are
    /// the supported secret channels instead.
    pub fn isForbiddenSecretVarName(name: []const u8) bool {
        for ([_][]const u8{ "PASSWORD", "PASSPHRASE" }) |needle| {
            if (indexOfIgnoreCase(name, needle) != null) return true;
        }
        return false;
    }

    /// Enforce the `--var` restriction. Split out so it can be tested without
    /// constructing a `std.process.Init`.
    pub fn validateVarName(name: []const u8) !void {
        if (!isForbiddenSecretVarName(name)) return;
        std.debug.print(
            "Config error: --var {s}=... is not allowed: names containing PASSWORD or PASSPHRASE may not be passed on the command line.\n" ++
                "  --var values are visible in shell history and process listings.\n" ++
                "  Use the environment (SCP_PASSWORD / SCP_PASSWORD_FILE), password_file= in the config,\n" ++
                "  --password-file <file>, or SSH key/agent auth.\n",
            .{name},
        );
        return error.ForbiddenVariableName;
    }

    fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
        if (needle.len == 0 or haystack.len < needle.len) return null;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
        }
        return null;
    }

    pub const SecretSource = struct {
        /// `--password-file` / `--passphrase-file`.
        cli_file: ?[]const u8,
        /// `--password-command` / `--passphrase-command`.
        cli_command: ?[]const u8,
        /// Positional password argument (`sync host user password`).
        cli_value: ?[]const u8,
        env_file_name: []const u8,
        env_command_name: []const u8,
        env_value_name: []const u8,
        /// `password_command=` / `passphrase_command=` in the config.
        config_command: ?[]const u8,
        /// `password_file=` / `passphrase_file=` in the config.
        config_file: ?[]const u8,
        /// `password=` / `passphrase=` in the config (deprecated, warns).
        config_value: []const u8,
        /// "password" or "passphrase", for messages.
        what: []const u8,
    };

    /// Pick the secret with the documented precedence. An unreadable or invalid
    /// secret source is a hard error: silently continuing would authenticate with
    /// no secret and produce a confusing failure later.
    pub fn resolveSecret(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        src: SecretSource,
    ) ![]const u8 {
        if (src.cli_file) |path| return readSecretFile(allocator, io, environ, path, src.what);
        if (src.cli_command) |command| return runSecretCommand(allocator, io, command, src.what);
        if (src.cli_value) |value| return value;
        if (environ.getAlloc(allocator, src.env_file_name)) |path| {
            return readSecretFile(allocator, io, environ, path, src.what);
        } else |_| {}
        if (environ.getAlloc(allocator, src.env_command_name)) |command| {
            return runSecretCommand(allocator, io, command, src.what);
        } else |_| {}
        if (environ.getAlloc(allocator, src.env_value_name)) |value| {
            return value;
        } else |_| {}
        if (src.config_command) |command| return runSecretCommand(allocator, io, command, src.what);
        if (src.config_file) |path| return readSecretFile(allocator, io, environ, path, src.what);
        return src.config_value;
    }

    /// Split a helper command into arguments. Whitespace separates arguments;
    /// single or double quotes group them. Inside double quotes `\\` and `\"`
    /// are escapes; everywhere else backslashes are literal so Windows paths
    /// survive. No shell is involved: pipes, redirects and variables are not
    /// interpreted.
    fn splitCommand(allocator: std.mem.Allocator, command: []const u8) ![]const []const u8 {
        var args = std.ArrayList([]const u8).empty;
        errdefer {
            for (args.items) |arg| allocator.free(arg);
            args.deinit(allocator);
        }

        var i: usize = 0;
        while (i < command.len) {
            while (i < command.len and std.ascii.isWhitespace(command[i])) i += 1;
            if (i >= command.len) break;

            var current = std.ArrayList(u8).empty;
            errdefer current.deinit(allocator);
            var quote: ?u8 = null;
            while (i < command.len) : (i += 1) {
                const c = command[i];
                if (quote) |q| {
                    if (c == q) {
                        quote = null;
                        continue;
                    }
                    if (q == '"' and c == '\\' and i + 1 < command.len and
                        (command[i + 1] == '"' or command[i + 1] == '\\'))
                    {
                        try current.append(allocator, command[i + 1]);
                        i += 1;
                        continue;
                    }
                    try current.append(allocator, c);
                } else {
                    if (c == '"' or c == '\'') {
                        quote = c;
                        continue;
                    }
                    if (std.ascii.isWhitespace(c)) break;
                    try current.append(allocator, c);
                }
            }
            if (quote != null) {
                current.deinit(allocator);
                std.debug.print("Config error: unbalanced quote in secret command: {s}\n", .{command});
                return error.SecretCommandInvalid;
            }
            try args.append(allocator, try current.toOwnedSlice(allocator));
        }

        return args.toOwnedSlice(allocator);
    }

    /// Run a credential-helper command and take its stdout as the secret.
    ///
    /// This is the recommended unattended channel: the command reads the secret
    /// from a vault (OS keychain, KeePassXC, 1Password, `pass`, Vault, ...), so
    /// no plaintext secret is stored in the config, the environment or a file
    /// that an agent or malware scanning the home directory can pick up. The
    /// command line itself contains no secret and is run with the user's
    /// privileges, like `git credential` helpers.
    pub fn runSecretCommand(
        allocator: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        what: []const u8,
    ) ![]const u8 {
        if (command.len == 0) {
            std.debug.print("Config error: empty {s} command.\n", .{what});
            return error.SecretCommandFailed;
        }

        const argv = try splitCommand(allocator, command);
        defer {
            for (argv) |arg| allocator.free(arg);
            allocator.free(argv);
        }
        if (argv.len == 0) {
            std.debug.print("Config error: empty {s} command.\n", .{what});
            return error.SecretCommandFailed;
        }

        const result = std.process.run(allocator, io, .{
            .argv = argv,
            .stdout_limit = std.Io.Limit.limited(64 * 1024),
            .stderr_limit = std.Io.Limit.limited(16 * 1024),
        }) catch |err| {
            std.debug.print(
                "Config error: cannot run the {s} command ({s}).\n  Command: {s}\n",
                .{ what, @errorName(err), command },
            );
            return error.SecretCommandFailed;
        };
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print(
                "Config error: the {s} command failed ({s}).\n  Command: {s}\n  Output: {s}\n",
                .{ what, @tagName(result.term), command, std.mem.trim(u8, result.stderr, " \t\r\n") },
            );
            return error.SecretCommandFailed;
        }

        var end = result.stdout.len;
        if (end > 0 and result.stdout[end - 1] == '\n') end -= 1;
        if (end > 0 and result.stdout[end - 1] == '\r') end -= 1;
        const secret = result.stdout[0..end];

        if (std.mem.indexOfAny(u8, secret, "\r\n") != null) {
            std.debug.print(
                "Config error: the {s} command must print exactly one line.\n  Command: {s}\n",
                .{ what, command },
            );
            return error.SecretCommandInvalid;
        }
        if (secret.len == 0) {
            std.debug.print(
                "Config error: the {s} command printed nothing.\n  Command: {s}\n",
                .{ what, command },
            );
            return error.SecretCommandInvalid;
        }
        return try allocator.dupe(u8, secret);
    }

    /// Read a single-line secret from a file. A trailing newline (LF or CRLF) is
    /// ignored; empty files, additional lines and unreadable paths are errors.
    /// On POSIX, a group/world-readable file produces a warning.
    pub fn readSecretFile(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        path: []const u8,
        what: []const u8,
    ) ![]const u8 {
        const expanded = try path_util.expandHomeAndNormalize(allocator, environ, path);
        defer allocator.free(expanded);

        if (comptime builtin.os.tag != .windows) {
            if (std.Io.Dir.cwd().statFile(io, expanded, .{})) |stat| {
                const mode = @backingInt(stat.permissions);
                if (mode & 0o077 != 0) {
                    std.debug.print(
                        "Warning: {s} file '{s}' is accessible by other users (mode {o}); run: chmod 600 '{s}'\n",
                        .{ what, expanded, mode & 0o777, expanded },
                    );
                }
            } else |_| {}
        }

        const content = std.Io.Dir.cwd().readFileAlloc(io, expanded, allocator, std.Io.Limit.limited(64 * 1024)) catch |err| {
            std.debug.print(
                "Config error: cannot read {s} file '{s}' ({s}).\n" ++
                    "  Create it with one line containing the secret, readable only by you.\n",
                .{ what, expanded, @errorName(err) },
            );
            return error.SecretFileUnreadable;
        };
        defer allocator.free(content);

        var end = content.len;
        if (end > 0 and content[end - 1] == '\n') end -= 1;
        if (end > 0 and content[end - 1] == '\r') end -= 1;
        const secret = content[0..end];

        if (std.mem.indexOfAny(u8, secret, "\r\n") != null) {
            std.debug.print("Config error: {s} file '{s}' must contain a single line.\n", .{ what, expanded });
            return error.SecretFileInvalid;
        }
        if (secret.len == 0) {
            std.debug.print("Config error: {s} file '{s}' is empty.\n", .{ what, expanded });
            return error.SecretFileInvalid;
        }
        return try allocator.dupe(u8, secret);
    }

    pub fn parseIntoConfig(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        cli_vars: std.StringHashMap([]const u8),
        config: *Config,
        file_path: []const u8,
    ) !void {
        const content = if (std.mem.eql(u8, file_path, "-")) blk: {
            // Read config from stdin
            var stdin_file = std.Io.File.stdin();
            var chunk_buf: [4096]u8 = undefined;
            var reader = stdin_file.reader(io, &chunk_buf);
            break :blk try reader.interface.allocRemaining(allocator, .unlimited);
        } else try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(content);

        // Editors on Windows often save config files with a UTF-8 BOM. Without
        // stripping it the very first "[folder]" header is not recognized, its
        // settings land in global scope and the whole folder silently vanishes.
        const body = if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) content[3..] else content;

        // --- Pass 1: collect ENV.VARNAME= defaults from global scope ---
        // These act as fallbacks when a real environment variable is not set.
        var env_defaults = std.StringHashMap([]const u8).init(allocator);
        defer {
            var env_it = env_defaults.iterator();
            while (env_it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            env_defaults.deinit();
        }
        {
            var pre_iter = std.mem.splitScalar(u8, body, '\n');
            var in_global = true;
            while (pre_iter.next()) |raw_line| {
                const tl = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
                if (tl.len == 0 or tl[0] == '#') continue;
                if (tl[0] == '[') {
                    in_global = false;
                    continue;
                }
                if (!in_global) continue;
                const eq = std.mem.indexOf(u8, tl, "=") orelse continue;
                const k = std.mem.trim(u8, tl[0..eq], &std.ascii.whitespace);
                const v = std.mem.trim(u8, tl[eq + 1 ..], &std.ascii.whitespace);
                if (std.mem.startsWith(u8, k, "ENV.")) {
                    const var_name = k["ENV.".len..];
                    // --var CLI and real env var both win; only store if neither is set
                    if (cli_vars.get(var_name) != null) {
                        // CLI var overrides, skip storing default
                    } else if (environ.getAlloc(allocator, var_name)) |val| {
                        allocator.free(val); // real env var exists, skip default
                    } else |_| {
                        // Expand using only vars collected so far (defined-before-use rule)
                        const expanded_val = try expandVars(allocator, v, environ, cli_vars, &env_defaults);
                        errdefer allocator.free(expanded_val);
                        const stored_key = try allocator.dupe(u8, var_name);
                        try env_defaults.put(stored_key, expanded_val);
                    }
                }
            }
        }

        var folders = std.ArrayList(Folder).empty;
        var local_copy_workers = std.ArrayList(LocalCopyWorkerConfig).empty;

        // Current folder state
        var section: enum { global, folder, local_folder, source, file } = .global;

        var cur_local_dir: ?[]const u8 = null;
        var cur_scpdb: ?[]const u8 = null;
        var cur_local_db: bool = false;
        var cur_remote_dir: ?[]const u8 = null;
        var cur_includes = std.ArrayList([]const u8).empty;
        var cur_excludes = std.ArrayList([]const u8).empty;
        var cur_trigger_from: ?[]const u8 = null;
        var cur_trigger_to: ?[]const u8 = null;
        var cur_version_from: ?[]const u8 = null;
        var cur_version_to: ?[]const u8 = null;
        var cur_version_name: ?[]const u8 = null;
        var cur_check: CheckMode = .hash;
        var cur_no_db: bool = false;
        var cur_single_file: bool = false;

        var cur_dest_dir: ?[]const u8 = null;
        var cur_sources = std.ArrayList(LocalSource).empty;

        const pushFolder = struct {
            fn push(
                alloc: std.mem.Allocator,
                scpdb: *?[]const u8,
                local_db: bool,
                f_list: *std.ArrayList(Folder),
                l_dir: *?[]const u8,
                r_dir: *?[]const u8,
                inc: *std.ArrayList([]const u8),
                exc: *std.ArrayList([]const u8),
                t_from: *?[]const u8,
                t_to: *?[]const u8,
                v_from: *?[]const u8,
                v_to: *?[]const u8,
                v_name: *?[]const u8,
                check: CheckMode,
                no_db: bool,
                single_file: bool,
                line_no: usize,
            ) !void {
                // Take ownership of the section state and reset it *before*
                // deciding anything, so a skipped or incomplete section can
                // never leak its values (notably `scpdb`) into the next one.
                const local_dir = l_dir.*;
                const remote_dir = r_dir.*;
                const db = scpdb.*;
                const trigger_from = t_from.*;
                const trigger_to = t_to.*;
                const version_from = v_from.*;
                const version_to = v_to.*;
                const version_name = v_name.*;
                l_dir.* = null;
                r_dir.* = null;
                scpdb.* = null;
                t_from.* = null;
                t_to.* = null;
                v_from.* = null;
                v_to.* = null;
                v_name.* = null;
                const includes = try inc.toOwnedSlice(alloc);
                const excludes = try exc.toOwnedSlice(alloc);

                if (local_dir == null and remote_dir == null and includes.len == 0 and excludes.len == 0 and
                    trigger_to == null and version_to == null)
                {
                    // A `[folder]` section without the required directories is
                    // a configuration mistake. Reporting it is much better than
                    // silently dropping it (and its `scpdb` setting).
                    std.debug.print(
                        "Config error: [folder] section ending at line {d} has no local_dir/remote_dir; every [folder] needs both.\n",
                        .{line_no},
                    );
                    return error.IncompleteFolderSection;
                }

                try f_list.append(alloc, .{
                    .scpdb = db orelse try alloc.dupe(u8, ".scpdb"),
                    .local_db = local_db,
                    .local_dir = local_dir orelse try alloc.dupe(u8, "."),
                    .remote_dir = remote_dir orelse try alloc.dupe(u8, "."),
                    .include_patterns = includes,
                    .exclude_patterns = excludes,
                    .trigger_from = trigger_from,
                    .trigger_to = trigger_to,
                    .version_from = version_from,
                    .version_to = version_to,
                    .version_name = version_name,
                    .check = check,
                    .no_db = no_db,
                    .single_file = single_file,
                });
            }
        }.push;

        const pushLocalSource = struct {
            fn push(
                alloc: std.mem.Allocator,
                s_list: *std.ArrayList(LocalSource),
                l_dir: *?[]const u8,
                inc: *std.ArrayList([]const u8),
                exc: *std.ArrayList([]const u8),
            ) !void {
                if (l_dir.* == null and inc.items.len == 0 and exc.items.len == 0) return;
                try s_list.append(alloc, .{
                    .local_dir = l_dir.* orelse try alloc.dupe(u8, "."),
                    .include_patterns = try inc.toOwnedSlice(alloc),
                    .exclude_patterns = try exc.toOwnedSlice(alloc),
                });
                l_dir.* = null;
            }
        }.push;

        const pushLocalWorker = struct {
            fn push(
                alloc: std.mem.Allocator,
                w_list: *std.ArrayList(LocalCopyWorkerConfig),
                dest_dir: *?[]const u8,
                s_list: *std.ArrayList(LocalSource),
            ) !void {
                if (dest_dir.* == null and s_list.items.len == 0) return;
                try w_list.append(alloc, .{
                    .dest_dir = dest_dir.* orelse try alloc.dupe(u8, "."),
                    .sources = try s_list.toOwnedSlice(alloc),
                });
                dest_dir.* = null;
            }
        }.push;

        var lines = std.mem.splitScalar(u8, body, '\n');
        var line_no: usize = 0;
        while (lines.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            if (std.mem.eql(u8, trimmed, "[folder]")) {
                if (section == .folder or section == .file) try pushFolder(allocator, &cur_scpdb, cur_local_db, &folders, &cur_local_dir, &cur_remote_dir, &cur_includes, &cur_excludes, &cur_trigger_from, &cur_trigger_to, &cur_version_from, &cur_version_to, &cur_version_name, cur_check, cur_no_db, cur_single_file, line_no);
                if (section == .source) try pushLocalSource(allocator, &cur_sources, &cur_local_dir, &cur_includes, &cur_excludes);
                if (section == .local_folder) try pushLocalWorker(allocator, &local_copy_workers, &cur_dest_dir, &cur_sources);
                section = .folder;
                cur_single_file = false;
                cur_local_db = false;
                cur_check = .hash;
                cur_no_db = false;
                continue;
            }

            if (std.mem.eql(u8, trimmed, "[file]")) {
                if (section == .folder or section == .file) try pushFolder(allocator, &cur_scpdb, cur_local_db, &folders, &cur_local_dir, &cur_remote_dir, &cur_includes, &cur_excludes, &cur_trigger_from, &cur_trigger_to, &cur_version_from, &cur_version_to, &cur_version_name, cur_check, cur_no_db, cur_single_file, line_no);
                if (section == .source) try pushLocalSource(allocator, &cur_sources, &cur_local_dir, &cur_includes, &cur_excludes);
                if (section == .local_folder) try pushLocalWorker(allocator, &local_copy_workers, &cur_dest_dir, &cur_sources);
                section = .file;
                cur_single_file = true;
                cur_local_db = false;
                cur_check = .mtime_size;
                cur_no_db = true;
                continue;
            }

            if (std.mem.eql(u8, trimmed, "[local-folder]")) {
                if (section == .folder or section == .file) try pushFolder(allocator, &cur_scpdb, cur_local_db, &folders, &cur_local_dir, &cur_remote_dir, &cur_includes, &cur_excludes, &cur_trigger_from, &cur_trigger_to, &cur_version_from, &cur_version_to, &cur_version_name, cur_check, cur_no_db, cur_single_file, line_no);
                if (section == .source) try pushLocalSource(allocator, &cur_sources, &cur_local_dir, &cur_includes, &cur_excludes);
                if (section == .local_folder) try pushLocalWorker(allocator, &local_copy_workers, &cur_dest_dir, &cur_sources);
                section = .local_folder;
                cur_single_file = false;
                continue;
            }

            if (std.mem.eql(u8, trimmed, "[source]")) {
                if (section == .folder or section == .file) try pushFolder(allocator, &cur_scpdb, cur_local_db, &folders, &cur_local_dir, &cur_remote_dir, &cur_includes, &cur_excludes, &cur_trigger_from, &cur_trigger_to, &cur_version_from, &cur_version_to, &cur_version_name, cur_check, cur_no_db, cur_single_file, line_no);
                if (section == .source) try pushLocalSource(allocator, &cur_sources, &cur_local_dir, &cur_includes, &cur_excludes);
                section = .source;
                cur_single_file = false;
                continue;
            }

            if (std.mem.indexOf(u8, trimmed, "=")) |eq_pos| {
                const key = std.mem.trim(u8, trimmed[0..eq_pos], &std.ascii.whitespace);
                const raw_value = std.mem.trim(u8, trimmed[eq_pos + 1 ..], &std.ascii.whitespace);

                // ENV.VARNAME= lines are collected in pass 1; skip them here
                if (std.mem.startsWith(u8, key, "ENV.")) continue;

                // Per-folder settings are silently ignored at global scope, which
                // is a common trap in multi-folder configs (a single
                // `scpdb = ...` at the top then does nothing). Say so.
                if (section == .global) {
                    const folder_only = std.mem.eql(u8, key, "scpdb") or
                        std.mem.eql(u8, key, "local_db") or
                        std.mem.eql(u8, key, "no_db") or
                        std.mem.eql(u8, key, "check") or
                        std.mem.eql(u8, key, "local_dir") or
                        std.mem.eql(u8, key, "remote_dir") or
                        std.mem.eql(u8, key, "include") or
                        std.mem.eql(u8, key, "includes") or
                        std.mem.eql(u8, key, "exclude") or
                        std.mem.eql(u8, key, "excludes") or
                        std.mem.eql(u8, key, "trigger_from") or
                        std.mem.eql(u8, key, "trigger_to") or
                        std.mem.eql(u8, key, "dest_dir") or
                        std.mem.eql(u8, key, "local_file");
                    if (folder_only) {
                        std.debug.print(
                            "Config warning: '{s}' at line {d} only applies inside a [folder] section and is ignored here.\n",
                            .{ key, line_no },
                        );
                        continue;
                    }
                }

                // Expand ${VARNAME} placeholders; caller frees the owned result
                const value = try expandVars(allocator, raw_value, environ, cli_vars, &env_defaults);
                defer allocator.free(value);

                if (std.mem.eql(u8, key, "host") and config.host.len == 0) {
                    config.host = try allocator.dupe(u8, value);
                } else if (std.mem.eql(u8, key, "username") and config.username.len == 0) {
                    config.username = try allocator.dupe(u8, value);
                    if (config.verbose) std.debug.print("  Loaded username: {s}\n", .{config.username});
                } else if (std.mem.eql(u8, key, "password") and config.password.len == 0) {
                    config.password = try allocator.dupe(u8, value);
                    if (value.len > 0) {
                        std.debug.print(
                            "Warning: 'password' in the config file stores a secret in the file.\n" ++
                                "  Prefer password_file= <path>, SCP_PASSWORD_FILE, or key/agent auth.\n",
                            .{},
                        );
                    }
                } else if (std.mem.eql(u8, key, "password_file")) {
                    config.password_file = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "password_command")) {
                    config.password_command = try allocator.dupe(u8, value);
                } else if ((std.mem.eql(u8, key, "key_path") or std.mem.eql(u8, key, "key")) and config.key_path.len == 0) {
                    config.key_path = try path_util.expandHomeAndNormalize(allocator, environ, value);
                    if (config.verbose) std.debug.print("  Loaded key_path: {s}\n", .{config.key_path});
                } else if (std.mem.eql(u8, key, "passphrase") and config.passphrase.len == 0) {
                    config.passphrase = try allocator.dupe(u8, value);
                    if (value.len > 0) {
                        std.debug.print(
                            "Warning: 'passphrase' in the config file stores a secret in the file.\n" ++
                                "  Prefer passphrase_file= <path>, SCP_PASSPHRASE_FILE, or an SSH agent.\n",
                            .{},
                        );
                    }
                } else if (std.mem.eql(u8, key, "passphrase_file")) {
                    config.passphrase_file = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "passphrase_command")) {
                    config.passphrase_command = try allocator.dupe(u8, value);
                } else if (std.mem.eql(u8, key, "parallel_threads")) {
                    config.parallel_threads = try std.fmt.parseInt(usize, value, 10);
                } else if (std.mem.eql(u8, key, "watch_delay_ms")) {
                    config.watch_delay_ms = try std.fmt.parseInt(u64, value, 10);
                } else if (std.mem.eql(u8, key, "version_from")) {
                    if (section == .global) {
                        config.version_from = try path_util.expandHomeAndNormalize(allocator, environ, value);
                    } else if (section == .folder or section == .file) {
                        cur_version_from = try path_util.expandHomeAndNormalize(allocator, environ, value);
                    }
                } else if (std.mem.eql(u8, key, "version_to")) {
                    if (section == .global) {
                        config.version_to = try allocator.dupe(u8, value); // typically remote
                    } else if (section == .folder or section == .file) {
                        cur_version_to = try allocator.dupe(u8, value); // typically remote
                    }
                } else if (std.mem.eql(u8, key, "version_name")) {
                    if (section == .global) {
                        config.version_name = try allocator.dupe(u8, value);
                    } else if (section == .folder or section == .file) {
                        cur_version_name = try allocator.dupe(u8, value);
                    }
                } else if (std.mem.eql(u8, key, "compress")) {
                    config.compress = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes");
                } else if (std.mem.eql(u8, key, "watch_backend")) {
                    if (section != .global) continue;
                    if (std.mem.eql(u8, value, "nightwatch")) {
                        config.watch_backend = .nightwatch;
                    } else if (std.mem.eql(u8, value, "fsmeta")) {
                        config.watch_backend = .fsmeta;
                    } else {
                        return error.InvalidWatchBackend;
                    }
                } else if (std.mem.eql(u8, key, "fsmeta_socket")) {
                    if (section != .global) continue;
                    config.fsmeta_socket = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "cleanup")) {
                    config.cleanup = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes");
                } else if (std.mem.eql(u8, key, "dry_run")) {
                    config.dry_run = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes");
                } else if (std.mem.eql(u8, key, "exec_cmd") or std.mem.eql(u8, key, "exec")) {
                    config.exec_cmd = try allocator.dupe(u8, value);
                } else if (std.mem.eql(u8, key, "text_extensions")) {
                    for (config.text_extensions) |ext| allocator.free(ext);
                    allocator.free(config.text_extensions);
                    var ext_list = std.ArrayList([]const u8).empty;
                    var it = std.mem.tokenizeAny(u8, value, ", \t");
                    while (it.next()) |ext| try ext_list.append(allocator, try allocator.dupe(u8, ext));
                    config.text_extensions = try ext_list.toOwnedSlice(allocator);
                } else if (std.mem.eql(u8, key, "local_dir")) {
                    if (section != .folder and section != .source) continue;
                    cur_local_dir = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "local_file")) {
                    if (section != .file) continue;
                    const dir = std.fs.path.dirname(value) orelse ".";
                    const name = std.fs.path.basename(value);
                    cur_local_dir = try path_util.expandHomeAndNormalize(allocator, environ, dir);
                    try cur_includes.append(allocator, try allocator.dupe(u8, name));
                } else if (std.mem.eql(u8, key, "remote_dir")) {
                    if (section != .folder and section != .file) continue;
                    cur_remote_dir = try allocator.dupe(u8, value);
                } else if (std.mem.eql(u8, key, "dest_dir")) {
                    if (section != .local_folder) continue;
                    cur_dest_dir = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "scpdb")) {
                    if (section != .folder) continue;
                    cur_scpdb = try path_util.expandHomeAndNormalize(allocator, environ, value);
                } else if (std.mem.eql(u8, key, "include") or std.mem.eql(u8, key, "includes")) {
                    if (section != .folder and section != .source) continue;
                    var it = std.mem.tokenizeAny(u8, value, ", \t");
                    while (it.next()) |pat| try cur_includes.append(allocator, try allocator.dupe(u8, pat));
                } else if (std.mem.eql(u8, key, "exclude") or std.mem.eql(u8, key, "excludes")) {
                    if (section != .folder and section != .source) continue;
                    var it = std.mem.tokenizeAny(u8, value, ", \t");
                    while (it.next()) |pat| try cur_excludes.append(allocator, try allocator.dupe(u8, pat));
                } else if (std.mem.eql(u8, key, "local_db")) {
                    if (section == .folder) {
                        cur_local_db = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes");
                    }
                } else if (std.mem.eql(u8, key, "trigger_from")) {
                    if (section == .folder or section == .file) {
                        cur_trigger_from = try path_util.expandHomeAndNormalize(allocator, environ, value);
                    }
                } else if (std.mem.eql(u8, key, "trigger_to")) {
                    if (section == .folder or section == .file) {
                        cur_trigger_to = try allocator.dupe(u8, value);
                    }
                } else if (std.mem.eql(u8, key, "check")) {
                    if (section == .folder or section == .file) {
                        if (std.mem.eql(u8, value, "mtime_size")) {
                            cur_check = .mtime_size;
                        } else {
                            cur_check = .hash;
                        }
                    }
                } else if (std.mem.eql(u8, key, "no_db")) {
                    if (section == .folder or section == .file) {
                        cur_no_db = std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes");
                    }
                } else if (std.mem.eql(u8, key, "file_mode")) {
                    config.file_mode = try parseMode(value);
                } else if (std.mem.eql(u8, key, "dir_mode")) {
                    config.dir_mode = try parseMode(value);
                }
            }
        }

        if (section == .folder or section == .file) try pushFolder(allocator, &cur_scpdb, cur_local_db, &folders, &cur_local_dir, &cur_remote_dir, &cur_includes, &cur_excludes, &cur_trigger_from, &cur_trigger_to, &cur_version_from, &cur_version_to, &cur_version_name, cur_check, cur_no_db, cur_single_file, line_no);
        if (section == .source) try pushLocalSource(allocator, &cur_sources, &cur_local_dir, &cur_includes, &cur_excludes);
        if (section == .local_folder or section == .source) try pushLocalWorker(allocator, &local_copy_workers, &cur_dest_dir, &cur_sources);

        if (folders.items.len == 0 and local_copy_workers.items.len == 0) {
            return error.NoFoldersConfigured;
        }

        allocator.free(config.folders);
        config.folders = try folders.toOwnedSlice(allocator);

        allocator.free(config.local_copy_workers);
        config.local_copy_workers = try local_copy_workers.toOwnedSlice(allocator);
    }

    fn parseMode(value: []const u8) !u32 {
        if (value.len == 0) return 0;
        if (std.mem.startsWith(u8, value, "0o")) {
            return try std.fmt.parseInt(u32, value[2..], 8);
        } else if (std.mem.startsWith(u8, value, "0")) {
            return try std.fmt.parseInt(u32, value, 8);
        } else {
            return try std.fmt.parseInt(u32, value, 10);
        }
    }
};
