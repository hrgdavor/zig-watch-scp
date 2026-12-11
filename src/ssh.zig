// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const path_util = @import("path_util.zig");
const console = @import("console.zig");

pub const SshSession = struct {
    session: *c.LIBSSH2_SESSION,
    sock: c.libssh2_socket_t,
    allocator: std.mem.Allocator,
    io: std.Io,
    sftp: ?*c.LIBSSH2_SFTP,
    file_mode: u32,
    dir_mode: u32,
    /// Directories already created on the remote host during this session, so
    /// an upload of N files in one directory makes one mkdir chain, not N.
    created_dirs: std.StringHashMap(void),

    /// Serializes connect + handshake + authentication. libssh2's mbedTLS
    /// backend uses one process-global DRBG for handshake-time public-key
    /// operations (RSA/ECDSA key agreement, signing), so two logins must not
    /// overlap. Packet padding is guarded separately by the vendored
    /// `third_party/libssh2/crypto.c`, which is what allows the data transfer
    /// phase to run in parallel again.
    pub var connect_mutex = std.Io.Mutex.init;
    pub const FileInfo = struct { size: u64, mtime: i64 }; // mtime in milliseconds since epoch

    pub fn libInit() !void {
        if (builtin.os.tag == .windows) {
            var wsaData: c.WSADATA = undefined;
            if (c.WSAStartup(0x0202, &wsaData) != 0) {
                return error.LibsshInitFailed;
            }
        }
        if (c.libssh2_init(0) != 0) {
            if (builtin.os.tag == .windows) _ = c.WSACleanup();
            return error.LibsshInitFailed;
        }
    }

    pub fn libExit() void {
        c.libssh2_exit();
        if (builtin.os.tag == .windows) {
            _ = c.WSACleanup();
        }
    }

    pub fn printLastError(session: *c.LIBSSH2_SESSION, prefix: []const u8) void {
        var errmsg: [*c]u8 = null;
        var errmsg_len: c_int = 0;
        const err_code = c.libssh2_session_last_error(session, &errmsg, &errmsg_len, 1);
        if (errmsg_len > 0 and errmsg != null) {
            std.debug.print("{s}: libssh2 error ({}): {s}\n", .{ prefix, err_code, errmsg[0..@intCast(errmsg_len)] });
        } else {
            std.debug.print("{s}: libssh2 error ({})\n", .{ prefix, err_code });
        }
    }

    /// Close a raw socket, platform-appropriate.
    fn closeSock(sock: c.libssh2_socket_t) void {
        if (builtin.os.tag == .windows) {
            _ = c.closesocket(sock);
        } else {
            _ = c.close(sock);
        }
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        host: []const u8,
        username: []const u8,
        password: []const u8,
        key_path: []const u8,
        passphrase: []const u8,
        compress: bool,
        file_mode: u32,
        dir_mode: u32,
        verbose: bool,
    ) !SshSession {
        // Serialize logins: the mbedTLS backend shares one DRBG for the
        // handshake's public-key work. Data transfers may run in parallel
        // because packet padding is locked by third_party/libssh2/crypto.c.
        try connect_mutex.lock(io);
        defer connect_mutex.unlock(io);

        // Note: libssh2_init should be called once in main() for thread safety
        // if (c.libssh2_init(0) != 0) {
        //     return error.LibsshInitFailed;
        // }

        // Parse host and port
        var host_str = host;
        var port: u16 = 22;
        if (std.mem.indexOf(u8, host, ":")) |colon_pos| {
            host_str = host[0..colon_pos];
            port = try std.fmt.parseInt(u16, host[colon_pos + 1 ..], 10);
        }

        // Null-terminate host and port strings for getaddrinfo
        const host_z = try allocator.dupeSentinel(u8, host_str, 0);
        defer allocator.free(host_z);
        var port_buf: [8]u8 = undefined;
        const port_s = try std.fmt.bufPrintSentinel(&port_buf, "{}", .{port}, 0);

        // Resolve hostname and create TCP socket via C getaddrinfo
        var hints = std.mem.zeroes(c.addrinfo);
        hints.ai_family = c.AF_INET;
        hints.ai_socktype = c.SOCK_STREAM;
        var res: [*c]c.addrinfo = null;
        if (c.getaddrinfo(host_z.ptr, port_s.ptr, &hints, &res) != 0) {
            return error.HostNotFound;
        }
        defer c.freeaddrinfo(res);

        const first = res orelse return error.HostNotFound;
        const sock = c.socket(first.*.ai_family, first.*.ai_socktype, first.*.ai_protocol);
        // Check for invalid socket (INVALID_SOCKET on Windows, -1 on POSIX)
        const invalid: c.libssh2_socket_t = if (builtin.os.tag == .windows)
            @bitCast(~@as(usize, 0))
        else
            @as(c_int, -1);
        if (sock == invalid) return error.SocketCreationFailed;
        errdefer closeSock(sock);

        // Connect
        if (c.connect(sock, first.*.ai_addr, @intCast(first.*.ai_addrlen)) != 0) {
            return error.ConnectionFailed;
        }

        // Create SSH session
        const session = c.libssh2_session_init_ex(null, null, null, null) orelse return error.SessionInitFailed;
        errdefer _ = c.libssh2_session_free(session);

        // Set blocking mode
        c.libssh2_session_set_blocking(session, 1);

        // Perform handshake (sock is already c.libssh2_socket_t)
        if (c.libssh2_session_handshake(session, sock) != 0) {
            printLastError(session, "Handshake failed");
            return error.HandshakeFailed;
        }

        // Enable compression if requested
        if (compress) {
            _ = c.libssh2_session_flag(session, c.LIBSSH2_FLAG_COMPRESS, 1);
        }

        // Authenticate
        const username_z = try allocator.dupeSentinel(u8, username, 0);
        defer allocator.free(username_z);

        // Attempt agent authentication first
        if (verbose) std.debug.print("Attempting SSH agent authentication for user '{s}'...\n", .{username});
        if (tryAgentAuth(session, username)) {
            if (verbose) std.debug.print("SSH agent authentication successful!\n", .{});
            return SshSession{
                .session = session,
                .sock = sock,
                .allocator = allocator,
                .io = io,
                .sftp = null,
                .file_mode = file_mode,
                .dir_mode = dir_mode,
                .created_dirs = std.StringHashMap(void).init(allocator),
            };
        }

        if (key_path.len > 0) {
            const expanded_path = try path_util.expandHomeAndNormalize(allocator, environ, key_path);
            defer allocator.free(expanded_path);

            const key_path_z = try allocator.dupeSentinel(u8, expanded_path, 0);
            defer allocator.free(key_path_z);
            if (builtin.os.tag == .windows) {
                for (key_path_z) |*char| {
                    if (char.* == '/') char.* = '\\';
                }
            }

            // Try to use .pub file if it exists, otherwise pass null to let libssh2 derive it
            const is_ppk = std.mem.endsWith(u8, key_path, ".ppk");

            if (is_ppk) {
                std.debug.print("Error: PuTTY Private Key (.ppk) files are not supported directly.\n", .{});
                std.debug.print("Please convert your key to OpenSSH format using PuTTYgen:\n", .{});
                std.debug.print("  puttygen \"{s}\" -O private-openssh -o \"{s}.pem\"\n", .{ key_path, key_path[0 .. key_path.len - 4] });
                std.debug.print("Then update your config to use the new .pem file.\n", .{});
                return error.PpkNotSupported;
            }

            if (verbose) {
                std.debug.print("libssh2 version: {s}\n", .{c.libssh2_version(0)});
                std.debug.print("Trying Key File authentication for user '{s}' with key '{s}'\n", .{ username, key_path_z });
            }

            // Verify file accessibility
            std.Io.Dir.accessAbsolute(io, key_path_z, .{}) catch |err| {
                if (verbose) std.debug.print("Error: Cannot access private key file {s}: {s}\n", .{ key_path_z, @errorName(err) });
                return error.KeyReadFailed;
            };

            // Check for .pub file and read its content
            var pub_key_path_z: ?[:0]u8 = null;
            var pub_key_content: ?[]u8 = null;
            const pub_key_path = try std.fmt.allocPrint(allocator, "{s}.pub", .{key_path_z});
            defer allocator.free(pub_key_path);
            if (std.Io.Dir.accessAbsolute(io, pub_key_path, .{})) |_| {
                pub_key_path_z = try allocator.dupeSentinel(u8, pub_key_path, 0);
                pub_key_content = std.Io.Dir.cwd().readFileAlloc(io, pub_key_path, allocator, std.Io.Limit.limited(4096)) catch null;
                if (verbose) std.debug.print("Found and read public key file: {s}\n", .{pub_key_path});
            } else |_| {
                if (verbose) std.debug.print("No .pub file found at {s}\n", .{pub_key_path});
            }
            defer if (pub_key_path_z) |p| allocator.free(p);
            defer if (pub_key_content) |c_val| allocator.free(c_val);

            const passphrase_z = if (passphrase.len > 0) try allocator.dupeSentinel(u8, passphrase, 0) else null;
            defer if (passphrase_z) |p| allocator.free(p);
            const passphrase_ptr = if (passphrase_z) |p| p.ptr else null;

            // Attempt public key authentication from file
            // First try with NULL for public key path, letting libssh2 derive it from the private key.
            // This is more reliable for modern OpenSSH/PEM formats and avoids mismatches with .pub files.
            if (verbose) std.debug.print("Trying public key authentication (fromfile_ex, pubkey=NULL)...\n", .{});
            var auth_result = c.libssh2_userauth_publickey_fromfile_ex(
                session,
                username_z.ptr,
                @intCast(username.len),
                null,
                key_path_z.ptr,
                passphrase_ptr,
            );

            if (auth_result != 0) {
                if (verbose) printLastError(session, "  - Result with pubkey=NULL");
                if (pub_key_path_z) |p| {
                    if (verbose) std.debug.print("Trying with .pub file: {s}\n", .{p});
                    auth_result = c.libssh2_userauth_publickey_fromfile_ex(
                        session,
                        username_z.ptr,
                        @intCast(username.len),
                        p.ptr,
                        key_path_z.ptr,
                        passphrase_ptr,
                    );
                    if (auth_result != 0) {
                        if (verbose) printLastError(session, "  - Result with .pub file");
                    }
                }
            }

            if (auth_result != 0) {
                if (verbose) {
                    std.debug.print("fromfile_ex result: {} / 0x{X}\n", .{ auth_result, @as(u32, @bitCast(auth_result)) });
                    printLastError(session, "Public key auth (file) failed");
                }

                // Try frommemory as fallback
                if (verbose) std.debug.print("Trying public key authentication (frommemory, pubkey=NULL)...\n", .{});
                const priv_key_raw = std.Io.Dir.cwd().readFileAlloc(io, key_path_z, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
                    std.debug.print("Error reading private key file: {s}\n", .{@errorName(err)});
                    return error.KeyReadFailed;
                };
                defer allocator.free(priv_key_raw);
                const pub_key_raw = if (pub_key_path_z) |p| std.Io.Dir.cwd().readFileAlloc(io, p, allocator, std.Io.Limit.limited(1024 * 1024)) catch null else null;
                defer if (pub_key_raw) |pr| allocator.free(pr);

                auth_result = c.libssh2_userauth_publickey_frommemory(
                    session,
                    username_z.ptr,
                    @intCast(username.len),
                    null,
                    0,
                    priv_key_raw.ptr,
                    @intCast(priv_key_raw.len),
                    passphrase_ptr,
                );

                if (auth_result != 0) {
                    if (verbose) printLastError(session, "  - Result frommemory with pubkey=NULL");
                    if (pub_key_raw) |pkr| {
                        if (verbose) std.debug.print("Trying with .pub content\n", .{});
                        auth_result = c.libssh2_userauth_publickey_frommemory(
                            session,
                            username_z.ptr,
                            @intCast(username.len),
                            pkr.ptr,
                            pkr.len,
                            priv_key_raw.ptr,
                            @intCast(priv_key_raw.len),
                            passphrase_ptr,
                        );
                        if (auth_result != 0) {
                            if (verbose) printLastError(session, "  - Result frommemory with .pub content");
                        }
                    }
                }
            }
            if (auth_result == 0) {
                if (verbose) std.debug.print("Key-based authentication successful!\n", .{});
                return SshSession{
                    .session = session,
                    .sock = sock,
                    .allocator = allocator,
                    .io = io,
                    .sftp = null,
                    .file_mode = file_mode,
                    .dir_mode = dir_mode,
                    .created_dirs = std.StringHashMap(void).init(allocator),
                };
            }

            if (verbose) {
                std.debug.print("All key-based authentication failed (final result: {} / 0x{X})\n", .{ auth_result, @as(u32, @bitCast(auth_result)) });
                printLastError(session, "Key-based auth failed");
            }
        }

        // Fall back to password auth
        if (password.len > 0) {
            if (verbose) std.debug.print("Trying password authentication...\n", .{});
            const password_z = try allocator.dupeSentinel(u8, password, 0);
            defer allocator.free(password_z);

            if (c.libssh2_userauth_password_ex(
                session,
                username_z.ptr,
                @intCast(username.len),
                password_z.ptr,
                @intCast(password.len),
                null,
            ) == 0) {
                if (verbose) std.debug.print("Password authentication successful!\n", .{});
                return SshSession{
                    .session = session,
                    .sock = sock,
                    .allocator = allocator,
                    .io = io,
                    .sftp = null,
                    .file_mode = file_mode,
                    .dir_mode = dir_mode,
                    .created_dirs = std.StringHashMap(void).init(allocator),
                };
            }
            printLastError(session, "Password authentication failed");
        }
        return error.AuthenticationFailed;
    }

    pub fn deinit(self: *SshSession) void {
        if (self.sftp) |sftp| {
            _ = c.libssh2_sftp_shutdown(sftp);
            self.sftp = null;
        }
        var dir_it = self.created_dirs.keyIterator();
        while (dir_it.next()) |key| self.allocator.free(key.*);
        self.created_dirs.deinit();
        _ = c.libssh2_session_disconnect(self.session, "Finished");
        _ = c.libssh2_session_free(self.session);
        closeSock(self.sock);
        // Note: libssh2_exit should be called once at the end of main()
        // c.libssh2_exit();
    }

    fn getSftp(self: *SshSession) !*c.LIBSSH2_SFTP {
        if (self.sftp) |sftp| return sftp;
        const sftp = c.libssh2_sftp_init(self.session) orelse return error.SftpInitFailed;
        self.sftp = sftp;
        return sftp;
    }

    /// Download a file from remote server
    pub fn downloadFile(self: *SshSession, remote_path: []const u8, local_path: []const u8) !void {
        const sftp = try self.getSftp();

        const remote_path_z = try self.allocator.dupeSentinel(u8, remote_path, 0);
        defer self.allocator.free(remote_path_z);

        const remote_file = c.libssh2_sftp_open_ex(
            sftp,
            remote_path_z.ptr,
            @intCast(remote_path.len),
            c.LIBSSH2_FXF_READ,
            0,
            c.LIBSSH2_SFTP_OPENFILE,
        ) orelse {
            const err_code = c.libssh2_sftp_last_error(sftp);
            // SSH_FX_NO_SUCH_FILE (2) is a normal outcome for an optional file
            // such as a first-run checksum database; only real failures deserve
            // a scary message.
            if (err_code == 2) {
                std.debug.print("Remote file not found: {s}\n", .{remote_path});
            } else {
                std.debug.print("CRITICAL: Failed to open remote file '{s}' for reading. SFTP error code: {}\n", .{ remote_path, err_code });
            }
            return error.RemoteFileOpenFailed;
        };
        defer _ = c.libssh2_sftp_close(remote_file);

        const local_file = try std.Io.Dir.cwd().createFile(self.io, local_path, .{});
        defer local_file.close(self.io);

        var write_buf: [8192]u8 = undefined;
        var local_writer = local_file.writer(self.io, &write_buf);

        var buffer: [8192]u8 = undefined;
        while (true) {
            const bytes_read = c.libssh2_sftp_read(remote_file, &buffer, buffer.len);
            if (bytes_read < 0) {
                return error.ReadFailed;
            }
            if (bytes_read == 0) break;

            try local_writer.interface.writeAll(buffer[0..@intCast(bytes_read)]);
        }
        try local_writer.interface.flush();
    }

    /// Get remote file information (size and mtime)
    pub fn getFileInfo(self: *SshSession, path: []const u8) !?FileInfo {
        const sftp = try self.getSftp();
        const path_z = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(path_z);

        var attrs: c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
        if (c.libssh2_sftp_stat_ex(sftp, path_z.ptr, @intCast(path.len), c.LIBSSH2_SFTP_STAT, &attrs) != 0) {
            return null;
        }

        var res = FileInfo{ .size = 0, .mtime = 0 };
        if ((attrs.flags & c.LIBSSH2_SFTP_ATTR_SIZE) != 0) {
            res.size = attrs.filesize;
        }
        if ((attrs.flags & c.LIBSSH2_SFTP_ATTR_ACMODTIME) != 0) {
            // SFTP mtime is in seconds; multiply by 1000 to match local stat (ms)
            res.mtime = @as(i64, @intCast(attrs.mtime)) * 1000;
        }
        return res;
    }

    /// Upload a file to remote server
    pub fn uploadFile(self: *SshSession, local_path: []const u8, remote_path: []const u8, simple_log: bool) !void {
        const stat = try std.Io.Dir.cwd().statFile(self.io, local_path, .{});
        const size = stat.size;
        const local_file = try std.Io.Dir.cwd().openFile(self.io, local_path, .{});
        defer local_file.close(self.io);

        var read_buf: [32768]u8 = undefined;
        var file_reader = local_file.reader(self.io, &read_buf);
        return self.uploadFromReader(&file_reader.interface, size, remote_path, simple_log);
    }

    /// Upload a buffer to remote server
    pub fn uploadBuffer(self: *SshSession, data: []const u8, remote_path: []const u8, simple_log: bool) !void {
        const sftp = try self.getSftp();
        const remote_path_z = try self.allocator.dupeSentinel(u8, remote_path, 0);
        defer self.allocator.free(remote_path_z);

        const remote_file = c.libssh2_sftp_open_ex(
            sftp,
            remote_path_z.ptr,
            @intCast(remote_path.len),
            c.LIBSSH2_FXF_WRITE | c.LIBSSH2_FXF_CREAT | c.LIBSSH2_FXF_TRUNC,
            @intCast(self.file_mode),
            c.LIBSSH2_SFTP_OPENFILE,
        ) orelse {
            const err_code = c.libssh2_sftp_last_error(sftp);
            std.debug.print("CRITICAL: Failed to open remote file '{s}' for writing. SFTP error code: {}\n", .{ remote_path, err_code });
            return error.RemoteFileOpenFailed;
        };
        defer _ = c.libssh2_sftp_close(remote_file);

        var offset: usize = 0;
        while (offset < data.len) {
            const bytes_written = c.libssh2_sftp_write(
                remote_file,
                data[offset..].ptr,
                data.len - offset,
            );
            if (bytes_written < 0) return error.WriteFailed;
            if (bytes_written == 0) continue;
            offset += @intCast(bytes_written);
        }
        _ = simple_log;
    }

    fn uploadFromReader(self: *SshSession, reader: *std.Io.Reader, size: u64, remote_path: []const u8, simple_log: bool) !void {
        const sftp = try self.getSftp();

        const remote_path_z = try self.allocator.dupeSentinel(u8, remote_path, 0);
        defer self.allocator.free(remote_path_z);

        const remote_file = c.libssh2_sftp_open_ex(
            sftp,
            remote_path_z.ptr,
            @intCast(remote_path.len),
            c.LIBSSH2_FXF_WRITE | c.LIBSSH2_FXF_CREAT | c.LIBSSH2_FXF_TRUNC,
            @intCast(self.file_mode),
            c.LIBSSH2_SFTP_OPENFILE,
        ) orelse {
            const err_code = c.libssh2_sftp_last_error(sftp);
            std.debug.print("CRITICAL: Failed to open remote file '{s}' for writing. SFTP error code: {}\n", .{ remote_path, err_code });
            if (err_code == c.LIBSSH2_FX_NO_SUCH_FILE) {
                std.debug.print("HINT: This usually means the parent directory does not exist or you don't have permission to create it.\n", .{});
            }
            return error.RemoteFileOpenFailed;
        };
        var closed = false;
        defer {
            if (!closed) _ = c.libssh2_sftp_close(remote_file);
        }

        var chunk: [32768]u8 = undefined;
        var total_written: usize = 0;
        var last_progress: usize = 0;

        while (total_written < size) {
            var slices = [1][]u8{chunk[0..]};
            const bytes_read = reader.readVec(slices[0..]) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (bytes_read == 0) break;

            var written: usize = 0;
            while (written < bytes_read) {
                const bytes_written = c.libssh2_sftp_write(
                    remote_file,
                    chunk[written..].ptr,
                    bytes_read - written,
                );
                if (bytes_written < 0) return error.WriteFailed;
                if (bytes_written == 0) continue;
                written += @intCast(bytes_written);
            }
            total_written += bytes_read;

            // Large-file progress: a transient line in interactive mode, and
            // nothing at all for scripts and piped logs.
            if (!simple_log and total_written - last_progress > 1024 * 1024) {
                console.temp("  {s}: {d}%", .{ remote_path, (total_written * 100) / size });
                last_progress = total_written;
            }
        }

        // The remote file is only complete once the handle is closed, and a
        // file that shrank while it was read must not be reported as synced:
        // the checksum database would then skip it on every later run.
        closed = true;
        const close_rc = c.libssh2_sftp_close(remote_file);
        if (total_written != size) {
            std.debug.print(
                "Warning: {s} changed while it was uploaded ({} of {} bytes); it will be retried.\n",
                .{ remote_path, total_written, size },
            );
            return error.UploadIncomplete;
        }
        if (close_rc != 0) {
            std.debug.print(
                "Warning: closing {s} failed (libssh2 error {}); it will be retried.\n",
                .{ remote_path, close_rc },
            );
            return error.UploadCloseFailed;
        }
    }

    /// List all files in a remote directory recursively
    pub fn listRemoteFilesRecursive(self: *SshSession, allocator: std.mem.Allocator, remote_path: []const u8) ![]const []const u8 {
        const sftp = try self.getSftp();

        var files = std.ArrayList([]const u8).empty;
        errdefer {
            for (files.items) |f| allocator.free(f);
            files.deinit(allocator);
        }

        var dir_stack = std.ArrayList([]const u8).empty;
        defer {
            for (dir_stack.items) |d| allocator.free(d);
            dir_stack.deinit(allocator);
        }

        try dir_stack.append(allocator, try allocator.dupe(u8, remote_path));

        while (dir_stack.items.len > 0) {
            const current_dir = dir_stack.items[dir_stack.items.len - 1];
            dir_stack.items.len -= 1;
            defer allocator.free(current_dir);

            const current_dir_z = try allocator.dupeSentinel(u8, current_dir, 0);
            defer allocator.free(current_dir_z);

            const handle = c.libssh2_sftp_open_ex(
                sftp,
                current_dir_z.ptr,
                @intCast(current_dir.len),
                0,
                0,
                c.LIBSSH2_SFTP_OPENDIR,
            ) orelse {
                // If it's not a directory or doesn't exist, just continue
                continue;
            };
            defer _ = c.libssh2_sftp_close(handle);

            var buffer: [512]u8 = undefined;
            var attrs: c.LIBSSH2_SFTP_ATTRIBUTES = undefined;

            while (true) {
                const res = c.libssh2_sftp_readdir_ex(
                    handle,
                    &buffer,
                    buffer.len,
                    null,
                    0,
                    &attrs,
                );

                if (res <= 0) break;

                const name = buffer[0..@intCast(res)];
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

                var full_path = std.ArrayList(u8).empty;
                defer full_path.deinit(allocator);

                try full_path.appendSlice(allocator, current_dir);
                if (current_dir.len > 0 and current_dir[current_dir.len - 1] != '/') {
                    try full_path.append(allocator, '/');
                }
                try full_path.appendSlice(allocator, name);

                if ((attrs.flags & c.LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 and (attrs.permissions & c.LIBSSH2_SFTP_S_IFDIR) != 0) {
                    try dir_stack.append(allocator, try full_path.toOwnedSlice(allocator));
                } else {
                    try files.append(allocator, try full_path.toOwnedSlice(allocator));
                }
            }
        }

        return try files.toOwnedSlice(allocator);
    }

    pub const RemoteDirEntry = struct {
        name: []const u8,
        is_dir: bool,
    };

    /// List the entries directly inside a remote directory (no recursion).
    ///
    /// A synchronization that found nothing to upload uses this to show what
    /// the server folder actually contains. Names are owned by the caller;
    /// free the result with `freeRemoteDirEntries`.
    pub fn listRemoteDir(
        self: *SshSession,
        allocator: std.mem.Allocator,
        remote_path: []const u8,
    ) ![]const RemoteDirEntry {
        const sftp = try self.getSftp();

        var entries = std.ArrayList(RemoteDirEntry).empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit(allocator);
        }

        const dir_z = try allocator.dupeSentinel(u8, remote_path, 0);
        defer allocator.free(dir_z);

        const handle = c.libssh2_sftp_open_ex(
            sftp,
            dir_z.ptr,
            @intCast(remote_path.len),
            0,
            0,
            c.LIBSSH2_SFTP_OPENDIR,
        ) orelse return error.RemoteDirOpenFailed;
        defer _ = c.libssh2_sftp_close(handle);

        var buffer: [512]u8 = undefined;
        var attrs: c.LIBSSH2_SFTP_ATTRIBUTES = undefined;

        while (true) {
            const res = c.libssh2_sftp_readdir_ex(
                handle,
                &buffer,
                buffer.len,
                null,
                0,
                &attrs,
            );
            if (res <= 0) break;

            const name = buffer[0..@intCast(res)];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const is_dir = (attrs.flags & c.LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 and
                (attrs.permissions & c.LIBSSH2_SFTP_S_IFDIR) != 0;
            try entries.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .is_dir = is_dir,
            });
        }

        return entries.toOwnedSlice(allocator);
    }

    pub fn freeRemoteDirEntries(
        allocator: std.mem.Allocator,
        entries: []const RemoteDirEntry,
    ) void {
        for (entries) |entry| allocator.free(entry.name);
        allocator.free(@constCast(entries));
    }

    /// Remove a remote file
    pub fn removeRemoteFile(self: *SshSession, remote_path: []const u8) !void {
        const sftp = try self.getSftp();
        const remote_path_z = try self.allocator.dupeSentinel(u8, remote_path, 0);
        defer self.allocator.free(remote_path_z);

        if (c.libssh2_sftp_unlink_ex(sftp, remote_path_z.ptr, @intCast(remote_path.len)) != 0) {
            const err_code = c.libssh2_sftp_last_error(sftp);
            std.debug.print("CRITICAL: Failed to remove remote file '{s}'. SFTP error code: {}\n", .{ remote_path, err_code });
            return error.RemoteDeleteFailed;
        }
    }

    /// Rename a remote file (used for atomic database checkpoint writes).
    pub fn renameRemoteFile(self: *SshSession, old_path: []const u8, new_path: []const u8) !void {
        const sftp = try self.getSftp();
        const old_path_z = try self.allocator.dupeSentinel(u8, old_path, 0);
        defer self.allocator.free(old_path_z);
        const new_path_z = try self.allocator.dupeSentinel(u8, new_path, 0);
        defer self.allocator.free(new_path_z);

        // OpenSSH's standard SFTP rename refuses to replace an existing file.
        // The posix-rename extension is the atomic overwrite operation.
        if (c.libssh2_sftp_posix_rename_ex(
            sftp,
            old_path_z.ptr,
            @intCast(old_path.len),
            new_path_z.ptr,
            @intCast(new_path.len),
        ) == 0) return;

        const posix_err = c.libssh2_sftp_last_error(sftp);

        // Fallback for servers that support overwrite via plain rename.
        if (c.libssh2_sftp_rename_ex(
            sftp,
            old_path_z.ptr,
            @intCast(old_path.len),
            new_path_z.ptr,
            @intCast(new_path.len),
            c.LIBSSH2_SFTP_RENAME_OVERWRITE,
        ) == 0) return;

        const err_code = c.libssh2_sftp_last_error(sftp);
        std.debug.print(
            "Warning: Failed to rename remote file '{s}' to '{s}'. SFTP error code: {} (posix-rename: {})\n",
            .{ old_path, new_path, err_code, posix_err },
        );
        return error.RemoteRenameFailed;
    }

    /// Remove a remote directory
    pub fn removeRemoteDir(self: *SshSession, remote_path: []const u8) !void {
        const sftp = try self.getSftp();
        const remote_path_z = try self.allocator.dupeSentinel(u8, remote_path, 0);
        defer self.allocator.free(remote_path_z);

        if (c.libssh2_sftp_rmdir_ex(sftp, remote_path_z.ptr, @intCast(remote_path.len)) != 0) {
            const err_code = c.libssh2_sftp_last_error(sftp);
            std.debug.print("CRITICAL: Failed to remove remote directory '{s}'. SFTP error code: {}\n", .{ remote_path, err_code });
            return error.RemoteDeleteFailed;
        }
    }

    /// Create remote directory (recursive)
    pub fn createRemoteDir(self: *SshSession, remote_path: []const u8) !void {
        const sftp = try self.getSftp();

        // Normalize slashes
        const normalized = try self.allocator.dupe(u8, remote_path);
        defer self.allocator.free(normalized);
        std.mem.replaceScalar(u8, normalized, '\\', '/');

        // A sync uploads many files into the same directory. Remember the
        // directories created in this session so each one is only walked once;
        // without this every file costs one SFTP mkdir per path component.
        if (self.created_dirs.contains(normalized)) return;

        var it = std.mem.splitScalar(u8, normalized, '/');
        var current_path = std.ArrayList(u8).empty;
        defer current_path.deinit(self.allocator);

        if (normalized.len > 0 and normalized[0] == '/') {
            try current_path.append(self.allocator, '/');
        }

        while (it.next()) |part| {
            if (part.len == 0) continue;

            if (current_path.items.len > 0 and current_path.items[current_path.items.len - 1] != '/') {
                try current_path.append(self.allocator, '/');
            }
            try current_path.appendSlice(self.allocator, part);

            // Create a temporary null-terminated string for this path component
            const path_z = try self.allocator.dupeSentinel(u8, current_path.items, 0);
            defer self.allocator.free(path_z);

            // Some SFTP servers treat a mode of 0 as literal 000 permissions when creating
            // a directory. Use a safe default here so the directory is writable while
            // still allowing the server's umask/ACLs to restrict access further.
            _ = c.libssh2_sftp_mkdir_ex(
                sftp,
                path_z.ptr,
                @intCast(path_z.len),
                @intCast(self.dir_mode),
            );
        }

        const cached = try self.allocator.dupe(u8, normalized);
        self.created_dirs.put(cached, {}) catch self.allocator.free(cached);
    }

    /// Execute a remote command and print its output
    pub fn exec(self: *SshSession, command: []const u8) !void {
        const channel = c.libssh2_channel_open_ex(self.session, "session", @intCast("session".len), c.LIBSSH2_CHANNEL_WINDOW_DEFAULT, c.LIBSSH2_CHANNEL_PACKET_DEFAULT, null, 0) orelse return error.ChannelOpenFailed;
        defer _ = c.libssh2_channel_free(channel);

        const command_z = try self.allocator.dupeSentinel(u8, command, 0);
        defer self.allocator.free(command_z);

        if (c.libssh2_channel_process_startup(channel, "exec", @intCast("exec".len), command_z.ptr, @intCast(command.len)) != 0) {
            return error.ChannelExecFailed;
        }

        std.debug.print("Executing: {s}\n", .{command});

        while (true) {
            var buffer: [4096]u8 = undefined;
            const rc = c.libssh2_channel_read_ex(channel, 0, &buffer, buffer.len);
            if (rc < 0) return error.ChannelReadFailed;
            if (rc == 0) break;
            std.debug.print("{s}", .{buffer[0..@intCast(rc)]});
        }

        _ = c.libssh2_channel_send_eof(channel);
        _ = c.libssh2_channel_wait_eof(channel);
        _ = c.libssh2_channel_wait_closed(channel);
    }
};

fn tryAgentAuth(session: *c.LIBSSH2_SESSION, username: []const u8) bool {
    const agent = c.libssh2_agent_init(session) orelse return false;
    defer {
        _ = c.libssh2_agent_disconnect(agent);
        c.libssh2_agent_free(agent);
    }

    if (c.libssh2_agent_connect(agent) != 0) return false;
    if (c.libssh2_agent_list_identities(agent) != 0) return false;

    const username_z = std.heap.c_allocator.dupeSentinel(u8, username, 0) catch return false;
    defer std.heap.c_allocator.free(username_z);

    var prev_identity: ?*c.libssh2_agent_publickey = null;
    while (true) {
        var identity: [*c]c.libssh2_agent_publickey = null;
        const rc = c.libssh2_agent_get_identity(agent, &identity, prev_identity);
        if (rc == 1) break; // end of list
        if (rc < 0) return false;

        if (c.libssh2_agent_userauth(agent, username_z.ptr, identity) == 0) return true;
        prev_identity = identity;
    }

    return false;
}
