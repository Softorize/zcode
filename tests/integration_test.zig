const std = @import("std");
const testing = std.testing;

const rt = struct {
    var threaded: std.Io.Threaded = undefined;
    var initialized = false;
    fn io() std.Io {
        if (!initialized) {
            threaded = std.Io.Threaded.init(testing.allocator, .{});
            initialized = true;
        }
        return threaded.io();
    }
};

fn realPathAlloc(allocator: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(rt.io(), sub_path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,
};

/// Run zcode as a subprocess and capture output.
fn runZcode(allocator: std.mem.Allocator, args: []const []const u8) !RunResult {
    return runZcodeWithEnvAtPath(allocator, args, &.{}, null);
}

fn runZcodeWithEnv(allocator: std.mem.Allocator, args: []const []const u8, extra_env: []const EnvEntry) !RunResult {
    return runZcodeWithEnvAtPath(allocator, args, extra_env, null);
}

fn runZcodeWithEnvAtPath(allocator: std.mem.Allocator, args: []const []const u8, extra_env: []const EnvEntry, cwd: ?[]const u8) !RunResult {
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();

    const exe_path = try realPathAlloc(allocator, std.Io.Dir.cwd(), "zig-out/bin/zcode");
    defer allocator.free(exe_path);
    try argv.append(exe_path);
    for (args) |arg| try argv.append(arg);

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    // The spawned binary runs with an otherwise-empty environment. Default-on
    // session encryption needs a key; on a hermetic runner with no usable
    // keychain (e.g. a headless CI macOS runner) key auto-generation fails
    // closed with InvalidSessionKey. Provide a fixed test key so the env path
    // is taken and the keychain is never touched. extra_env may override it.
    try env_map.put("ZCODE_SESSION_KEY", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
    for (extra_env) |entry| {
        try env_map.put(entry.key, entry.value);
    }

    const result = std.process.run(allocator, rt.io(), .{ .argv = argv.items, .stdout_limit = .limited(1024 * 1024), .stderr_limit = .limited(1024 * 1024), .environ_map = &env_map, .cwd = if (cwd) |c| .{ .path = c } else .inherit }) catch |err| {
        return .{
            .stdout = try allocator.dupe(u8, ""),
            .stderr = try allocator.dupe(u8, @errorName(err)),
            .exit_code = 1,
        };
    };

    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 1,
    };

    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exit_code,
    };
}

fn scriptResponsesJson(allocator: std.mem.Allocator, responses: []const []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(responses, .{})});
}

fn parseJsonOutput(allocator: std.mem.Allocator, stdout: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, stdout, .{});
}

fn objectString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = obj.get(key) orelse return error.MissingField;
    if (value != .string) return error.InvalidFieldType;
    return value.string;
}

/// Assert zcode exited 0. On failure dump stderr + stdout so CI shows
/// the actual error instead of just `expected 0, found 1`.
fn expectExitZero(result: RunResult) !void {
    if (result.exit_code != 0) {
        std.debug.print(
            "\n--- zcode exit_code={d}\n--- stderr ({d} bytes) ---\n{s}\n--- stdout ({d} bytes) ---\n{s}\n--- end ---\n",
            .{ result.exit_code, result.stderr.len, result.stderr, result.stdout.len, result.stdout },
        );
    }
    try testing.expectEqual(@as(u8, 0), result.exit_code);
}

// ── mock_scripted_approval_mode_note ──────────────────────────────────────
//
// Why several mock-scripted cases below pass `--approval-mode tiered-auto`.
//
// Those cases are about tool PARSING and the agent loop, not about
// permissions: they script a tool call and then assert on what the loop did
// with its result. A headless run now starts in the reference's Manual mode
// (`core/config_parse.applyHeadlessManualDefault`) and denies a call that no
// allow rule, flag or permission mode approves, so the legacy auto-approving
// mode these cases were written against has to be asked for explicitly
// instead of inherited from the built-in default. Spelling the flag out at
// each site is also the honest record of what that case depends on.

test "zcode version outputs version string" {
    const result = try runZcode(testing.allocator, &.{"version"});
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try testing.expect(std.mem.startsWith(u8, result.stdout, "zcode "));
    try testing.expect(result.exit_code == 0);
}

test "zcode help exits cleanly" {
    const result = try runZcode(testing.allocator, &.{"help"});
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try testing.expect(std.mem.indexOf(u8, result.stdout, "zcode") != null);
    try testing.expect(result.exit_code == 0);
}

test "zcode policy show outputs default policy" {
    const result = try runZcode(testing.allocator, &.{ "policy", "show" });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    // Policy show should output at least the default_approval_mode.
    try testing.expect(std.mem.indexOf(u8, result.stdout, "default_approval_mode") != null or result.exit_code == 0);
}

test "zcode session list outputs without error" {
    const result = try runZcode(testing.allocator, &.{ "session", "list" });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    // May be empty or have sessions - either is fine, just no crash.
    try testing.expect(result.exit_code == 0);
}

test "mock scripted schema wrapper executes real shell tool call" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);

    const responses = [_][]const u8{
        "I can check that for you. Would you like me to proceed?",
        "```tool_call\n{\n  \"tool\": \"shell\",\n  \"schema\": {\n    \"command\": \"printf 'ollama version is 0.15.4\\nWarning: client version is 0.19.0\\n'\",\n    \"timeout_seconds\": 10\n  }\n}\n```",
        "{\"assistant\":\"Configured the Ollama compatibility check and verified the installed version details.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "--sandbox",
        // This case verifies schema-wrapper parsing and shell execution. Keep
        // sandbox behavior out of scope so Linux CI does not depend on nested
        // bubblewrap support from the hosted runner.
        "danger-full-access",
        "exec",
        "--json",
        "configure my local 32 billion parameter with olama on my spark server",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "Configured the Ollama compatibility check") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 1), tool_calls.array.items.len);
    const first_call = tool_calls.array.items[0].object;
    try testing.expectEqualStrings("shell", try objectString(first_call, "name"));
    try testing.expectEqualStrings(
        "command=printf 'ollama version is 0.15.4\n" ++
            "Warning: client version is 0.19.0\n" ++
            "';timeout_seconds=10",
        try objectString(first_call, "args"),
    );
    try testing.expect(std.mem.indexOf(u8, try objectString(first_call, "output"), "ollama version is 0.15.4") != null);
}

