// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");
const listing = @import("folder_listing.zig");

fn file(name: []const u8) listing.Entry {
    return .{ .name = name, .is_dir = false };
}

fn dir(name: []const u8) listing.Entry {
    return .{ .name = name, .is_dir = true };
}

test "isHidden only treats a leading dot as hidden" {
    try std.testing.expect(listing.isHidden(".scpdb"));
    try std.testing.expect(listing.isHidden(".gitignore"));
    try std.testing.expect(!listing.isHidden("scpdb"));
    try std.testing.expect(!listing.isHidden("a.b"));
    try std.testing.expect(!listing.isHidden(""));
}

test "hasVisibleEntry ignores hidden entries" {
    try std.testing.expect(!listing.hasVisibleEntry(&[_]listing.Entry{}));
    try std.testing.expect(!listing.hasVisibleEntry(&[_]listing.Entry{
        file(".scpdb"),
        file(".gitignore"),
        dir(".git"),
    }));
    try std.testing.expect(listing.hasVisibleEntry(&[_]listing.Entry{
        file(".scpdb"),
        file("build.zig"),
    }));
    try std.testing.expect(listing.hasVisibleEntry(&[_]listing.Entry{
        file(".scpdb"),
        dir("src"),
    }));
}

test "render lists visible entries first and marks directories" {
    const entries = [_]listing.Entry{
        file("b.zig"),
        file("a.zig"),
        dir("sub"),
        file(".scpdb"),
        file(".gitignore"),
    };
    const out = try listing.render(std.testing.allocator, &entries);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a.zig, b.zig, sub/, .gitignore, .scpdb", out);
}

test "render reports an empty folder" {
    const out = try listing.render(std.testing.allocator, &[_]listing.Entry{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("(no direct entries)", out);
}

test "render summarizes entries past the limit" {
    const count = listing.max_listed + 5;
    var entries: [count]listing.Entry = undefined;
    var name_bufs: [count][8]u8 = undefined;
    for (0..count) |i| {
        const name = std.fmt.bufPrint(&name_bufs[i], "f{d:0>3}", .{i}) catch unreachable;
        entries[i] = file(name);
    }

    const out = try listing.render(std.testing.allocator, &entries);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, ", ... and 5 more"));
    try std.testing.expect(std.mem.startsWith(u8, out, "f000, f001, f002"));
    try std.testing.expect(std.mem.indexOf(u8, out, "f059") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "f060") == null);
}
