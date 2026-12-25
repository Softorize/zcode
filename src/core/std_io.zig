//! Centralised stdio writers/readers. After the Zig 0.16 migration the
//! old `std.Io.File.DeprecatedWriter` shim is gone, so this module
//! re-exposes a tiny print/writeAll/writeByte API on top of
//! `std.Io.File.stderr/stdout/stdin` + `writeStreamingAll`.
//!
//! Every call site can keep using:
//!
//!     try std_io.stderrWriter().print(fmt, args);
//!     try std_io.stdoutWriter().writeAll(bytes);
//!
//! The returned facade is zero-size and rebuilds a per-call buffer for
//! formatted prints. Fine for diagnostic prints; heavy throughput
//! callers should obtain a buffered `std.Io.File.Writer` directly.
//!
//! Stage 4 of the migration retires the rt.io singleton; this file
//! will then take io explicitly instead of pulling it from runtime.

const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");

const print_buf_size: usize = 4096;

fn writeAllTo(file: std.Io.File, bytes: []const u8) !void {
    try file.writeStreamingAll(rt.io, bytes);
}

/// Formatted print of any length. Output up to `print_buf_size` bytes still
/// reaches the file as ONE write (so concurrent writers to a terminal do not
/// interleave mid-line); longer output is drained in buffer-sized chunks.
///
/// This used to format into a fixed 4 KiB buffer and fail with
/// `error.WriteFailed` once the formatted text was longer, which made
/// `zcode session export` (one `print("{s}", .{whole_export})`) fail for any
/// real session. The underlying file error (e.g. `BrokenPipe`) is returned
/// as itself, not as the writer's generic `WriteFailed`.
fn printTo(file: std.Io.File, comptime fmt: []const u8, args: anytype) !void {
    var buf: [print_buf_size]u8 = undefined;
    var fw = file.writerStreaming(rt.io, &buf);
    fw.interface.print(fmt, args) catch |err| return fw.err orelse err;
    fw.interface.flush() catch |err| return fw.err orelse err;
}

fn splatTo(file: std.Io.File, b: u8, n: usize) !void {
    var chunk: [256]u8 = @splat(0);
    @memset(&chunk, b);
    var left = n;
    while (left > 0) {
        const take = @min(left, chunk.len);
        try file.writeStreamingAll(rt.io, chunk[0..take]);
        left -= take;
    }
}

pub const StderrWriter = struct {
    pub fn print(self: StderrWriter, comptime fmt: []const u8, args: anytype) !void {
        _ = self;
        try printTo(std.Io.File.stderr(), fmt, args);
    }
    pub fn writeAll(self: StderrWriter, bytes: []const u8) !void {
        _ = self;
        try writeAllTo(std.Io.File.stderr(), bytes);
    }
    pub fn writeByte(self: StderrWriter, b: u8) !void {
        try self.writeAll(&.{b});
    }
    pub fn write(self: StderrWriter, bytes: []const u8) !usize {
        try self.writeAll(bytes);
        return bytes.len;
    }
    pub fn splatByteAll(self: StderrWriter, b: u8, n: usize) !void {
        _ = self;
        try splatTo(std.Io.File.stderr(), b, n);
    }
};

pub const StdoutWriter = struct {
    pub fn print(self: StdoutWriter, comptime fmt: []const u8, args: anytype) !void {
        _ = self;
        try printTo(std.Io.File.stdout(), fmt, args);
    }
    pub fn writeAll(self: StdoutWriter, bytes: []const u8) !void {
        _ = self;
        try writeAllTo(std.Io.File.stdout(), bytes);
    }
    pub fn writeByte(self: StdoutWriter, b: u8) !void {
        try self.writeAll(&.{b});
    }
    pub fn write(self: StdoutWriter, bytes: []const u8) !usize {
        try self.writeAll(bytes);
        return bytes.len;
    }
    pub fn splatByteAll(self: StdoutWriter, b: u8, n: usize) !void {
        _ = self;
        try splatTo(std.Io.File.stdout(), b, n);
    }
};