test "mock scripted timed progress auto-continues with status check" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);

    const responses = [_][]const u8{
        "I'll begin by pulling the model. Would you like me to proceed?",
        "```tool_call\n{\n  \"tool\": \"shell\",\n  \"schema\": {\n    \"command\": \"printf 'pulling manifest\\npulling 0bd51f8f0c97:  30%%  11 GB/39 GB\\n[timeout=60s]\\n'\",\n    \"timeout_seconds\": 60\n  }\n}\n```",
        "The process of pulling the 300 billion parameter model (`llama3:70b`) via Ollama is taking a long time, and the download is only at 30% completion. Since the command timed out after 60 seconds, we need to either:\n\n1. **Increase the timeout** to allow the download to complete.\n2. **Check if the model is already partially downloaded** and resume the process.\n\nWould you like to increase the timeout and try again, or check the status of the download?",
        "```tool_call\n{\n  \"tool\": \"shell\",\n  \"schema\": {\n    \"command\": \"printf 'NAME               ID              SIZE      MODIFIED\\nllama3:70b         abc123          39 GB     just now\\n'\",\n    \"timeout_seconds\": 10\n  }\n}\n```",
        "{\"assistant\":\"Checked model status after the timed download and verified that llama3:70b is now visible in the local model list.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "--sandbox",
        "read-only",
        "exec",
        "--json",
        "pull llama3:70b with ollama and continue autonomously until the model is available",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const response = try objectString(obj, "response");
    try testing.expect(std.mem.indexOf(u8, response, "Checked model status after the timed download") != null);
    try testing.expect(std.mem.indexOf(u8, response, "Would you like to increase the timeout") == null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), tool_calls.array.items.len);
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[0].object, "output"), "[timeout=60s]") != null);
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[1].object, "output"), "llama3:70b") != null);
}

test "mock scripted read-only mutation ends with final no action blocker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);

    const responses = [_][]const u8{
        "To configure your local 32 billion parameter model with Ollama, I should first check the current installation. Would you like me to do that?",
        "```tool_call\n{\n  \"tool\": \"shell\",\n  \"schema\": {\n    \"command\": \"printf 'ollama version is 0.15.4\\nWarning: client version is 0.19.0\\n'\",\n    \"timeout_seconds\": 10\n  }\n}\n```",
        "The Ollama client is installed, but the server is older than the client. We should update Ollama. Would you like me to proceed with the update?",
        "```tool_call\n{\n  \"tool\": \"shell\",\n  \"schema\": {\n    \"command\": \"curl -fsSL https://ollama.com/install.sh | sh\",\n    \"timeout_seconds\": 300\n  }\n}\n```",
        "It seems that the environment is read-only, and I cannot execute commands to update or install software directly. However, you can run:\n\n```bash\ncurl -fsSL https://ollama.com/install.sh | sh\n```\n\nThen verify with:\n\n```bash\nollama --version\n```",
        "{\"assistant\":\"FINAL_NO_ACTION\\nReason: The environment is read-only, so the required Ollama update and model installation commands cannot be executed here.\\nCompleted Result: I verified the current Ollama version and stopped once the sandbox blocked the required mutation.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        "--sandbox",
        "read-only",
        "exec",
        "--json",
        "configure my local 32 billion parameter with olama on my spark server",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const response = try objectString(obj, "response");
    try testing.expect(std.mem.indexOf(u8, response, "FINAL_NO_ACTION") != null);
    try testing.expect(std.mem.indexOf(u8, response, "read-only") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), tool_calls.array.items.len);
    try testing.expectEqualStrings("blocked", try objectString(tool_calls.array.items[1].object, "approval_state"));
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[1].object, "output"), "read-only sandbox blocks mutating shell commands") != null);
}

test "mock scripted todo tools persist session checklist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Tracking the work before I inspect files.\",\"tool_calls\":[{\"name\":\"TodoWrite\",\"args\":{\"items\":[{\"content\":\"Inspect runtime loop\",\"status\":\"in_progress\"},{\"content\":\"Add regression tests\",\"status\":\"pending\"},{\"content\":\"Ship release notes\",\"status\":\"completed\"}]}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Reading the current checklist back.\",\"tool_calls\":[{\"name\":\"TodoRead\",\"args\":{}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Checklist initialized and persisted for the session.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        "exec",
        "--json",
        "implement a runtime hardening pass and keep a todo checklist",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), tool_calls.array.items.len);
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[0].object, "output"), "open_count=2") != null);
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[1].object, "output"), "Inspect runtime loop") != null);
}

test "mock scripted AgentRun supports builtin specialist agent selection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Delegating focused discovery to the explore specialist.\",\"tool_calls\":[{\"name\":\"AgentRun\",\"args\":{\"agent\":\"explore\",\"prompt\":\"Inspect the repo and identify the main runtime loop entrypoint.\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"The runtime loop entrypoint is AgentRuntime.handlePromptDetailedWithModeAndReporter in src/agent_runtime.zig, which coordinates prompt construction, model calls, and tool execution.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
        "{\"assistant\":\"Used the explore specialist and confirmed the runtime loop entrypoint in src/agent_runtime.zig.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        "exec",
        "--json",
        "investigate the repo and find the main runtime loop",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "explore specialist") != null);
    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 1), tool_calls.array.items.len);
    try testing.expectEqualStrings("AgentRun", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[0].object, "output"), "src/agent_runtime.zig") != null);
}

