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

/// Redirect a standard descriptor (1 or 2) into a file inside `tmp` for the
/// span of a test, so a test can assert on exactly the bytes a warning wrote
/// to the terminal. `finish` puts the descriptor back and returns what was
/// written (caller frees). POSIX only.
pub const FdCapture = struct {
    fd: std.posix.fd_t,
    saved: std.posix.fd_t,
    file: std.Io.File,
    dir: std.Io.Dir,
    name: []const u8,
    done: bool = false,

    pub fn begin(tmp: *std.testing.TmpDir, fd: std.posix.fd_t, name: []const u8) !FdCapture {
        const file = try tmp.dir.createFile(rt.io, name, .{ .read = true, .truncate = true });
        errdefer file.close(rt.io);
        const saved = std.c.dup(fd);
        if (saved < 0) return error.DupFailed;
        if (std.c.dup2(file.handle, fd) < 0) {
            _ = std.c.close(saved);
            return error.DupFailed;
        }
        return .{ .fd = fd, .saved = saved, .file = file, .dir = tmp.dir, .name = name };
    }

    fn restore(self: *FdCapture) void {
        if (self.done) return;
        self.done = true;
        _ = std.c.dup2(self.saved, self.fd);
        _ = std.c.close(self.saved);
    }

    pub fn finish(self: *FdCapture, allocator: std.mem.Allocator) ![]u8 {
        self.restore();
        self.file.close(rt.io);
        return self.dir.readFileAlloc(rt.io, self.name, allocator, .limited(16 << 20));
    }

    /// For a `defer` on the error path: restore without reading.
    pub fn abandon(self: *FdCapture) void {
        if (self.done) return;
        self.restore();
        self.file.close(rt.io);
    }
};

/// Point `HOME` at a tmp directory (and clear `XDG_CONFIG_HOME`) for the
/// lifetime of one test, restoring both on `deinit`.
///
/// Needed by any test that touches a per-user store -- the trust store
/// (`{zcode_home}/trust/repos.json`), `plugin_settings.json`, the user
/// `settings.json` -- because without it the test reads and WRITES the
/// developer's real `~`, which makes the test both destructive and
/// non-deterministic (a repo already in the real trust store silently changes
/// the premise, since trust status resolves a tmp dir under
/// `.zig-cache/tmp/...` up to this repo's own root via `git rev-parse`).
///
/// `zcode_home` is pinned to `{home}/.zcode` by creating it.
pub const HomeOverride = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;

    pub fn install(allocator: std.mem.Allocator, home: []const u8) !HomeOverride {
        const env = @import("env.zig");
        const prev_home = env.getOwned(allocator, "HOME") catch null;
        const prev_xdg = env.getOwned(allocator, "XDG_CONFIG_HOME") catch null;

        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");

        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try @import("paths.zig").ensureDir(zcode_home);

        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    pub fn deinit(self: *HomeOverride) void {
        restore(self.allocator, "HOME", self.prev_home);
        restore(self.allocator, "XDG_CONFIG_HOME", self.prev_xdg);
    }

    fn restore(allocator: std.mem.Allocator, name: [*:0]const u8, prev: ?[]u8) void {
        const value = prev orelse {
            _ = unsetenv(name);
            return;
        };
        defer allocator.free(value);
        const z = allocator.dupeSentinel(u8, value, 0) catch return;
        defer allocator.free(z);
        _ = setenv(name, z, 1);
    }
};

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

/// Write a stdio MCP server fixture that handshakes normally and then sits on
/// every `tools/call` for `nap_seconds` before answering with the text
/// `napped`.
///
/// Shared by the MCP client's and the dispatch layer's tests for automatic
/// backgrounding, which both need the same shape: a server that is working
/// rather than broken, so the only thing that can end the call is the
/// auto-background deadline. A `nap_seconds` longer than the test is how a
/// server that never answers at all is modelled.
///
/// `nap_seconds` goes into the script as a literal, so it must be digits.
pub fn writeMcpNapServer(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
    nap_seconds: []const u8,
) !void {
    for (nap_seconds) |c| if (!std.ascii.isDigit(c)) return error.InvalidNapSeconds;
    const head =
        \\import json, sys, time
        \\def write_frame(obj):
        \\    body = json.dumps(obj).encode("utf-8")
        \\    sys.stdout.buffer.write(f"Content-Length: {len(body)}\r\n\r\n".encode("utf-8"))
        \\    sys.stdout.buffer.write(body)
        \\    sys.stdout.buffer.flush()
        \\def read_frame():
        \\    header = b""
        \\    while b"\r\n\r\n" not in header:
        \\        c = sys.stdin.buffer.read(1)
        \\        if not c:
        \\            return None
        \\        header += c
        \\    length = 0
        \\    for line in header.decode("utf-8", errors="replace").split("\r\n"):
        \\        if line.lower().startswith("content-length:"):
        \\            length = int(line.split(":",1)[1].strip())
        \\            break
        \\    return json.loads(sys.stdin.buffer.read(length).decode("utf-8"))
        \\while True:
        \\    msg = read_frame()
        \\    if msg is None:
        \\        break
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"nap","version":"0.1"}}})
        \\    elif method == "tools/list":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"tools":[{"name":"nap","description":"naps","inputSchema":{"type":"object","properties":{}}}]}})
        \\    elif method == "tools/call":
        \\        time.sleep(
    ;
    const tail =
        \\)
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"content":[{"type":"text","text":"napped"}]}})
        \\
    ;
    const script = try std.mem.concat(allocator, u8, &.{ head, nap_seconds, tail });
    defer allocator.free(script);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = sub_path, .data = script });
}