pub const FileWriter = struct {
    file: std.Io.File,

    pub fn print(self: FileWriter, comptime fmt: []const u8, args: anytype) !void {
        try printTo(self.file, fmt, args);
    }
    pub fn writeAll(self: FileWriter, bytes: []const u8) !void {
        try writeAllTo(self.file, bytes);
    }
    pub fn writeByte(self: FileWriter, b: u8) !void {
        try self.writeAll(&.{b});
    }
    pub fn write(self: FileWriter, bytes: []const u8) !usize {
        try self.writeAll(bytes);
        return bytes.len;
    }
    pub fn splatByteAll(self: FileWriter, b: u8, n: usize) !void {
        try splatTo(self.file, b, n);
    }
};

pub const StdinReader = struct {
    /// Reads up to dst.len bytes from stdin. Returns the number read; 0 on EOF.
    /// stdin is a pipe in most invocations, so use readStreaming which is the
    /// pread-free primitive that doesn't ESPIPE on pipes.
    pub fn read(self: StdinReader, dst: []u8) !usize {
        _ = self;
        return std.Io.File.stdin().readStreaming(rt.io, &.{dst});
    }
    pub fn readByte(self: StdinReader) !u8 {
        var b: [1]u8 = undefined;
        const n = try self.read(&b);
        if (n == 0) return error.EndOfStream;
        return b[0];
    }
    pub fn readUntilDelimiterOrEofAlloc(self: StdinReader, allocator: std.mem.Allocator, delim: u8, max: usize) !?[]u8 {
        _ = self;
        var buf = StringBuilder.init(allocator);
        errdefer buf.deinit();
        var count: usize = 0;
        while (count < max) : (count += 1) {
            var b: [1]u8 = undefined;
            const n = std.Io.File.stdin().readStreaming(rt.io, &.{&b}) catch {
                if (buf.items().len == 0) return null;
                return try buf.toOwnedSlice();
            };
            if (n == 0) {
                if (buf.items().len == 0) return null;
                return try buf.toOwnedSlice();
            }
            if (b[0] == delim) return try buf.toOwnedSlice();
            try buf.append(b[0]);
        }
        return error.StreamTooLong;
    }
};

pub const FileReader = struct {
    file: std.Io.File,
    offset: u64 = 0,

    /// Streaming read against an internal offset. Each call advances
    /// `offset` by the number of bytes returned, so callers can loop
    /// without managing the offset themselves.
    pub fn read(self: *FileReader, dst: []u8) !usize {
        const n = try self.file.readPositionalAll(rt.io, dst, self.offset);
        self.offset += n;
        return n;
    }
};