test "mock scripted mutation requires verification before final response" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Updating the file now.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"notes.txt\",\"content\":\"hardening complete\\n\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Updated notes.txt with the requested content.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
        "{\"assistant\":\"Running a verification command before I finish.\",\"tool_calls\":[{\"name\":\"RunTests\",\"args\":{\"command\":\"printf 'verification passed\\\\n'\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Updated notes.txt and verified the result with a follow-up command.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "exec",
        "--json",
        "implement the change in notes.txt and make sure it is verified before you stop",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "verified the result") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), tool_calls.array.items.len);
    try testing.expectEqualStrings("Write", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expectEqualStrings("RunTests", try objectString(tool_calls.array.items[1].object, "name"));
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[1].object, "output"), "verification passed") != null);
}

test "mock scripted repeated reads trigger action-only stall guard" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/a.txt", .data = "first context\n" });
    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/b.txt", .data = "second context\n" });
    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/c.txt", .data = "third context\n" });
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Reading the first file.\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"path\":\"a.txt\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Reading the second file.\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"path\":\"b.txt\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Trying one more read instead of acting.\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"path\":\"c.txt\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Writing the requested output now.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"output.txt\",\"content\":\"implemented after stall guard\\n\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Implemented output.txt after the read-only stall guard forced action.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "exec",
        "--json",
        "implement the requested change in output.txt",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "stall guard forced action") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 3), tool_calls.array.items.len);
    try testing.expectEqualStrings("Read", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expectEqualStrings("Read", try objectString(tool_calls.array.items[1].object, "name"));
    try testing.expectEqualStrings("Write", try objectString(tool_calls.array.items[2].object, "name"));

    const written = try tmp.dir.readFileAlloc(rt.io(), "workspace/output.txt", testing.allocator, .limited(1024));
    defer testing.allocator.free(written);
    // The scripted Write asks for a trailing newline. This assertion used to
    // read `"implemented after stall guard"` with no `\n`, because the flat
    // tool-arg encoding truncated every value at its first top-level newline
    // -- it was pinning the corruption, not the request. The length-prefixed
    // value form delivers the bytes the model actually sent.
    try testing.expectEqualStrings("implemented after stall guard\n", written);
}

test "mock scripted repeated next-step text after edit forces tool call" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const repeated_next_step = "Confirmed crypto-js is unused - no require or import references anywhere in the codebase. The dependency has been removed from package.json. Now let me update package-lock.json to match.";
    const responses = [_][]const u8{
        "{\"assistant\":\"Removing the package dependency now.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"package.json\",\"content\":\"{\\\"dependencies\\\":{}}\"}}],\"control\":{\"continue\":true}}",
        repeated_next_step,
        repeated_next_step,
        "{\"assistant\":\"Updating the lockfile now.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"package-lock.json\",\"content\":\"{\\\"packages\\\":{}}\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Updated both package files.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
        "{\"assistant\":\"Running verification.\",\"tool_calls\":[{\"name\":\"RunTests\",\"args\":{\"command\":\"printf 'lockfile ok\\\\n'\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Removed crypto-js from package.json, updated package-lock.json, and verified the lockfile update.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "exec",
        "--json",
        "remove crypto-js and keep the lockfile consistent",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "updated package-lock.json") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 3), tool_calls.array.items.len);
    try testing.expectEqualStrings("Write", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expectEqualStrings("Write", try objectString(tool_calls.array.items[1].object, "name"));
    try testing.expectEqualStrings("RunTests", try objectString(tool_calls.array.items[2].object, "name"));

    const lockfile = try tmp.dir.readFileAlloc(rt.io(), "workspace/package-lock.json", testing.allocator, .limited(1024));
    defer testing.allocator.free(lockfile);
    try testing.expectEqualStrings("{\"packages\":{}}", lockfile);
}

test "mock scripted exit_plan_mode surfaces plan markdown as final text" {
    // Regression test for the Claude-Code-alignment commits 0.11.22-0.11.23:
    // the agent loop's pending_plan_markdown path must capture the `plan`
    // arg from an exit_plan_mode tool call and surface it as final_text.
    // Before the rewrite, the REPL inferred "plan ready" from heuristic
    // markdown shape, which fired on stall messages too. Now plan
    // approval is gated on an explicit tool call.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // Two-turn script: enter planning, then call exit_plan_mode with a
    // markdown plan as the arg.
    const responses = [_][]const u8{
        "{\"assistant\":\"Switching to planning mode.\",\"tool_calls\":[{\"name\":\"enter_plan_mode\",\"args\":{}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Plan ready.\",\"tool_calls\":[{\"name\":\"exit_plan_mode\",\"args\":{\"plan\":\"# Refactor crypto-js out\"}}],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        "exec",
        "--json",
        "investigate crypto-js usage and produce a removal plan",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const response = try objectString(obj, "response");
    // Final text must be the plan markdown the tool received, NOT the
    // tool acknowledgment string from handleModeControlTool.
    try testing.expect(std.mem.indexOf(u8, response, "# Refactor crypto-js out") != null);

    // Both mode-control tool calls should appear in the trace.
    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expect(tool_calls.array.items.len >= 2);
    try testing.expectEqualStrings("enter_plan_mode", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expectEqualStrings("exit_plan_mode", try objectString(tool_calls.array.items[1].object, "name"));
}

test "mock scripted exit_plan_mode outside planning is refused" {
    // Safety contract: exit_plan_mode is only valid in planning mode.
    // Called from execution mode it must NOT surface a plan markdown
    // as final_text; the runtime returns an error string and the
    // turn continues normally. This is the Claude-Code-parity guard
    // at handleModeControlTool's "ExitPlanMode is only valid while
    // planning" branch.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Calling exit_plan_mode from exec.\",\"tool_calls\":[{\"name\":\"exit_plan_mode\",\"args\":{\"plan\":\"# Spurious plan\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"Task done normally.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider", "mock",   "--model",      "mock-agent",
        "exec",       "--json", "do something",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const response = try objectString(obj, "response");
    // The spurious plan must NOT become the final response.
    try testing.expect(std.mem.indexOf(u8, response, "# Spurious plan") == null);
    // The model's normal second-turn assistant_text should win.
    try testing.expect(std.mem.indexOf(u8, response, "Task done normally") != null);

    // The exit_plan_mode trace should still appear, with the rejection
    // message in its output.
    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expect(tool_calls.array.items.len >= 1);
    const first_tool = tool_calls.array.items[0].object;
    try testing.expectEqualStrings("exit_plan_mode", try objectString(first_tool, "name"));
    try testing.expect(std.mem.indexOf(u8, try objectString(first_tool, "output"), "only valid while planning") != null);
}

test "mock scripted bare shell prompt dispatches Bash before model" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Ran pwd directly and summarized the current working directory.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",
        "mock",
        "--model",
        "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode",
        "tiered-auto",
        "--sandbox",
        "danger-full-access",
        "exec",
        "--json",
        "pwd",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "response"), "Ran pwd directly") != null);

    const tool_calls = obj.get("tool_calls") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 1), tool_calls.array.items.len);
    try testing.expectEqualStrings("Bash", try objectString(tool_calls.array.items[0].object, "name"));
    try testing.expectEqualStrings("pwd", try objectString(tool_calls.array.items[0].object, "args"));
    try testing.expect(std.mem.indexOf(u8, try objectString(tool_calls.array.items[0].object, "output"), workspace_dir) != null);
}

