// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
const std = @import("std");

/// One entry directly inside a synchronized folder.
///
/// A "did the files disappear?" check only needs the immediate children of a
/// folder: it must stay cheap (no second walk of a build tree) and its output
/// must fit in a log.
pub const Entry = struct {
    name: []const u8,
    is_dir: bool,
};

/// Names shown in one listing line before the rest is summarized.
pub const max_listed: usize = 60;

/// `del *` and `rm *` do not match names that start with a dot, which is how a
/// `.scpdb` (and a `.gitignore`, and a `.git` directory) survives a "delete
/// everything". Such a hidden entry is not content the user expects to sync.
pub fn isHidden(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

/// True when at least one direct entry is not hidden, that is, the folder
/// still holds something the user would recognize as its content.
pub fn hasVisibleEntry(entries: []const Entry) bool {
    for (entries) |entry| {
        if (!isHidden(entry.name)) return true;
    }
    return false;
}

/// Render `entries` as a sorted, comma-separated line. Directories end with
/// `/`. Visible entries come first; hidden ones (the leftovers of `del *`) are
/// collected at the end so a folder reduced to dotfiles reads that way at a
/// glance. Entries past `max_listed` are summarized. The caller owns the
/// returned slice.
pub fn render(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    if (entries.len == 0) {
        try w.writeAll("(no direct entries)");
        return aw.toOwnedSlice();
    }

    // Sort a shallow copy: the names stay owned by the caller.
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    std.sort.block(Entry, sorted, {}, lessThan);

    const shown = @min(sorted.len, max_listed);
    for (sorted[0..shown], 0..) |entry, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(entry.name);
        if (entry.is_dir) try w.writeByte('/');
    }
    if (sorted.len > shown) {
        try w.print(", ... and {d} more", .{sorted.len - shown});
    }

    return aw.toOwnedSlice();
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    const a_hidden = isHidden(a.name);
    const b_hidden = isHidden(b.name);
    if (a_hidden != b_hidden) return !a_hidden;
    return std.mem.lessThan(u8, a.name, b.name);
}