/// Drop-in compatibility shim for Zig 0.15's
/// `std_io.StringBuilder` which is gone in 0.16. Wraps the new
/// `std.Io.Writer.Allocating` so existing call sites keep working with
/// minimal edits.
///
/// Old pattern (0.15):
///     var buf = std_io.StringBuilder.init(allocator);
///     defer buf.deinit();
///     const w = buf.writer();
///     try w.print(...);
///     return buf.toOwnedSlice();
///
/// New pattern (0.16, via this shim):
///     var buf = std_io.StringBuilder.init(allocator);
///     defer buf.deinit();
///     const w = buf.writer();
///     try w.print(...);
///     return buf.toOwnedSlice();
pub const StringBuilder = struct {
    allocator: std.mem.Allocator,
    inner: std.Io.Writer.Allocating,

    pub fn init(allocator: std.mem.Allocator) StringBuilder {
        return .{
            .allocator = allocator,
            .inner = std.Io.Writer.Allocating.init(allocator),
        };
    }

    pub fn deinit(self: *StringBuilder) void {
        self.inner.deinit();
    }

    pub fn writer(self: *StringBuilder) *std.Io.Writer {
        return &self.inner.writer;
    }

    pub fn items(self: *const StringBuilder) []u8 {
        return self.inner.writer.buffered();
    }

    pub fn append(self: *StringBuilder, item: u8) !void {
        try self.inner.writer.writeByte(item);
    }

    pub fn appendSlice(self: *StringBuilder, bytes: []const u8) !void {
        try self.inner.writer.writeAll(bytes);
    }

    pub fn appendNTimes(self: *StringBuilder, b: u8, n: usize) !void {
        try self.inner.writer.splatByteAll(b, n);
    }

    pub fn ensureTotalCapacity(self: *StringBuilder, new_capacity: usize) !void {
        try self.inner.ensureTotalCapacity(new_capacity);
    }

    pub fn ensureUnusedCapacity(self: *StringBuilder, additional: usize) !void {
        try self.inner.ensureUnusedCapacity(additional);
    }

    pub fn clearRetainingCapacity(self: *StringBuilder) void {
        self.inner.writer.end = 0;
    }

    pub fn clearAndFree(self: *StringBuilder) void {
        self.inner.deinit();
        self.inner = std.Io.Writer.Allocating.init(self.allocator);
    }

    pub fn shrinkRetainingCapacity(self: *StringBuilder, new_len: usize) void {
        if (new_len < self.inner.writer.end) self.inner.writer.end = new_len;
    }

    pub fn pop(self: *StringBuilder) ?u8 {
        if (self.inner.writer.end == 0) return null;
        self.inner.writer.end -= 1;
        return self.inner.writer.buffer[self.inner.writer.end];
    }

    pub fn insertSlice(self: *StringBuilder, idx: usize, slice: []const u8) !void {
        try self.inner.ensureUnusedCapacity(slice.len);
        const end = self.inner.writer.end;
        if (idx > end) return error.InvalidIndex;
        std.mem.copyBackwards(u8, self.inner.writer.buffer[idx + slice.len .. end + slice.len], self.inner.writer.buffer[idx..end]);
        @memcpy(self.inner.writer.buffer[idx..][0..slice.len], slice);
        self.inner.writer.end += slice.len;
    }

    pub fn insert(self: *StringBuilder, idx: usize, b: u8) !void {
        try self.insertSlice(idx, &.{b});
    }

    pub fn orderedRemove(self: *StringBuilder, idx: usize) u8 {
        const end = self.inner.writer.end;
        if (idx >= end) return 0;
        const removed = self.inner.writer.buffer[idx];
        std.mem.copyForwards(u8, self.inner.writer.buffer[idx .. end - 1], self.inner.writer.buffer[idx + 1 .. end]);
        self.inner.writer.end -= 1;
        return removed;
    }

    pub fn replaceRange(self: *StringBuilder, start: usize, len: usize, with: []const u8) !void {
        const end = start + len;
        const cur_end = self.inner.writer.end;
        if (with.len == len) {
            @memcpy(self.inner.writer.buffer[start..end], with);
        } else if (with.len < len) {
            @memcpy(self.inner.writer.buffer[start..][0..with.len], with);
            std.mem.copyForwards(u8, self.inner.writer.buffer[start + with.len .. cur_end - (len - with.len)], self.inner.writer.buffer[end..cur_end]);
            self.inner.writer.end = cur_end - (len - with.len);
        } else {
            try self.inner.ensureUnusedCapacity(with.len - len);
            std.mem.copyBackwards(u8, self.inner.writer.buffer[start + with.len .. cur_end + (with.len - len)], self.inner.writer.buffer[end..cur_end]);
            @memcpy(self.inner.writer.buffer[start..][0..with.len], with);
            self.inner.writer.end = cur_end + (with.len - len);
        }
    }

    pub fn toOwnedSlice(self: *StringBuilder) ![]u8 {
        var list = self.inner.toArrayList();
        // `toArrayList` has already emptied the builder, so if the final
        // shrink-to-fit fails the buffer would belong to nobody: free it
        // here (the builder stays empty and its own deinit stays harmless).
        errdefer list.deinit(self.allocator);
        return list.toOwnedSlice(self.allocator);
    }
};

pub fn stderrWriter() StderrWriter {
    return .{};
}

pub fn stdoutWriter() StdoutWriter {
    return .{};
}

pub fn stdinReader() StdinReader {
    return .{};
}

pub fn fileWriter(file: std.Io.File) FileWriter {
    return .{ .file = file };
}

pub fn fileReader(file: std.Io.File) FileReader {
    return .{ .file = file };
}