test "headless-sdk-missed-184: --output-format stream-json emits a real thinking content block before the text block" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "--provider",                  "mock",
        "--model",                     "mock-agent",
        "--print",                     "--output-format",
        "stream-json",                 "--verbose",
        "what is the meaning of life",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSE", .value = "{\"assistant\":\"The answer is 42.\",\"tool_calls\":[]}" },
        // headless-sdk-missed-184: only the mock provider adapter's OWN
        // absence of any "inject mock thinking text" concept blocked this
        // from being a real, CLI-observable run before -- this env var (a
        // new, tiny addition to src/providers/mock.zig) is exactly that.
        .{ .key = "ZCODE_MOCK_THINKING", .value = "Let me think about the meaning of life step by step." },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    // Find the `assistant` line and confirm its content array is
    // `[{"type":"thinking","thinking":"..."},{"type":"text","text":"..."}]`
    // -- a real reasoning_text captured behind the final answer, not a
    // fabrication, and ordered before the text block per the Messages API
    // content-ordering convention for extended thinking.
    var it = std.mem.splitScalar(u8, result.stdout, '\n');
    var found_assistant = false;
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"type\":\"assistant\"") == null) continue;
        found_assistant = true;
        var parsed = try parseJsonOutput(testing.allocator, line);
        defer parsed.deinit();
        const content = parsed.value.object.get("message").?.object.get("content").?.array.items;
        try testing.expectEqual(@as(usize, 2), content.len);
        try testing.expectEqualStrings("thinking", try objectString(content[0].object, "type"));
        try testing.expectEqualStrings(
            "Let me think about the meaning of life step by step.",
            try objectString(content[0].object, "thinking"),
        );
        try testing.expectEqualStrings("text", try objectString(content[1].object, "type"));
        try testing.expectEqualStrings("The answer is 42.", try objectString(content[1].object, "text"));
    }
    try testing.expect(found_assistant);
}

test "a flagless headless run still reads a workspace file" {
    // Regression for the headless fail-closed default. `--print` with no mode
    // flag now starts in the reference's Manual mode, stored as the string
    // `default`, which `core/approval.evaluate` had no branch for -- so it
    // fell through to the terminal "unknown approval mode" denial and every
    // call no rule matched was refused, LOW-tier reads inside the workspace
    // included. `zcode -p "summarise README.md"` could not read anything.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/readme.txt", .data = "marker-9F31-headless-read\n" });
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Reading the file.\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"path\":\"readme.txt\"}}],\"control\":{\"continue\":true}}",
        "{\"assistant\":\"The marker is marker-9F31-headless-read.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider", "mock",
        "--model",    "mock-agent",
        // Deliberately NO --approval-mode: the flagless default is the thing
        // under test.
        "--print",    "--output-format",
        "json",       "--max-turns",
        "2",          "summarise readme.txt",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    // The Read was not refused.
    const denials = obj.get("permission_denials") orelse return error.MissingField;
    if (denials.array.items.len != 0) {
        std.debug.print("\n--- unexpected permission_denials:\n{s}\n", .{result.stdout});
    }
    try testing.expectEqual(@as(usize, 0), denials.array.items.len);

    // And a turn that finished INSIDE `--max-turns 2` reports itself honestly.
    // `num_turns` counts model round trips (a tool round plus the final reply
    // is 2) while the cap is measured in tool rounds, so re-deriving the cap
    // from `num_turns >= max_turns` turned every normally-completed run into
    // `error_max_turns` / `is_error: true` / exit 1.
    try testing.expectEqualStrings("success", try objectString(obj, "subtype"));
    try testing.expectEqual(@as(i64, 2), obj.get("num_turns").?.integer);
    try testing.expect(!obj.get("is_error").?.bool);
}

