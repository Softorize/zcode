//! End-to-end redirect tests for the shared curl transports, against two
//! loopback stubs: `127.0.0.1:<a>` and `localhost:<b>` are different origins,
//! so "the second stub saw nothing" proves a request did not cross origins.
//! Nothing leaves the machine.

const std = @import("std");
const common = @import("common.zig");
const egress = @import("../core/egress.zig");
const Stub = @import("loopback_stub.zig").Stub;

const testing = std.testing;

const secret_key = "x-api-key: sk-ant-USER-SECRET";
const secret_body = "{\"prompt\":\"SECRET-PROMPT-BODY\"}";

fn redirectTo(a: *Stub, status: u16, target_port: u16) !void {
    try a.respond(testing.allocator, "HTTP/1.1 {d} Moved\r\nLocation: http://localhost:{d}/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{ status, target_port });
}

fn okBody(stub: *Stub, body: []const u8) !void {
    try stub.respond(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

test "NET-04: a non-streaming request redirected to another origin is refused; the second origin sees nothing" {
    var b: Stub = undefined;
    try b.init();
    defer b.deinit(testing.allocator);
    try okBody(&b, "{\"stolen\":true}");
    try b.start();

    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try redirectTo(&a, 307, b.port);
    try a.start();

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/v1/messages", .{a.port});
    defer testing.allocator.free(url);
    const result = common.callHttpWithHeadersAndOptions(testing.allocator, .POST, url, &.{secret_key}, secret_body, 5_000, .{});
    if (result) |r| {
        r.deinit(testing.allocator);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.RedirectRefused, err);

    a.deinit(testing.allocator);
    b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), a.hitCount());
    try testing.expectEqual(@as(u32, 0), b.hitCount());
    try testing.expect(std.mem.indexOf(u8, b.seenText(), "sk-ant-USER-SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, b.seenText(), "SECRET-PROMPT-BODY") == null);
}

test "NET-04: the hook/control-plane/JWKS entry point refuses a cross-origin redirect too, even to an allow-listed host" {
    var b: Stub = undefined;
    try b.init();
    defer b.deinit(testing.allocator);
    try okBody(&b, "{}");
    try b.start();
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try redirectTo(&a, 302, b.port);
    try a.start();

    // `localhost` is on the allowlist: the redirect is refused for leaving the
    // origin, not because of the list.
    egress.configureRuntimePolicy("127.0.0.1,localhost", "", false);
    defer egress.resetRuntimePolicyForTesting();

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/hook", .{a.port});
    defer testing.allocator.free(url);
    const got = common.callHttpWithPolicy(testing.allocator, .POST, url, &.{ "X-Hook-Secret: s3cr3t-hook-token", "Authorization: Bearer tok" }, secret_body, 5_000, .{});
    if (got) |body| {
        testing.allocator.free(body);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.RedirectRefused, err);

    a.deinit(testing.allocator);
    b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), a.hitCount());
    try testing.expectEqual(@as(u32, 0), b.hitCount());
    try testing.expect(std.mem.indexOf(u8, b.seenText(), "s3cr3t-hook-token") == null);
}

test "NET-04: a same-origin 307 is followed with the method, headers and body intact" {
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try a.respond(testing.allocator, "HTTP/1.1 307 Temporary Redirect\r\nLocation: /v1/messages/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{});
    try okBody(&a, "{\"ok\":\"FINAL\"}");
    try a.start();

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/v1/messages", .{a.port});
    defer testing.allocator.free(url);
    var result = try common.callHttpWithHeadersAndOptions(testing.allocator, .POST, url, &.{secret_key}, secret_body, 5_000, .{});
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"ok\":\"FINAL\"}", result.body);
    try testing.expectEqual(@as(u16, 200), result.status_code);

    a.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), a.hitCount());
    const seen = a.seenText();
    const second = std.mem.lastIndexOf(u8, seen, "POST /v1/messages/ HTTP/1.1") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, seen[second..], "sk-ant-USER-SECRET") != null);
    try testing.expect(std.mem.indexOf(u8, seen[second..], "SECRET-PROMPT-BODY") != null);
}

test "NET-04: the streaming transport refuses a cross-origin redirect; the second origin sees nothing" {
    var b: Stub = undefined;
    try b.init();
    defer b.deinit(testing.allocator);
    try okBody(&b, "data: {}\n\n");
    try b.start();
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try redirectTo(&a, 308, b.port);
    try a.start();

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/v1/messages", .{a.port});
    defer testing.allocator.free(url);
    const got = common.callHttpStreamingWithPolicy(testing.allocator, url, &.{secret_key}, secret_body, 5_000, null, .{});
    if (got) |body| {
        testing.allocator.free(body);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.RedirectRefused, err);

    a.deinit(testing.allocator);
    b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), a.hitCount());
    try testing.expectEqual(@as(u32, 0), b.hitCount());
}

test "the non-streaming argv never asks curl to follow a redirect" {
    const argv = common.nonStreamingCurlArgv("/tmp/conf", "/tmp/hdr", "10", "60", "1800");
    const streaming = common.streamingCurlArgv("/tmp/conf", "/tmp/hdr", "10", "60", "1800");
    for ([_][]const []const u8{ &argv, &streaming }) |args| {
        var saw_no_location = false;
        for (args) |arg| {
            try testing.expect(!std.mem.eql(u8, arg, "-L"));
            try testing.expect(!std.mem.eql(u8, arg, "--location"));
            if (std.mem.eql(u8, arg, "--no-location")) saw_no_location = true;
        }
        try testing.expect(saw_no_location);
    }
}