/// Compatibility shim: write to std.Io.net.Stream as if it had writeAll.
/// 0.16 stripped writeAll from Stream; callers go through this instead.
pub fn streamWriteAll(stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = stream.writer(rt.io, &buf);
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

/// One read from `stream` into `dst`: returns as soon as ANY bytes are
/// available (at most `dst.len`), 0 at end of stream. Never loses a byte.
///
/// It used to build a fresh buffered `Reader` per call and call
/// `readSliceShort`, which Zig documents as returning less than `dst.len`
/// "if and only if the stream reached the end": every call blocked until
/// `dst` was FULL or the peer half-closed, and whatever the reader buffered
/// past `dst` was thrown away with it. A browser, curl or zcode's own client
/// keeps the connection open after a short request, so the share daemon
/// never answered one, the OAuth callback could wait forever, and two
/// WebSocket frames sent in one write lost the second.
///
/// A socket with `SO_RCVTIMEO` set reports its timeout as
/// `error.WouldBlock` here rather than as the "programmer bug" the `Io`
/// layer turns `EAGAIN` into.
pub fn streamRead(stream: std.Io.net.Stream, dst: []u8) !usize {
    if (dst.len == 0) return 0;
    if (@import("builtin").os.tag == .windows) {
        var bufs = [_][]u8{dst};
        return stream.read(rt.io, &bufs);
    }
    return std.posix.read(stream.socket.handle, dst);
}

/// `streamRead`, but waiting at most `timeout_ms` for the first byte.
/// `error.Timeout` when nothing arrived in time, so a peer that connects and
/// then says nothing cannot hold the caller.
pub fn streamReadTimeout(stream: std.Io.net.Stream, dst: []u8, timeout_ms: i32) !usize {
    if (dst.len == 0) return 0;
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, timeout_ms) catch return error.Timeout;
    if (ready == 0) return error.Timeout;
    return streamRead(stream, dst);
}

/// Compatibility: open a file path with libc open(). Used where the
/// original code reached for std.posix.open with specific O_* flags.
/// Caller passes a NUL-terminated path; the buffer must outlive this call.
pub fn openFlags(path_z: [*:0]const u8, flags: std.posix.O, mode: u16) !std.posix.fd_t {
    const fd = std.c.open(path_z, @bitCast(flags), mode);
    if (fd < 0) return switch (std.posix.errno(fd)) {
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MFILE, .NFILE => error.ProcessFdQuotaExceeded,
        else => error.OpenFailed,
    };
    return fd;
}

pub fn openFlagsAlloc(allocator: std.mem.Allocator, path: []const u8, flags: std.posix.O, mode: u16) !std.posix.fd_t {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    return openFlags(path_z.ptr, flags, mode);
}

/// Open `path` for appending, creating it with `mode` if it does not exist.
///
/// `createFile(.{ .truncate = false })` is NOT an append: the new descriptor
/// starts at offset 0, so every streaming write through it overwrites the
/// start of the file (two "appends" of `first-event-line-is-long\n` and
/// `second\n` left `second\nvent-line-is-long\n`). On POSIX this opens with
/// `O_APPEND`, so each write lands at the current end even with several
/// writers. Windows has no `O_APPEND` through this API and no seek in 0.17,
/// so there it is still a plain create-without-truncate (zcode's test and
/// release targets are macOS and Linux).
pub fn openAppend(path: []const u8, mode: u16) !std.Io.File {
    if (@import("builtin").os.tag == .windows) {
        return std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = false });
    }
    const flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    };
    const fd = try openFlagsAlloc(rt.gpa, path, flags, mode);
    return std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// streamUntilDelimiter shim: read from stdin into a writer until a delimiter byte.
///
/// r3-mock-01: stdin is a pipe or PTY in every REPL invocation, and
/// `readPositionalAll` issues a `pread`-style positional read at a fixed
/// offset. `pread` on a non-seekable fd fails with ESPIPE on the very
/// first byte (see CLAUDE.md's "0.16 gotchas": "For pipes use
/// `readStreaming` ... since pread is ESPIPE on pipes"), which the old
/// `catch return error.EndOfStream` swallowed -- so the REPL's
/// `--no-fullscreen` input path (cli/repl.zig's non-raw-mode fallback,
/// the only caller of this function) failed with a misleading
/// "error: EndOfStream (provider=..., model=...)" before the user typed
/// anything, and no `provider`/model call was ever involved. `readStreaming`
/// is the pread-free primitive already used by `StdinReader.read` and by
/// the (correct) `readUntilDelimiterOrEofAlloc` method below -- mirror it.
pub fn streamUntilDelimiter(w: *std.Io.Writer, delim: u8, max: usize) !void {
    var count: usize = 0;
    while (count < max) : (count += 1) {
        var b: [1]u8 = undefined;
        const n = std.Io.File.stdin().readStreaming(rt.io, &.{&b}) catch return error.EndOfStream;
        if (n == 0) return error.EndOfStream;
        if (b[0] == delim) return;
        try w.writeByte(b[0]);
    }
    return error.StreamTooLong;
}