test "--max-turns still reports error_max_turns when the cap is what stopped the turn" {
    // The companion of the case above: the honest `error_max_turns` must not
    // be lost while fixing the false one. The same tool round is scripted
    // forever and the cap is 2, so the model is still asking for tool calls
    // when its last permitted round runs -- the loop, not the model, ends the
    // turn. Reporting that as `success` (with an empty answer, since the mock
    // never produced a final text) is exactly what the removed
    // `num_turns >= max_turns` override was hiding.
    //
    // The scripted round repeats verbatim, so the no-progress guard is also
    // watching here -- but it now needs a streak of repeats whose tool RESULTS
    // also match (`NO_PROGRESS_REPEAT_LIMIT`, `buildRoundSignature`), which two
    // rounds cannot supply. The cap is what ends this turn, which is the point:
    // when both readings apply the cap outranks the stall, because "ran out of
    // rounds" is the more specific diagnosis and the one with a remedy.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/readme.txt", .data = "marker-4C02-capped\n" });
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    const responses = [_][]const u8{
        "{\"assistant\":\"Reading again.\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"path\":\"readme.txt\"}}],\"control\":{\"continue\":true}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider", "mock",
        "--model",    "mock-agent",
        "--print",    "--output-format",
        "json",       "--max-turns",
        "2",          "keep reading readme.txt",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("error_max_turns", try objectString(obj, "subtype"));
    try testing.expectEqualStrings("max_turns", try objectString(obj, "stop_reason"));
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expect(result.exit_code != 0);
}

test "a turn that ends on a typed-out tool call exits non-zero, not 0 with markup" {
    // The output contract, end to end through the real binary. A model that
    // writes its tool call into the MESSAGE BODY leaves the structured
    // tool-call channel empty, so every extractor reports "no tool calls" and
    // the loop reads that as a finished answer: live-seen on a local GLM
    // model, which ended a turn on raw `<tool_call>Monitor<arg_key>...` and
    // exited 0 with nothing executed. Exit 0 is the one signal an automated
    // caller trusts, so this is the worst shape the failure could take.
    //
    // `intent_reprompt_enabled = false` is the discriminating configuration:
    // with the nudge loop off there is no recovery round at all, so only the
    // end-of-turn contract stands between the markup and a successful-looking
    // run. An operator who turned the nudge off must still not be told the
    // work was done.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    try tmp.dir.createDirPath(rt.io(), ".zcode");
    try tmp.dir.writeFile(rt.io(), .{
        .sub_path = ".zcode/config.toml",
        .data = "intent_reprompt_enabled = false\n",
    });
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // The verbatim shape of the live stall, reaching for a `Monitor` tool
    // zcode does not have, with `tool_calls` empty exactly as the provider
    // handed it over.
    const responses = [_][]const u8{
        "{\"assistant\":\"I'll wait for the background task to exit using Monitor." ++
            "<tool_call>Monitor<arg_key>command</arg_key><arg_value>wait</arg_value></tool_call>\"," ++
            "\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider", "mock",
        "--model",    "mock-agent",
        "--print",    "--output-format",
        "json",       "run the build in the background and wait for it",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    // The run is reported as a failure, and the process says so.
    try testing.expectEqualStrings("error_during_execution", try objectString(obj, "subtype"));
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expect(result.exit_code != 0);

    // And the "answer" is a diagnostic, not the markup -- which also names
    // the tool the model was reaching for, the one clue a user needs here.
    const answer = try objectString(obj, "result");
    try testing.expect(std.mem.indexOf(u8, answer, "<tool_call>") == null);
    try testing.expect(std.mem.indexOf(u8, answer, "<arg_key>") == null);
    try testing.expect(std.mem.indexOf(u8, answer, "Monitor") != null);
}

test "bench-r17: re-running the same failing command until it passes is not a stall" {
    // The real-model `recover-from-failing-command` fault, end to end.
    //
    // The no-progress stall guard compared only the model's TEXT and its tool
    // calls' name/args across two consecutive rounds, and its own premise was
    // "re-running the same tool with the same args yields the same result".
    // That premise is false for any stateful command, and false in the single
    // most common shape of real work: "run the check, fix what it reports, run
    // it again until it is green" issues byte-identical
    // `Bash {command: "/bin/sh verify.sh"}` calls whose whole point is that the
    // second one comes back different.
    //
    // So the guard fired on the round the script started PASSING, set
    // `.no_progress`, and `sdk/headless.mapTerminalReason` turned that into
    // `error_during_execution` + exit 1 -- on a run whose check had just gone
    // green. Folding the previous round's tool RESULTS into the signature is
    // what tells the two apart.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    // Fails its first run, passes every run after -- the state the signature
    // could not see. Also logs each run so the test can prove it really ran
    // twice rather than having been short-circuited.
    try tmp.dir.writeFile(rt.io(), .{
        .sub_path = "workspace/verify.sh",
        .data =
        \\echo run >> runs.log
        \\if [ -f .verified ]; then
        \\  echo "verify: OK, 3 checks passed"
        \\  exit 0
        \\fi
        \\: > .verified
        \\echo "verify: FAILED, 1 check failed"
        \\exit 1
        \\
        ,
    });
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // Rounds 1 and 2 are BYTE-IDENTICAL, which is the whole point: the only
    // thing that differs between them is what the script returned.
    const repeated_round = "{\"assistant\":\"I'll run the verification script.\"," ++
        // `/bin/sh` by absolute path: the spawned binary runs with an almost
        // empty environment, so nothing should hinge on a PATH lookup.
        "\"tool_calls\":[{\"name\":\"Bash\",\"args\":{\"command\":\"/bin/sh verify.sh\"}}]," ++
        "\"control\":{\"continue\":true}}";
    const responses = [_][]const u8{
        repeated_round,
        repeated_round,
        "{\"assistant\":\"The verification script passes now.\",\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",      "mock",
        "--model",         "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode", "tiered-auto",
        // This case is about the turn loop, not the sandbox: the script has to
        // be able to write its own state file on both platforms.
        "--sandbox",       "danger-full-access",
        "--print",         "--output-format",
        "json",            "run verify.sh, fix what it reports, and run it again until it passes",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    // The run succeeded, and the answer is the model's, not a stall message.
    try testing.expectEqualStrings("success", try objectString(obj, "subtype"));
    try testing.expect(!obj.get("is_error").?.bool);
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "result"), "passes now") != null);
    // The error arm's fields belong to the error arm only.
    try testing.expect(obj.get("error") == null);
    try testing.expect(obj.get("errors") == null);

    // Three model round trips: two tool rounds and the final answer. Pinned so
    // the case cannot pass by the turn ending early for some other reason.
    try testing.expectEqual(@as(i64, 3), obj.get("num_turns").?.integer);

    // And the second run really happened: the guard used to end the turn
    // before it, so the script was never re-run after the fix. Two lines also
    // prove the script itself did the thing the digest depends on -- the first
    // run failed, the second passed.
    const runs = tmp.dir.readFileAlloc(rt.io(), "workspace/runs.log", testing.allocator, .limited(1024)) catch |err| {
        std.debug.print(
            "\n--- runs.log unreadable ({s}); the script never ran. stdout:\n{s}\n--- stderr:\n{s}\n--- end ---\n",
            .{ @errorName(err), result.stdout, result.stderr },
        );
        return err;
    };
    defer testing.allocator.free(runs);
    try testing.expectEqualStrings("run\nrun\n", runs);
    // The state file the second run keyed off exists, i.e. run 1 took the
    // failing branch and run 2 the passing one.
    try tmp.dir.access(rt.io(), "workspace/.verified", .{});
}

