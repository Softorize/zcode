//! Test-only helpers introduced during the Zig 0.16 migration.
//!
//! `tmpDirCwd` returns an absolute path string for the realpath of "."
//! inside a `std.testing.TmpDir`. Tests in this repo pass `cwd: []const u8`
//! into tool entry points, so they need an absolute, allocator-owned slice.

const std = @import("std");
const rt = @import("zcode_runtime");

pub fn tmpDirCwd(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(rt.io, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

/// Resolve a sub-path inside the tmp dir to an absolute realpath.
/// Replacement for the 0.15 `tmp.dir.realpathAlloc` helper that
/// 0.16 removed.
pub fn tmpDirPath(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(rt.io, sub_path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

/// Test-only allocator that (a) fails a chosen allocation on demand and
/// (b) records any free whose length does not match the length the same
/// address was allocated with.
///
/// Both halves are needed to pin the "mis-sized free" class down in a test:
/// a partially built `ArrayList` is only unwound when a *later* allocation
/// fails, and `std.testing.allocator` turns the resulting bad free into a
/// process abort, which a test cannot assert on. This wrapper instead
/// records the mismatch, frees using the length it tracked so the backing
/// allocator stays consistent, and lets the test make an ordinary
/// assertion on `mismatches`.
pub const StrictFreeAllocator = struct {
    backing: std.mem.Allocator,
    sizes: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// Allocation index (0-based) that should fail. `null` never fails.
    fail_index: ?usize = null,
    allocs: usize = 0,
    /// Incremented whenever `free`/`resize`/`remap` is handed a length that
    /// does not match what the address was allocated with.
    mismatches: usize = 0,

    pub fn init(backing: std.mem.Allocator) StrictFreeAllocator {
        return .{ .backing = backing };
    }

    pub fn deinit(self: *StrictFreeAllocator) void {
        self.sizes.deinit(self.backing);
        self.* = undefined;
    }

    pub fn allocator(self: *StrictFreeAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    /// Allocations handed out and not yet freed. Zero after a correct
    /// unwind, so a test gets per-test leak detection as well.
    pub fn liveAllocations(self: *const StrictFreeAllocator) usize {
        return self.sizes.count();
    }

    fn check(self: *StrictFreeAllocator, ptr: [*]u8, len: usize) void {
        const tracked = self.sizes.get(@intFromPtr(ptr)) orelse return;
        if (tracked != len) self.mismatches += 1;
    }

    fn trackedLen(self: *StrictFreeAllocator, ptr: [*]u8, len: usize) usize {
        return self.sizes.get(@intFromPtr(ptr)) orelse len;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *StrictFreeAllocator = @ptrCast(@alignCast(ctx));
        const index = self.allocs;
        self.allocs += 1;
        if (self.fail_index) |idx| {
            if (index == idx) return null;
        }
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.sizes.put(self.backing, @intFromPtr(p), len) catch {
            self.backing.rawFree(p[0..len], alignment, ra);
            return null;
        };
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *StrictFreeAllocator = @ptrCast(@alignCast(ctx));
        self.check(memory.ptr, memory.len);
        const real = self.trackedLen(memory.ptr, memory.len);
        if (!self.backing.rawResize(memory.ptr[0..real], alignment, new_len, ra)) return false;
        self.sizes.put(self.backing, @intFromPtr(memory.ptr), new_len) catch {};
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *StrictFreeAllocator = @ptrCast(@alignCast(ctx));
        self.check(memory.ptr, memory.len);
        const real = self.trackedLen(memory.ptr, memory.len);
        const p = self.backing.rawRemap(memory.ptr[0..real], alignment, new_len, ra) orelse return null;
        _ = self.sizes.remove(@intFromPtr(memory.ptr));
        self.sizes.put(self.backing, @intFromPtr(p), new_len) catch {};
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *StrictFreeAllocator = @ptrCast(@alignCast(ctx));
        self.check(memory.ptr, memory.len);
        const real = self.trackedLen(memory.ptr, memory.len);
        _ = self.sizes.remove(@intFromPtr(memory.ptr));
        self.backing.rawFree(memory.ptr[0..real], alignment, ra);
    }
};

test "StrictFreeAllocator flags a len-sized free of a capacity-sized allocation" {
    var strict = StrictFreeAllocator.init(std.testing.allocator);
    defer strict.deinit();
    const a = strict.allocator();

    var list: std.array_list.Managed(u8) = .init(a);
    try list.appendSlice("abcdefghij");
    try std.testing.expect(list.capacity > list.items.len);

    // Exactly the mistake this detector exists to catch: free `.items`
    // (len-sized) when the allocation is capacity-sized.
    a.free(list.items);
    try std.testing.expectEqual(@as(usize, 1), strict.mismatches);
}

test "StrictFreeAllocator stays quiet for correctly sized frees" {
    var strict = StrictFreeAllocator.init(std.testing.allocator);
    defer strict.deinit();
    const a = strict.allocator();

    var list: std.array_list.Managed(u8) = .init(a);
    try list.appendSlice("abcdefghij");
    list.deinit();
    try std.testing.expectEqual(@as(usize, 0), strict.mismatches);
}