/// Read from stdin until delim or EOF; allocates the line.
///
/// r3-mock-01: same `readPositionalAll`-on-a-non-seekable-fd bug as
/// `streamUntilDelimiter` above. This particular overload (taking a
/// `StdinReader` by value as its first, unused parameter) currently has
/// no callers -- every live call site goes through the method of the
/// same name defined on `StdinReader` itself (which already uses
/// `readStreaming` correctly) -- but fix it too so it is not a latent
/// landmine for the next caller.
pub fn readUntilDelimiterOrEofAlloc(_: StdinReader, allocator: std.mem.Allocator, delim: u8, max: usize) !?[]u8 {
    var buf = StringBuilder.init(allocator);
    errdefer buf.deinit();
    var count: usize = 0;
    while (count < max) : (count += 1) {
        var b: [1]u8 = undefined;
        const n = std.Io.File.stdin().readStreaming(rt.io, &.{&b}) catch {
            if (buf.items().len == 0) return null;
            return try buf.toOwnedSlice();
        };
        if (n == 0) {
            if (buf.items().len == 0) return null;
            return try buf.toOwnedSlice();
        }
        if (b[0] == delim) return try buf.toOwnedSlice();
        try buf.append(b[0]);
    }
    return error.StreamTooLong;
}

const testing = std.testing;

test "NET-05: streamRead returns a short read at once and loses no bytes across calls" {
    const any: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var server = try any.listen(rt.io, .{ .reuse_address = true });
    defer server.deinit(rt.io);
    const addr = server.socket.address;
    const client = try std.Io.net.IpAddress.connect(&addr, rt.io, .{ .mode = .stream });
    defer client.close(rt.io);
    const conn = try server.accept(rt.io);
    defer conn.close(rt.io);

    // Two messages in one write, the connection left OPEN (no half-close):
    // the old reader blocked here until 1024 bytes or EOF.
    const sent = "GET /status HTTP/1.1\r\n\r\nSECOND";
    try streamWriteAll(client, sent);
    var buf: [1024]u8 = undefined;
    var got: usize = 0;
    while (got < sent.len) {
        const n = try streamReadTimeout(conn, buf[got..], 2_000);
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqualStrings(sent, buf[0..got]);

    // Byte-at-a-time reads see every byte: nothing is buffered and dropped.
    try streamWriteAll(client, "abc");
    var one: [1]u8 = undefined;
    var collected: [3]u8 = undefined;
    for (&collected) |*c| {
        try testing.expectEqual(@as(usize, 1), try streamReadTimeout(conn, &one, 2_000));
        c.* = one[0];
    }
    try testing.expectEqualStrings("abc", &collected);

    // Nothing sent: the timeout fires instead of blocking.
    try testing.expectError(error.Timeout, streamReadTimeout(conn, &buf, 50));
}

test "FileWriter.print writes output longer than the internal buffer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(rt.io, "out.txt", .{ .read = true });
    defer file.close(rt.io);

    // 10 KiB, well past `print_buf_size`: a fixed-buffer print used to fail
    // here with error.WriteFailed and write nothing at all.
    const big = try testing.allocator.alloc(u8, 10 * 1024 + 7);
    defer testing.allocator.free(big);
    for (big, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));

    const w = fileWriter(file);
    try w.print("<{s}>{d}\n", .{ big, 42 });
    try w.splatByteAll('z', 600);

    const got = try tmp.dir.readFileAlloc(rt.io, "out.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(got);
    try testing.expectEqual(big.len + 5 + 600, got.len);
    try testing.expectEqual(@as(u8, '<'), got[0]);
    try testing.expectEqualStrings(big, got[1 .. 1 + big.len]);
    try testing.expectEqualStrings(">42\n", got[1 + big.len .. 5 + big.len]);
    for (got[5 + big.len ..]) |c| try testing.expectEqual(@as(u8, 'z'), c);
}

test "openAppend appends instead of overwriting from offset 0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir_path);
    const path = try std.fs.path.join(testing.allocator, &.{ dir_path, "log.txt" });
    defer testing.allocator.free(path);

    for ([_][]const u8{ "first-event-line-is-long\n", "second\n" }) |line| {
        const f = try openAppend(path, 0o600);
        defer f.close(rt.io);
        try fileWriter(f).writeAll(line);
    }
    const got = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("first-event-line-is-long\nsecond\n", got);
}