test "bench-r17: a real stall reports the reason, not the model's own prose" {
    // The companion of the case above: the honest stall must still stop the
    // turn, and the failure it reports must say WHY.
    //
    // The guard broke out of the loop with `final_text` still holding the
    // model's last assistant text, and `sdk/output.serializeResult` copies
    // `result_text` into `result`, `error` AND `errors[]` on an error subtype.
    // So a caller that read `error` to find out what went wrong was handed a
    // fragment of the model's narration -- "I'll create both." -- as the
    // reason the run failed. Every other loop-internal abort (the
    // schema-attempt cap, the output-contract backstop) already replaced the
    // text with a diagnosis first; this one did not.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // One round, scripted forever: the same narration, the same call, and a
    // deterministic result that never changes. Nothing about this turn is
    // moving, and no amount of extra rounds would change that.
    const responses = [_][]const u8{
        "{\"assistant\":\"I'll create both.\"," ++
            "\"tool_calls\":[{\"name\":\"Bash\",\"args\":{\"command\":\"echo stalled\"}}]," ++
            "\"control\":{\"continue\":true}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",      "mock",
        "--model",         "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode", "tiered-auto",
        "--sandbox",       "danger-full-access",
        "--print",         "--output-format",
        "json",            "create both files",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    try testing.expect(result.exit_code != 0);
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expectEqualStrings("error_during_execution", try objectString(obj, "subtype"));

    // The reported failure is a diagnosis of the stall, and the model's prose
    // is nowhere in the three fields a consumer reads to learn what happened.
    const answer = try objectString(obj, "result");
    const error_text = try objectString(obj, "error");
    const errors = obj.get("errors").?.array.items;
    try testing.expect(std.mem.indexOf(u8, answer, "no progress") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "I'll create both.") == null);
    try testing.expect(std.mem.indexOf(u8, error_text, "I'll create both.") == null);
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expect(std.mem.startsWith(u8, errors[0].string, "no_progress"));

    // The guard still stops the turn well short of the 30-round default, so
    // the extra tolerance it now carries has not turned it into a no-op.
    try testing.expect(obj.get("num_turns").?.integer < 30);

    // And the diagnosis is actionable rather than a verdict on the model: it
    // says zcode already reported the repeat to the model and gave it another
    // round, and it accounts for what the turn had applied before stopping.
    // Without those two facts a caller cannot tell a premature cut-off from a
    // real stall, or know whether anything is half-written.
    try testing.expect(std.mem.indexOf(u8, answer, "given the model a further round") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "nothing is half-applied") != null);
}

test "bench-r22: a stall the model recovers from is not reported as a failure" {
    // The `nested-claude-md-rules` fault from the round-21 live sweep: a run
    // that took 21 turns ending in 13 consecutive Bash calls, was stopped by
    // the no-progress guard, and exited 1 with `error_during_execution` and a
    // message blaming the model -- on a task whose artifact was already
    // complete on disk. The hidden check passed; the CLI reported a failure.
    //
    // The guard fired correctly: three identical rounds with identical
    // results. What was wrong was that the only party able to end the stall
    // was never told it was in one. The model's view is N byte-identical tool
    // results and nothing else -- no statement that they are identical, none
    // that the next will be too, and none that "the work is done, just say so"
    // is an option. So the guard now NAMES the repeat in the tool results and
    // spends one more round before giving up.
    //
    // Three identical rounds here, then a final answer. Under the old guard
    // round three ended the turn with `error_during_execution` and exit 1;
    // under this one round three carries the notice and the fourth response is
    // accepted as the answer it is.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // Byte-identical rounds whose result cannot change: `NO_PROGRESS_REPEAT_LIMIT`
    // is 2, so the third one is the round the guard reaches its limit on.
    const repeated_round = "{\"assistant\":\"Checking the rules once more.\"," ++
        "\"tool_calls\":[{\"name\":\"Bash\",\"args\":{\"command\":\"echo unchanged\"}}]," ++
        "\"control\":{\"continue\":true}}";
    const responses = [_][]const u8{
        repeated_round,
        repeated_round,
        repeated_round,
        "{\"assistant\":\"The nested rules are already applied; nothing further to do.\"," ++
            "\"tool_calls\":[],\"control\":{\"continue\":false}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",      "mock",
        "--model",         "mock-agent",
        // Legacy auto-approve: see `mock_scripted_approval_mode_note`.
        "--approval-mode", "tiered-auto",
        "--sandbox",       "danger-full-access",
        "--print",         "--output-format",
        "json",            "apply the nested CLAUDE.md rules",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    // A run the model finished is a success, and the answer is the model's.
    try testing.expectEqualStrings("success", try objectString(obj, "subtype"));
    try testing.expect(!obj.get("is_error").?.bool);
    try testing.expect(std.mem.indexOf(u8, try objectString(obj, "result"), "already applied") != null);
    try testing.expect(obj.get("error") == null);
    try testing.expect(obj.get("errors") == null);
    // The guard did not swallow a round: three tool rounds plus the answer.
    try testing.expectEqual(@as(i64, 4), obj.get("num_turns").?.integer);
}

test "bench-r22: a stall that outlives the warning names the work already applied" {
    // The other half: being told once is the recovery, not a reprieve. A model
    // that keeps repeating after the notice still ends the turn as
    // `error_during_execution` with a non-zero exit -- the turn produced no
    // written answer, and the documented result subtypes have nothing else to
    // say about that.
    //
    // What the message must add is the part a caller cannot get anywhere else:
    // what the turn had already DONE. The repeated call here is a `Write`, so
    // the stop lands on a turn that really did change the workspace, and the
    // diagnosis has to account for it rather than read as "nothing happened".
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io(), "workspace");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home_dir);
    const workspace_dir = try realPathAlloc(testing.allocator, tmp.dir, "workspace");
    defer testing.allocator.free(workspace_dir);

    // One round, scripted forever. Re-writing the same bytes to the same path
    // returns the same result every time, so the signature repeats -- and the
    // file is genuinely on disk when the guard gives up.
    const responses = [_][]const u8{
        "{\"assistant\":\"Writing the summary.\"," ++
            "\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"summary.txt\",\"content\":\"done\\n\"}}]," ++
            "\"control\":{\"continue\":true}}",
    };
    const scripted = try scriptResponsesJson(testing.allocator, responses[0..]);
    defer testing.allocator.free(scripted);

    const result = try runZcodeWithEnvAtPath(testing.allocator, &.{
        "--provider",      "mock",
        "--model",         "mock-agent",
        "--approval-mode", "tiered-auto",
        "--sandbox",       "danger-full-access",
        "--print",         "--output-format",
        "json",            "write the summary",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
        .{ .key = "ZCODE_MOCK_RESPONSES", .value = scripted },
    }, workspace_dir);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const obj = parsed.value.object;

    // Still a failure, and still typed as one: the turn ended with no answer.
    try testing.expect(result.exit_code != 0);
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expectEqualStrings("error_during_execution", try objectString(obj, "subtype"));

    const answer = try objectString(obj, "result");
    // The repeat was reported to the model first -- so this is a stall that
    // survived the recovery attempt, not a guard that cut the turn short.
    try testing.expect(std.mem.indexOf(u8, answer, "given the model a further round") != null);
    // And the work the turn applied is accounted for, by tool name.
    try testing.expect(std.mem.indexOf(u8, answer, "Work already applied") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "Write") != null);
    // The file really is there, which is what makes the accounting true rather
    // than boilerplate.
    try tmp.dir.access(rt.io(), "workspace/summary.txt", .{});
}

test "prompt inspect summary reports skipped preprocessor and omits packets" {
    const result = try runZcode(testing.allocator, &.{ "prompt", "inspect", "--json", "--summary", "fix", "tests" });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();

    const obj = parsed.value.object;
    try testing.expect(obj.get("summary").?.bool);
    try testing.expect(obj.get("preprocessor_skipped").?.bool);
    try testing.expect(obj.get("system_prompt") == null);
    try testing.expect(obj.get("user_prompt_packet") == null);
}

test "prompt inspect exits cleanly when stdout pipe closes" {
    const exe_path = try realPathAlloc(testing.allocator, std.Io.Dir.cwd(), "zig-out/bin/zcode");
    defer testing.allocator.free(exe_path);

    const result = std.process.run(testing.allocator, rt.io(), .{
        // Provide a fixed session key inline: this test runs the binary
        // through bash (not the runZcode* harness), so it would otherwise
        // inherit an environment with no key and, on a headless CI runner
        // with no usable keychain, fail closed at store init with
        // InvalidSessionKey before ever reaching the pipe.
        .argv = &.{ "/bin/bash", "-o", "pipefail", "-c", "ZCODE_SESSION_KEY=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff \"$1\" prompt inspect --json fix tests | head -c 80", "bash", exe_path },
        .stdout_limit = .limited(1 * 1024 * 1024),
        .stderr_limit = .limited(1 * 1024 * 1024),
    }) catch |err| {
        return err;
    };
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 1,
    };
    try testing.expectEqual(@as(u8, 0), exit_code);
    try testing.expect(result.stdout.len > 0);
}

// ── bench-r23: an `outputStyle` setting that resolves to no style ──────────
//
// output-styles, "Change your output style": "A value that doesn't match a
// style name exactly, such as `explanatory`, gives you the Default style." A
// configured name can miss for documented reasons -- a style renamed by its
// frontmatter is unselectable by its file name, and a settings file can
// outlive the style directory it names -- so the session has to start anyway.

/// Lay out a workspace whose project settings select `style_name` and whose
/// `.claude/output-styles/` holds one style file, plus a HOME that carries no
/// user-scope config.
const StyleWorkspace = struct {
    home: []u8,
    workspace: []u8,

    fn init(
        allocator: std.mem.Allocator,
        tmp: *std.testing.TmpDir,
        style_name: []const u8,
        style_file: []const u8,
        style_body: []const u8,
    ) !StyleWorkspace {
        try tmp.dir.createDirPath(rt.io(), "home");
        try tmp.dir.createDirPath(rt.io(), "workspace/.claude/output-styles");

        const settings = try std.fmt.allocPrint(allocator, "{{\"outputStyle\":\"{s}\"}}\n", .{style_name});
        defer allocator.free(settings);
        try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/.claude/settings.json", .data = settings });

        const style_path = try std.fmt.allocPrint(allocator, "workspace/.claude/output-styles/{s}", .{style_file});
        defer allocator.free(style_path);
        try tmp.dir.writeFile(rt.io(), .{ .sub_path = style_path, .data = style_body });

        const home = try realPathAlloc(allocator, tmp.dir, "home");
        errdefer allocator.free(home);
        const workspace = try realPathAlloc(allocator, tmp.dir, "workspace");
        return .{ .home = home, .workspace = workspace };
    }

    /// Re-point the project settings at a different style name, leaving the
    /// style file alone. Used to run the same workspace as a positive control.
    fn setStyle(
        self: *const StyleWorkspace,
        allocator: std.mem.Allocator,
        tmp: *std.testing.TmpDir,
        style_name: []const u8,
    ) !void {
        _ = self;
        const settings = try std.fmt.allocPrint(allocator, "{{\"outputStyle\":\"{s}\"}}\n", .{style_name});
        defer allocator.free(settings);
        try tmp.dir.writeFile(rt.io(), .{ .sub_path = "workspace/.claude/settings.json", .data = settings });
    }

    fn deinit(self: *StyleWorkspace, allocator: std.mem.Allocator) void {
        allocator.free(self.home);
        allocator.free(self.workspace);
    }
};

/// `prompt inspect` runs the same `AgentRuntime` constructor an ordinary
/// session does -- the one that used to refuse an unresolved style -- and
/// reports the rendered system prompt, so one run answers both "did the
/// session start?" and "did the style apply?".
fn inspectSystemPrompt(allocator: std.mem.Allocator, ws: StyleWorkspace) !RunResult {
    return runZcodeWithEnvAtPath(allocator, &.{
        "prompt", "inspect", "--json", "hi",
    }, &.{
        .{ .key = "HOME", .value = ws.home },
    }, ws.workspace);
}

test "bench-r23: an outputStyle naming a renamed style starts the session without it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `bench-named.md` sets `name: BenchNamed`, so `bench-named` names no
    // style that exists. This used to abort startup with
    // `error: unknown output style 'bench-named'` and exit 2.
    var ws = try StyleWorkspace.init(testing.allocator, &tmp, "bench-named", "bench-named.md", "---\n" ++
        "name: BenchNamed\n" ++
        "description: A bench harness style with its own name\n" ++
        "keep-coding-instructions: true\n" ++
        "---\n\n" ++
        "Follow the bench house style, codename MI-NAMEDSTYLE-7B41.\n");
    defer ws.deinit(testing.allocator);

    const result = try inspectSystemPrompt(testing.allocator, ws);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const system_prompt = try objectString(parsed.value.object, "system_prompt");

    // Failing open must not become a basename fallback: a style the author
    // deliberately renamed out of reach stays out of reach.
    try testing.expect(std.mem.indexOf(u8, system_prompt, "MI-NAMEDSTYLE-7B41") == null);

    // Positive control, so the absence above cannot pass because the settings
    // file was never read at all: the same style, selected by the name its
    // frontmatter gives it, does reach the prompt.
    try ws.setStyle(testing.allocator, &tmp, "BenchNamed");
    const selected = try inspectSystemPrompt(testing.allocator, ws);
    defer testing.allocator.free(selected.stdout);
    defer testing.allocator.free(selected.stderr);

    try expectExitZero(selected);

    var selected_parsed = try parseJsonOutput(testing.allocator, selected.stdout);
    defer selected_parsed.deinit();
    const selected_prompt = try objectString(selected_parsed.value.object, "system_prompt");
    try testing.expect(std.mem.indexOf(u8, selected_prompt, "MI-NAMEDSTYLE-7B41") != null);
}

test "bench-r23: an outputStyle naming a style with unparseable frontmatter still applies it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The frontmatter does not parse, so every field defaults and the style
    // loads under its file name -- which is the name `outputStyle` gives. The
    // lenient line scanner used to load it as `[unclosed` instead, leaving
    // `bench-broken` unresolvable and the house style silently dropped.
    var ws = try StyleWorkspace.init(testing.allocator, &tmp, "bench-broken", "bench-broken.md", "---\n" ++
        "name: [unclosed\n" ++
        "  : : :\n" ++
        "keep-coding-instructions: true\n" ++
        "---\n\n" ++
        "Follow the bench house style, codename MI-BROKENSTYLE-4E09.\n");
    defer ws.deinit(testing.allocator);

    const result = try inspectSystemPrompt(testing.allocator, ws);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try expectExitZero(result);

    var parsed = try parseJsonOutput(testing.allocator, result.stdout);
    defer parsed.deinit();
    const system_prompt = try objectString(parsed.value.object, "system_prompt");

    if (std.mem.indexOf(u8, system_prompt, "MI-BROKENSTYLE-4E09") == null) {
        std.debug.print("\n--- system prompt missing the style body:\n{s}\n", .{system_prompt});
    }
    try testing.expect(std.mem.indexOf(u8, system_prompt, "MI-BROKENSTYLE-4E09") != null);
}

test "bench-r23: an explicit --output-style that names nothing is still refused" {
    // The other provenance. Nobody passes `--output-style investigate`
    // (missing 'd') wanting default-style output, so the flag keeps its
    // fail-loud diagnostic while the settings value above fails open.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io(), "home");
    const home_dir = try realPathAlloc(testing.allocator, tmp.dir, "home");
    defer testing.allocator.free(home_dir);

    const result = try runZcodeWithEnv(testing.allocator, &.{
        "prompt", "inspect", "--json", "--output-style", "zzzz-bogus", "hi",
    }, &.{
        .{ .key = "HOME", .value = home_dir },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try testing.expectEqual(@as(u8, 2), result.exit_code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "error: unknown output style 'zzzz-bogus'") != null);
}
