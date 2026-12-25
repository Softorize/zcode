const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const config_parse = @import("config_parse.zig");
const egress = @import("egress.zig");
const env = @import("env.zig");
const file_integrity = @import("file_integrity.zig");
const jwks_cache = @import("jwks_cache.zig");
const oidc = @import("oidc.zig");
const rbac = @import("../policy/rbac.zig");
const keychain = @import("keychain.zig");
const logger_mod = @import("logger.zig");
const paths = @import("paths.zig");
const policy_load = @import("../policy/policy_load.zig");
const private_net = @import("private_net.zig");
const providers = @import("../providers/mod.zig");
const sandbox = @import("sandbox.zig");
const sandbox_settings = @import("sandbox_settings.zig");
const ssrf_guard = @import("ssrf_guard.zig");
const managed_lock = @import("managed_lock.zig");
const settings_sources = @import("settings_sources.zig");
const workspace_trust = @import("workspace_trust.zig");
const workspace_dirs = @import("workspace_dirs.zig");

const Status = enum {
    pass,
    warn,
    fail,

    fn label(self: Status) []const u8 {
        return switch (self) {
            .pass => "PASS",
            .warn => "WARN",
            .fail => "FAIL",
        };
    }

    fn json(self: Status) []const u8 {
        return switch (self) {
            .pass => "pass",
            .warn => "warn",
            .fail => "fail",
        };
    }
};

const Check = struct {
    id: []const u8,
    status: Status,
    message: []u8,

    fn deinit(self: *Check, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    json: bool,
    writer: anytype,
) !bool {
    var checks = std.array_list.Managed(Check).init(allocator);
    defer {
        for (checks.items) |*check| check.deinit(allocator);
        checks.deinit();
    }

    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);

    // Every check here is about THIS machine. The two that looked for a zcode
    // source checkout in cwd (`fleet_release`, `vscode_extension`) warned on
    // every end-user host and are gone; release integrity is verified with
    // the release assets (docs/security/VERIFY_RELEASE.md).
    try checkPlatform(allocator, &checks);
    try checkManagedConfig(allocator, cfg, &checks);
    try checkManagedBaseline(allocator, cfg, &checks);
    try checkWideningSettings(allocator, cwd, cfg, &checks);
    try checkApiAuth(allocator, cfg, &checks);
    try checkSandbox(allocator, cfg, &checks);
    try checkEgress(allocator, cfg, &checks);
    try checkPrivacyPosture(allocator, cfg, &checks);
    try checkTelemetry(allocator, cfg, &checks);
    try checkAudit(allocator, cfg, &resolved, &checks);
    try checkUpdatePolicy(allocator, cfg, &checks);
    try checkKeychain(allocator, cfg, &checks);
    try checkManagedVersionGates(allocator, &checks);
    try checkPolicyBundle(allocator, &resolved, &checks);
    try checkControlPlaneSync(allocator, cfg, &checks);
    try checkPluginPolicy(allocator, cfg, &checks);

    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;
    for (checks.items) |check| switch (check.status) {
        .pass => pass_count += 1,
        .warn => warn_count += 1,
        .fail => fail_count += 1,
    };

    if (json) {
        try writeJson(writer, checks.items, pass_count, warn_count, fail_count);
    } else {
        try writer.writeAll("zcode enterprise doctor\n\n");
        for (checks.items) |check| {
            try writer.print("{s} {s}: {s}\n", .{ check.status.label(), check.id, check.message });
        }
        try writer.print("\nSummary: {d} pass, {d} warn, {d} fail\n", .{ pass_count, warn_count, fail_count });
    }

    return fail_count == 0;
}

/// `doctor enterprise` when the configuration could not be loaded at all
/// (OPS-10): one `config_load` fail naming the problem, plus the checks that
/// need no configuration, in the same text/JSON shape as `run`. Returns
/// whether the report has no failures (it never does).
pub fn reportUnloadableConfig(
    allocator: std.mem.Allocator,
    err: anyerror,
    problem: ?[]const u8,
    json: bool,
    writer: anytype,
) !bool {
    var checks = std.array_list.Managed(Check).init(allocator);
    defer {
        for (checks.items) |*check| check.deinit(allocator);
        checks.deinit();
    }
    try checkPlatform(allocator, &checks);
    if (problem) |p| {
        try add(&checks, allocator, "config_load", .fail, "configuration could not be loaded, so zcode does not run: {s} ({s})", .{ p, @errorName(err) });
    } else {
        try add(&checks, allocator, "config_load", .fail, "configuration could not be loaded, so zcode does not run: {s}; run any zcode command to see the file and line", .{@errorName(err)});
    }
    try checkManagedVersionGates(allocator, &checks);

    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;
    for (checks.items) |check| switch (check.status) {
        .pass => pass_count += 1,
        .warn => warn_count += 1,
        .fail => fail_count += 1,
    };
    if (json) {
        try writeJson(writer, checks.items, pass_count, warn_count, fail_count);
    } else {
        try writer.writeAll("zcode enterprise doctor\n\n");
        for (checks.items) |check| {
            try writer.print("{s} {s}: {s}\n", .{ check.status.label(), check.id, check.message });
        }
        try writer.print("\nSummary: {d} pass, {d} warn, {d} fail\n", .{ pass_count, warn_count, fail_count });
    }
    return fail_count == 0;
}

/// Managed files this zcode skips because they set a `min_zcode_version`
/// above it (OPS-10). Their settings are not in force on this machine.
fn checkManagedVersionGates(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    const managed_path = (try config_parse.resolveManagedConfigPath(allocator)) orelse return;
    defer allocator.free(managed_path);
    var dropins = config_parse.listManagedDropInFiles(allocator, managed_path) catch std.array_list.Managed([]u8).init(allocator);
    defer config_parse.deinitManagedDropInFiles(allocator, &dropins);
    var files = std.array_list.Managed([]const u8).init(allocator);
    defer files.deinit();
    try files.append(managed_path);
    for (dropins.items) |d| try files.append(d);
    for (files.items) |path| {
        const min = config_parse.managedFileSkippedFor(allocator, path) orelse continue;
        defer allocator.free(min);
        try add(checks, allocator, "managed_version_gate", .warn, "{s} requires zcode {s} or later and is skipped by this zcode; its settings are not in force here", .{ path, min });
    }
}

/// cli-flags-28: `zcode doctor` (no subcommand) -- a GENERAL installation
/// health check, distinct from `doctor enterprise`'s managed-policy-specific
/// checks. Mirrors the reference: "Check the health of your Claude Code
/// installation. Reads settings files in the current directory without a
/// trust prompt. For a full checkup that can also fix issues, run /doctor
/// in a session." Reuses the same Check/Status machinery and JSON output
/// shape as `run` (enterprise doctor) so `--json` behaves identically.
pub fn runGeneral(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    json: bool,
    writer: anytype,
) !bool {
    var checks = std.array_list.Managed(Check).init(allocator);
    defer {
        for (checks.items) |*check| check.deinit(allocator);
        checks.deinit();
    }

    try checkPlatform(allocator, &checks);
    try checkConfigValidity(allocator, cfg, &checks);
    try checkProviderConfigured(allocator, cfg, &checks);
    try checkProviderBaseUrl(allocator, cfg, &checks);
    try checkKeychain(allocator, cfg, &checks);
    try checkAuditWritable(allocator, &checks);
    try checkWorkspaceSettingsFiles(allocator, cwd, &checks);

    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;
    for (checks.items) |check| switch (check.status) {
        .pass => pass_count += 1,
        .warn => warn_count += 1,
        .fail => fail_count += 1,
    };

    if (json) {
        try writeJson(writer, checks.items, pass_count, warn_count, fail_count);
    } else {
        try writer.writeAll("zcode doctor\n\n");
        for (checks.items) |check| {
            try writer.print("{s} {s}: {s}\n", .{ check.status.label(), check.id, check.message });
        }
        try writer.print(
            "\nSummary: {d} pass, {d} warn, {d} fail\nFor a full checkup that can also fix issues, run /doctor in a session.\n",
            .{ pass_count, warn_count, fail_count },
        );
    }

    return fail_count == 0;
}

fn checkConfigValidity(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    cfg.validate() catch |err| {
        try add(checks, allocator, "config_valid", .fail, "loaded configuration failed validation: {s}", .{@errorName(err)});
        return;
    };
    try add(checks, allocator, "config_valid", .pass, "configuration is well-formed", .{});
}

fn checkProviderConfigured(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    // Providers that don't require an API key to reach a local/mock
    // server. `openai-compatible` is here because a self-hosted vLLM /
    // llama.cpp / LM Studio server ignores the Authorization header
    // unless it was started with one, so zcode sends a placeholder (see
    // `providers/openai.zig`). Warning about a missing key for a working
    // endpoint would send people hunting a credential that does not
    // exist; what that provider actually needs is a base URL, and
    // `checkProviderBaseUrl` is the check for that.
    const no_key_needed = [_][]const u8{ "local", "ollama", "mock", "openai-compatible" };
    for (no_key_needed) |p| {
        if (std.ascii.eqlIgnoreCase(cfg.default_provider, p)) {
            try add(checks, allocator, "provider_configured", .pass, "default provider '{s}' does not require an API key", .{cfg.default_provider});
            return;
        }
    }
    if (try credentialSource(allocator, cfg)) |source| {
        try add(checks, allocator, "provider_configured", .pass, "an API key for '{s}' is available from {s}", .{ cfg.default_provider, source });
        return;
    }
    try add(
        checks,
        allocator,
        "provider_configured",
        .warn,
        "no API key configured for '{s}' -- run `zcode keychain set {s} <key>` or set the provider's *_API_KEY env var",
        .{ cfg.default_provider, cfg.default_provider },
    );
}

/// Where a run would get the default provider's credential, in the order
/// `providers/mod.zig`'s `makeProviderConfig` resolves it: the provider's
/// environment variable, the credential helper, the OS keychain, then the
/// plaintext config. Null when none of them has one.
///
/// OPS-20: this check used to look at the plaintext config alone, so the
/// two RECOMMENDED setups -- `zcode keychain set` and an exported
/// `*_API_KEY` -- both got "no API key configured". The keychain is probed
/// for presence only; the secret is freed unread.
fn credentialSource(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !?[]const u8 {
    const provider = cfg.default_provider;
    for (provider_key_env) |entry| {
        if (!std.ascii.eqlIgnoreCase(provider, entry[0])) continue;
        if (envSet(entry[1])) return "the environment";
        if (entry[2].len > 0 and envSet(entry[2])) return "the environment";
    }
    if (@import("credential_helper.zig").configured(allocator)) return "the credential helper";
    if (keychain.get(allocator, provider)) |secret| {
        allocator.free(secret);
        return "the keychain";
    } else |_| {}
    if (cfg.provider_api_key.len > 0) return "the config file";
    return null;
}

/// provider, API key variable, alternative variable (or "").
const provider_key_env = [_][3][]const u8{
    .{ "openai", "OPENAI_API_KEY", "" },
    .{ "openai-compatible", "OPENAI_COMPAT_API_KEY", "" },
    .{ "deepseek", "DEEPSEEK_API_KEY", "" },
    .{ "anthropic", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN" },
    .{ "gemini", "GEMINI_API_KEY", "" },
    .{ "groq", "GROQ_API_KEY", "" },
    .{ "openrouter", "OPENROUTER_API_KEY", "" },
    .{ "azure", "AZURE_OPENAI_API_KEY", "" },
    .{ "azure-openai", "AZURE_OPENAI_API_KEY", "" },
};

/// Set and not blank -- an exported empty variable is not a credential
/// (`providers/mod.zig` `envCredential`).
fn envSet(name: []const u8) bool {
    const v = env.getenv(name) orelse return false;
    return std.mem.trim(u8, v, " \t\r\n").len > 0;
}

/// Say what the egress policy will make of the provider base URL this
/// run would use, and -- when it is plain HTTP -- what its host actually
/// resolves to.
///
/// This is the check `error.UrlPolicyDenied` points at. A refusal from
/// deep inside the transport can only say "refused"; by the time anyone
/// reads it they want to know whether their `.local` name resolves to
/// the LAN address they think it does, whether a public AAAA record is
/// the reason, and whether `openai-compatible` would have been accepted
/// where `openai` was not. All three are answerable here, before a
/// request is made.
fn checkProviderBaseUrl(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    checks: *std.array_list.Managed(Check),
) !void {
    const configured = try effectiveProviderBaseUrl(allocator, cfg);
    defer if (configured) |owned| allocator.free(owned.url);
    const target = configured orelse {
        try add(checks, allocator, "provider_base_url", .pass, "no provider base URL override; '{s}' uses its default endpoint over HTTPS", .{cfg.default_provider});
        return;
    };

    const policy: egress.Policy = .{
        // The question is what THIS provider would be allowed, so the
        // check has to ask with the same grant the adapter carries.
        .allow_private_network_plaintext = providerAllowsPrivatePlaintext(cfg.default_provider),
    };
    // `checkUrlVerdict`, not `checkUrl`: this check predicts what the
    // PROVIDER TRANSPORT will decide, and that transport pins the
    // connection (curl `--resolve`), so it is the form that may resolve
    // a `.local` name. Asking the unpinnable form would report a
    // deny_scheme the real request does not produce.
    const decision = egress.checkUrlVerdict(allocator, target.url, policy).decision;
    const host = ssrf_guard.extractHost(target.url) orelse {
        try add(checks, allocator, "provider_base_url", .fail, "{s} is not a URL with a host: {s}", .{ target.source, target.url });
        return;
    };

    if (decision == .allow) {
        if (std.ascii.startsWithIgnoreCase(target.url, "https://")) {
            try add(checks, allocator, "provider_base_url", .pass, "{s} is HTTPS and permitted: {s}", .{ target.source, target.url });
        } else {
            const class = private_net.classifyHost(host);
            try add(checks, allocator, "provider_base_url", .pass, "{s} is plain HTTP and permitted because '{s}' is {s}: {s}", .{ target.source, host, class.describe(), target.url });
        }
        return;
    }

    const class = private_net.classifyHost(host);
    switch (decision) {
        .deny_allowlist => try add(checks, allocator, "provider_base_url", .fail, "{s} host '{s}' is not on egress_allowlist: {s}", .{ target.source, host, target.url }),
        .deny_denylist => try add(checks, allocator, "provider_base_url", .fail, "{s} host '{s}' is on the egress deny list: {s}", .{ target.source, host, target.url }),
        .deny_ssrf => try add(checks, allocator, "provider_base_url", .fail, "{s} host '{s}' resolves to {s}, which no provider endpoint may be: {s}", .{ target.source, host, class.describe(), target.url }),
        .deny_scheme => {
            if (std.ascii.startsWithIgnoreCase(target.url, "http://") or std.ascii.startsWithIgnoreCase(target.url, "ws://")) {
                if (class == .public) {
                    try add(checks, allocator, "provider_base_url", .fail, "{s} is plain HTTP to '{s}', which is {s} -- the API key and prompt body would cross it in clear; put TLS in front of it or use an https:// URL: {s}", .{ target.source, host, class.describe(), target.url });
                } else if (class == .unresolved) {
                    try add(checks, allocator, "provider_base_url", .fail, "{s} is plain HTTP to '{s}', and that name does not resolve on this machine, so zcode cannot tell it is local; check DNS/mDNS or use the host's address: {s}", .{ target.source, host, target.url });
                } else if (!providerAllowsPrivatePlaintext(cfg.default_provider)) {
                    try add(checks, allocator, "provider_base_url", .fail, "{s} is plain HTTP to '{s}' ({s}), which provider '{s}' does not permit -- use the `openai-compatible` provider for an on-prem OpenAI server: {s}", .{ target.source, host, class.describe(), cfg.default_provider, target.url });
                } else {
                    try add(checks, allocator, "provider_base_url", .fail, "{s} is plain HTTP to '{s}' ({s}) and was refused: {s}", .{ target.source, host, class.describe(), target.url });
                }
            } else {
                try add(checks, allocator, "provider_base_url", .fail, "{s} uses a scheme zcode will not speak to a provider: {s}", .{ target.source, target.url });
            }
        },
        .allow => unreachable,
    }
}

/// True for the providers whose adapter carries the private-LAN
/// plaintext grant. Kept beside the doctor check so its verdict matches
/// what the adapter would actually do; the grant itself lives with each
/// adapter (`providers/openai.zig`'s `Flavor`, `providers/local.zig`).
fn providerAllowsPrivatePlaintext(provider: []const u8) bool {
    return std.mem.eql(u8, provider, "openai-compatible") or
        std.mem.eql(u8, provider, "local") or
        std.mem.eql(u8, provider, "ollama");
}

const BaseUrlSource = struct {
    url: []u8,
    source: []const u8,
};

/// The base URL a run would use, and where it came from: `provider_base_url`
/// in config wins over the provider's base-URL environment variable, which is
/// the order `providers/mod.makeProviderConfig` applies -- it reads
/// `AdapterOverrides.base_url` FIRST and the variable only as its fallback,
/// and `agent_history.providerAdapterOverrides` fills that override from this
/// very config key. The opposite order explained a URL no request would go to,
/// and worse, ran the egress/SSRF/scheme verdict below against it: an
/// allowlisted variable passed a run whose configured endpoint was
/// cloud metadata.
///
/// `agent_history.providerBaseUrlOverride` resolves the same chain for the
/// replayed-thinking probe's direct-API gate; the two have to agree, because
/// they are both answering "where does this run's request actually go".
///
/// Still NOT covered, and deliberately left for its own change: for the
/// `local` / `ollama` providers `providerAdapterOverrides` hands the adapter
/// `cfg.local_base_url` ahead of everything here, so a run routed by that key
/// reaches this check with no endpoint and gets no egress verdict at all.
/// Folding it in is not a one-liner, because `local_base_url` DEFAULTS to
/// `http://127.0.0.1:11434` -- every local run has one, so this check would
/// start reporting a loopback URL where it now says "no override", and that
/// output change wants calibrating on its own rather than riding along with a
/// precedence fix.
fn effectiveProviderBaseUrl(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !?BaseUrlSource {
    if (std.mem.trim(u8, cfg.provider_base_url, " \t\r\n").len > 0) {
        return .{ .url = try allocator.dupe(u8, cfg.provider_base_url), .source = "provider_base_url" };
    }
    if (providers.baseUrlEnvName(cfg.default_provider)) |name| {
        if (env.getOwned(allocator, name)) |value| {
            if (std.mem.trim(u8, value, " \t\r\n").len > 0) return .{ .url = value, .source = name };
            allocator.free(value);
        } else |_| {}
    }
    return null;
}

/// Reads (does not validate/trust-prompt) `.claude/settings.json` and
/// `.claude/settings.local.json` in `cwd`, if present, confirming each
/// parses as JSON. Absent files are not an error -- most projects don't
/// have either.
fn checkWorkspaceSettingsFiles(allocator: std.mem.Allocator, cwd: []const u8, checks: *std.array_list.Managed(Check)) !void {
    const candidates = [_][]const u8{ ".claude/settings.json", ".claude/settings.local.json" };
    for (candidates) |rel| {
        const path = try std.fs.path.join(allocator, &.{ cwd, rel });
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                try add(checks, allocator, "workspace_settings", .warn, "could not read {s}: {s}", .{ rel, @errorName(err) });
                continue;
            },
        };
        defer allocator.free(bytes);
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
            try add(checks, allocator, "workspace_settings", .fail, "{s} does not contain valid JSON", .{rel});
            continue;
        };
        parsed.deinit();
        try add(checks, allocator, "workspace_settings", .pass, "{s} parses as valid JSON", .{rel});
    }
}

fn checkPlatform(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    switch (builtin.os.tag) {
        .macos, .linux => try add(checks, allocator, "platform", .pass, "supported enterprise platform ({s})", .{@tagName(builtin.os.tag)}),
        else => try add(checks, allocator, "platform", .fail, "unsupported platform for enterprise hardening ({s}); zcode supports macOS and Linux", .{@tagName(builtin.os.tag)}),
    }
}

/// An exported `ZCODE_MANAGED_CONFIG` / `ZCODE_MANAGED_SETTINGS_JSON` points
/// the highest-authority config tier at a file of the invoking user's
/// choosing. The loaders now ignore it once the administrator-owned file is
/// deployed, but an auditor still needs to see that the session was started
/// with it set -- on a machine with no managed policy it IS the managed tier.
fn checkManagedPathOverrides(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    const vars = [_][]const u8{ "ZCODE_MANAGED_CONFIG", "ZCODE_MANAGED_SETTINGS_JSON" };
    const defaults = [_]?[]const u8{ config_parse.defaultManagedConfigPath(), paths.defaultManagedSettingsJsonPath() };
    const ids = [_][]const u8{ "managed_config_override", "managed_settings_override" };

    for (vars, defaults, ids) |name, default_path, id| {
        const raw = env.getenv(name) orelse continue;
        const value = std.mem.trim(u8, raw, " \t\r\n");
        if (value.len == 0) continue;
        // DOCS-30: a release binary never reads ZCODE_MANAGED_SETTINGS_JSON
        // (`paths.managed_settings_env_override_enabled`), so reporting it as
        // "the managed tier is whatever that variable points at" was false.
        if (std.mem.eql(u8, name, "ZCODE_MANAGED_SETTINGS_JSON") and !paths.managed_settings_env_override_enabled) {
            try add(checks, allocator, id, .warn, "{s} is set in the environment but ignored: only test builds honour it, and this binary always reads {s}", .{ name, default_path orelse "the OS managed-settings.json" });
            continue;
        }
        if (!config_parse.managedFileDeployed(default_path)) {
            try add(checks, allocator, id, .fail, "{s} is set in the environment and no administrator-owned managed file is deployed, so the managed tier is whatever that variable points at", .{name});
        } else {
            try add(checks, allocator, id, .warn, "{s} is set in the environment but was ignored; the deployed managed file is authoritative", .{name});
        }
    }
}

fn checkManagedConfig(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    try checkManagedPathOverrides(allocator, checks);
    const managed_path_opt = try config_parse.resolveManagedConfigPath(allocator);
    const managed_path = managed_path_opt orelse {
        try add(checks, allocator, "managed_config", .fail, "no managed config path for this platform, so nothing can be centrally enforced", .{});
        return;
    };
    defer allocator.free(managed_path);

    const dropin_dir = try config_parse.resolveManagedDropInDirPath(allocator, managed_path);
    defer allocator.free(dropin_dir);

    if (pathExists(dropin_dir)) {
        try checkDirectoryPermissions(allocator, checks, "managed_dropin_dir_permissions", dropin_dir, "managed drop-in directory");
    }

    var dropins = config_parse.listManagedDropInFiles(allocator, managed_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => std.array_list.Managed([]u8).init(allocator),
        else => return err,
    };
    defer config_parse.deinitManagedDropInFiles(allocator, &dropins);

    const base_exists = pathExists(managed_path);
    if (!base_exists and dropins.items.len == 0) {
        try add(checks, allocator, "managed_config", .fail, "this machine is not managed: no managed config at {s} or in {s}", .{ managed_path, dropin_dir });
        return;
    }

    if (base_exists) {
        try checkConfigFilePermissions(allocator, checks, "managed_config_permissions", managed_path, "managed config");
        try checkSha256SidecarPermissions(allocator, checks, "managed_config_hash_permissions", managed_path, "managed config SHA-256 sidecar");
        const sidecar_status = file_integrity.verifySha256Sidecar(allocator, managed_path) catch |err| {
            try add(checks, allocator, "managed_config_hash", .fail, "managed config sidecar verification failed: {s}", .{@errorName(err)});
            return;
        };
        try add(checks, allocator, "managed_config_hash", if (sidecar_status == .verified) .pass else .warn, "managed config SHA-256 sidecar is {s}", .{if (sidecar_status == .verified) "verified" else "missing"});
    } else {
        try add(checks, allocator, "managed_config_hash", .warn, "managed base file is missing; using drop-ins from {s}", .{dropin_dir});
    }

    if (dropins.items.len > 0) {
        try add(checks, allocator, "managed_dropins", .pass, "{d} managed drop-in file(s) loaded from {s}", .{ dropins.items.len, dropin_dir });
        var verified: usize = 0;
        for (dropins.items) |dropin_path| {
            try checkConfigFilePermissions(allocator, checks, "managed_dropin_permissions", dropin_path, "managed drop-in");
            try checkSha256SidecarPermissions(allocator, checks, "managed_dropin_hash_permissions", dropin_path, "managed drop-in SHA-256 sidecar");
            const sidecar_status = file_integrity.verifySha256Sidecar(allocator, dropin_path) catch |err| {
                try add(checks, allocator, "managed_dropin_hash", .fail, "managed drop-in sidecar verification failed for {s}: {s}", .{ dropin_path, @errorName(err) });
                return;
            };
            if (sidecar_status == .verified) verified += 1;
        }
        try add(checks, allocator, "managed_dropin_hash", if (verified == dropins.items.len) .pass else .warn, "{d}/{d} managed drop-in SHA-256 sidecars verified", .{ verified, dropins.items.len });
    } else {
        try add(checks, allocator, "managed_dropins", .warn, "no managed drop-ins found at {s}", .{dropin_dir});
    }

    if (cfg.managed_config_sources.len > 0) {
        try add(checks, allocator, "managed_sources", .pass, "loaded managed sources: {s}", .{cfg.managed_config_sources});
    } else {
        try add(checks, allocator, "managed_sources", .fail, "managed path exists but no managed source was applied", .{});
    }

    if (cfg.managed_locked_keys.len > 0) {
        try add(checks, allocator, "managed_locks", .pass, "managed config locks: {s}", .{cfg.managed_locked_keys});
    } else {
        try add(checks, allocator, "managed_locks", .fail, "managed config exists but does not set lockable enterprise keys", .{});
    }
}

/// The keys docs/enterprise/READINESS.md requires a fleet to managed-lock.
/// One list: the doctor, its tests and the document name the same set.
pub const critical_locks = [_][]const u8{
    "approval_mode",
    "sandbox",
    "workspace_trust",
    "egress_allowlist",
    "egress_allow_private_network_plaintext",
    "privacy_redact_prompt_bodies",
    "session_encryption_enabled",
    "session_retention_days",
    "audit_retention_days",
    "update_require_signature",
    "update_pinned_version",
    "cloud_telemetry_opt_in",
};

/// The managed BASELINE: every critical key locked, each to a safe value,
/// approval locked no wider than `strict`, and the headless trust pinned.
/// Separate from `run` so the documented baseline can be tested on its own
/// without the machine-dependent checks (sandbox backend, keychain, file
/// modes) that `run` adds around it.
pub fn checkManagedBaseline(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    try checkManagedCriticalLocks(allocator, cfg, checks);
    try checkManagedLockedValues(allocator, cfg, checks);
    try checkApprovalPolicy(allocator, cfg, checks);
    try checkWorkspaceTrustPin(allocator, cfg, checks);
}

fn checkManagedCriticalLocks(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    var missing = std_io.StringBuilder.init(allocator);
    defer missing.deinit();
    for (critical_locks) |key| {
        if (cfg.isManagedLocked(key)) continue;
        if (missing.items().len > 0) try missing.append(',');
        try missing.appendSlice(key);
    }

    if (missing.items().len == 0) {
        try add(checks, allocator, "managed_critical_locks", .pass, "all critical enterprise controls are managed-locked", .{});
    } else {
        try add(checks, allocator, "managed_critical_locks", .fail, "critical enterprise controls not managed-locked: {s}", .{missing.items()});
    }
}

/// A key can be locked to a value that defeats it: `session_encryption_enabled
/// = false`, `sandbox = "danger-full-access"`, an empty `egress_allowlist`.
/// Each locked critical key is judged here; an unlocked one is
/// `managed_critical_locks`' to report.
fn checkManagedLockedValues(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    var unsafe = std_io.StringBuilder.init(allocator);
    defer unsafe.deinit();
    const w = unsafe.writer();
    const sep = struct {
        fn next(b: *std_io.StringBuilder) !void {
            if (b.items().len > 0) try b.appendSlice("; ");
        }
    };

    if (cfg.isManagedLocked("approval_mode") and !managed_lock.modeNoWiderThan(cfg.managed_approval_mode, "strict")) {
        try sep.next(&unsafe);
        try w.print("approval_mode={s} approves more than strict", .{cfg.managed_approval_mode});
    }
    if (cfg.isManagedLocked("sandbox") and !managed_lock.profileNoWiderThan(cfg.managed_sandbox, "workspace-write")) {
        try sep.next(&unsafe);
        try w.print("sandbox={s} reaches outside workspace-write", .{cfg.managed_sandbox});
    }
    if (cfg.isManagedLocked("workspace_trust") and !trustPinSafe(cfg.workspace_trust)) {
        try sep.next(&unsafe);
        try w.print("workspace_trust={s} lets a repository's hooks and .mcp.json run untrusted", .{cfg.workspace_trust});
    }
    if (cfg.isManagedLocked("egress_allowlist") and std.mem.trim(u8, cfg.egress_allowlist, " \t,").len == 0) {
        try sep.next(&unsafe);
        try w.writeAll("egress_allowlist is empty");
    }
    if (cfg.isManagedLocked("egress_allow_private_network_plaintext") and cfg.egress_allow_private_network_plaintext) {
        try sep.next(&unsafe);
        try w.writeAll("egress_allow_private_network_plaintext=true");
    }
    if (cfg.isManagedLocked("privacy_redact_prompt_bodies") and !cfg.privacy_redact_prompt_bodies) {
        try sep.next(&unsafe);
        try w.writeAll("privacy_redact_prompt_bodies=false");
    }
    if (cfg.isManagedLocked("session_encryption_enabled") and !cfg.session_encryption_enabled) {
        try sep.next(&unsafe);
        try w.writeAll("session_encryption_enabled=false");
    }
    if (cfg.isManagedLocked("session_retention_days") and cfg.session_retention_days == 0) {
        try sep.next(&unsafe);
        try w.writeAll("session_retention_days=0 (cleanup disabled)");
    }
    if (cfg.isManagedLocked("audit_retention_days") and cfg.audit_retention_days == 0) {
        try sep.next(&unsafe);
        try w.writeAll("audit_retention_days=0 (cleanup disabled)");
    }
    if (cfg.isManagedLocked("update_require_signature") and !cfg.update_require_signature) {
        try sep.next(&unsafe);
        try w.writeAll("update_require_signature=false");
    }
    if (cfg.isManagedLocked("cloud_telemetry_opt_in") and cfg.cloud_telemetry_opt_in and
        !controlPlaneTransportAllowed(cfg.control_plane_url))
    {
        try sep.next(&unsafe);
        try w.writeAll("cloud_telemetry_opt_in=true without an https:// or loopback control_plane_url");
    }

    if (unsafe.items().len == 0) {
        try add(checks, allocator, "managed_locked_values", .pass, "every managed-locked critical control holds a safe value", .{});
    } else {
        try add(checks, allocator, "managed_locked_values", .fail, "managed config locks unsafe values: {s}", .{unsafe.items()});
    }
}

fn trustPinSafe(value: []const u8) bool {
    const policy = workspace_trust.parsePolicyName(value) orelse return false;
    return policy == .store_only or policy == .never;
}

/// The claim this check makes is "an operator cannot leave strict": it holds
/// only when the key is managed-locked AND the locked mode approves nothing
/// strict would not. The old check read the live value alone, so it reported
/// "locked down" on a host whose lock any `-y` bypassed.
fn checkApprovalPolicy(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (!cfg.isManagedLocked("approval_mode")) {
        try add(checks, allocator, "approval_mode", .fail, "approval_mode={s} is not managed-locked, so any user, flag or setting can change it; lock approval_mode = \"strict\" in the managed config", .{cfg.approval_mode});
        return;
    }
    if (!managed_lock.modeNoWiderThan(cfg.managed_approval_mode, "strict")) {
        try add(checks, allocator, "approval_mode", .fail, "approval_mode is managed-locked to {s}, which approves calls strict would ask about", .{cfg.managed_approval_mode});
        return;
    }
    try add(checks, allocator, "approval_mode", .pass, "approval_mode is managed-locked to {s}; -y, --approve-high, wider modes and non-managed allow rules are refused", .{cfg.managed_approval_mode});
}

/// The headless trust pin: without it a `--print`/SDK run executes a cloned
/// repository's project hooks and `.mcp.json` servers before any model turn.
/// The managed TOML `workspace_trust` or the administrator-owned
/// managed-settings.json `workspaceTrust` must say `store` or `never`.
fn checkWorkspaceTrustPin(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (cfg.isManagedLocked("workspace_trust") and trustPinSafe(cfg.workspace_trust)) {
        try add(checks, allocator, "workspace_trust_pin", .pass, "headless workspace trust is pinned to '{s}' by the managed config", .{cfg.workspace_trust});
        return;
    }
    if (settings_sources.policySourceIsAdminOwned()) {
        var parsed = (settings_sources.readSourceIgnoringSelection(allocator, "", .policy, null) catch null);
        if (parsed) |*doc| {
            defer doc.deinit();
            if (settings_sources.getString(doc.value, workspace_trust.SETTINGS_KEY)) |raw| {
                if (trustPinSafe(raw)) {
                    try add(checks, allocator, "workspace_trust_pin", .pass, "headless workspace trust is pinned to '{s}' by managed settings", .{raw});
                    return;
                }
            }
        }
    }
    try add(checks, allocator, "workspace_trust_pin", .fail, "headless workspace trust is not pinned to store or never; set workspace_trust = \"store\" in the managed config so a --print run does not execute an untrusted repository's hooks and .mcp.json servers", .{});
}

/// Settings the governed user (or a launcher) left in place that would WIDEN
/// the managed posture. zcode ignores them under the matching lock -- and
/// names each one on stderr when it does -- but their presence on a fleet
/// host is itself a compliance finding: a user tried to widen, or a profile
/// was copied from an unmanaged machine.
fn checkWideningSettings(allocator: std.mem.Allocator, cwd: []const u8, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    var found = std_io.StringBuilder.init(allocator);
    defer found.deinit();

    for ([_]settings_sources.Source{ .user, .flag }) |source| {
        var parsed = (settings_sources.readSourceIgnoringSelection(allocator, cwd, source, null) catch null) orelse continue;
        defer parsed.deinit();
        try noteWideningKeys(&found, source.displayName(), parsed.value, cfg);
    }

    // The two persisted user grants zcode keeps outside settings.json.
    {
        var resolved = try paths.resolve(allocator);
        defer resolved.deinit(allocator);
        if (std.Io.Dir.cwd().readFileAlloc(rt.io, resolved.permission_rules_path, allocator, .limited(512 * 1024))) |body| {
            defer allocator.free(body);
            var it = std.mem.splitScalar(u8, body, '\n');
            while (it.next()) |line| {
                if (std.mem.startsWith(u8, std.mem.trim(u8, line, " \t\r"), "allow\t")) {
                    try noteFound(&found, "permission rules file", "allow rule");
                    break;
                }
            }
        } else |_| {}
    }
    if (workspace_dirs.load(allocator)) |dirs| {
        defer workspace_dirs.freeList(allocator, dirs);
        if (dirs.len > 0) try noteFound(&found, "/add-dir list", "additional working directories");
    } else |_| {}

    if (found.items().len == 0) {
        try add(checks, allocator, "widening_settings", .pass, "no user, --settings or persisted setting widens the managed posture", .{});
    } else {
        try add(checks, allocator, "widening_settings", .fail, "settings that widen the managed posture are present (ignored under the matching lock): {s}", .{found.items()});
    }
}

fn noteFound(found: *std_io.StringBuilder, where: []const u8, what: []const u8) !void {
    if (found.items().len > 0) try found.appendSlice("; ");
    try found.writer().print("{s}: {s}", .{ where, what });
}

fn noteWideningKeys(found: *std_io.StringBuilder, where: []const u8, doc: std.json.Value, cfg: *const config_mod.Config) !void {
    if (settings_sources.getObject(doc, "permissions")) |perms| {
        if (settings_sources.getArray(perms, "allow")) |a| if (a.len > 0) try noteFound(found, where, "permissions.allow");
        if (settings_sources.getString(perms, "defaultMode")) |mode| {
            const limit = if (cfg.managed_approval_mode.len > 0) cfg.managed_approval_mode else "strict";
            if (!managed_lock.modeNoWiderThan(mode, limit)) try noteFound(found, where, "permissions.defaultMode");
        }
        if (settings_sources.getArray(perms, "additionalDirectories")) |a| if (a.len > 0) try noteFound(found, where, "permissions.additionalDirectories");
    }
    if (settings_sources.getObject(doc, "sandbox")) |sb| {
        if (settings_sources.getBool(sb, "enabled")) |v| if (!v) try noteFound(found, where, "sandbox.enabled=false");
        if (settings_sources.getBool(sb, "autoAllowBashIfSandboxed") orelse false) try noteFound(found, where, "sandbox.autoAllowBashIfSandboxed");
        if (settings_sources.getArray(sb, "excludedCommands")) |a| if (a.len > 0) try noteFound(found, where, "sandbox.excludedCommands");
        if (settings_sources.getObject(sb, "filesystem")) |fs| {
            if (settings_sources.getArray(fs, "allowWrite")) |a| if (a.len > 0) try noteFound(found, where, "sandbox.filesystem.allowWrite");
            if (settings_sources.getArray(fs, "allowRead")) |a| if (a.len > 0) try noteFound(found, where, "sandbox.filesystem.allowRead");
            if (settings_sources.getBool(fs, "disabled") orelse false) try noteFound(found, where, "sandbox.filesystem.disabled");
        }
    }
}

fn checkApiAuth(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    const has_oidc = apiOidcComplete(cfg);
    const has_auth_material = cfg.api_bearer_token.len > 0 or has_oidc;
    const auth_surface_configured = cfg.api_auth_required or
        cfg.api_bearer_token.len > 0 or
        apiOidcAny(cfg) or
        cfg.api_profile.len > 0 or
        cfg.api_role.len > 0;

    if (!auth_surface_configured) {
        try add(checks, allocator, "api_auth", .pass, "default local CLI posture does not require zcode-level authentication; API auth is not configured", .{});
        return;
    }

    if (cfg.api_role.len > 0 and rbac.Role.parse(cfg.api_role) == null) {
        try add(checks, allocator, "api_role", .fail, "api_role '{s}' is not a role; api serve refuses to start until it is one of {s}", .{ cfg.api_role, rbac.Role.names });
    }

    if (cfg.api_auth_required and has_auth_material) {
        try add(checks, allocator, "api_auth", .pass, "API auth is required and credentials/OIDC are configured", .{});
    } else if (cfg.api_auth_required) {
        try add(checks, allocator, "api_auth", .fail, "api_auth_required=true but no bearer token or complete OIDC configuration is present", .{});
    } else if (has_auth_material) {
        // api serve treats any configured credential as mandatory on its own
        // (api_server.ApiAuthSettings.requiresCredential), so this is not
        // the open endpoint the old warning described.
        try add(checks, allocator, "api_auth", .pass, "API credentials are configured, so api serve requires one on every request whether or not api_auth_required is set", .{});
    } else if (apiOidcAny(cfg)) {
        try add(checks, allocator, "api_auth", .fail, "OIDC is only partly configured (it needs api_oidc_issuer, api_oidc_audience and a key); api serve refuses every request", .{});
    } else {
        try add(checks, allocator, "api_auth", .warn, "API profile/role is configured without api_auth_required=true; local CLI posture is fine, but API deployments should require auth", .{});
    }

    if (!has_oidc) {
        try add(checks, allocator, "api_oidc", .warn, "OIDC is not configured; bearer-only auth is harder to govern centrally", .{});
        return;
    }

    const has_hs256 = cfg.api_oidc_hs256_secret.len > 0;
    const has_jwks = cfg.api_oidc_jwks_json.len > 0 or cfg.api_oidc_jwks_file.len > 0 or cfg.api_oidc_jwks_url.len > 0;
    if (has_hs256 and has_jwks) {
        try add(checks, allocator, "api_oidc_algorithm", .fail, "api_oidc_hs256_secret and an api_oidc_jwks_* source are both set; api serve refuses every ID token until one is removed", .{});
        return;
    }
    if (has_hs256 and !oidc.hs256SecretStrongEnough(cfg.api_oidc_hs256_secret)) {
        try add(checks, allocator, "api_oidc_hs256_secret", .fail, "api_oidc_hs256_secret is {d} bytes; HS256 ID tokens are refused until it is at least {d}", .{ cfg.api_oidc_hs256_secret.len, oidc.min_hs256_secret_bytes });
        return;
    }

    if (cfg.api_oidc_jwks_json.len > 0) {
        const n = jwks_cache.countKeys(allocator, cfg.api_oidc_jwks_json) catch |err| {
            try add(checks, allocator, "api_oidc_jwks", .fail, "inline JWKS is invalid: {s}", .{@errorName(err)});
            return;
        };
        if (try addWeakJwksCheck(allocator, checks, cfg.api_oidc_jwks_json)) return;
        try add(checks, allocator, "api_oidc_jwks", .pass, "inline RS256 JWKS has {d} keys", .{n});
    } else if (cfg.api_oidc_jwks_file.len > 0) {
        _ = jwks_cache.sourceFileTrusted(cfg.api_oidc_jwks_file) catch |err| {
            try add(checks, allocator, "api_oidc_jwks_file_permissions", .fail, "JWKS file is not trusted at {s}: {s}", .{ cfg.api_oidc_jwks_file, @errorName(err) });
            return;
        };
        const raw = std.Io.Dir.cwd().readFileAlloc(rt.io, cfg.api_oidc_jwks_file, allocator, .limited(jwks_cache.max_jwks_bytes)) catch |err| {
            try add(checks, allocator, "api_oidc_jwks", .fail, "JWKS file is unreadable: {s}", .{@errorName(err)});
            return;
        };
        defer allocator.free(raw);
        const n = jwks_cache.countKeys(allocator, raw) catch |err| {
            try add(checks, allocator, "api_oidc_jwks", .fail, "JWKS file is invalid: {s}", .{@errorName(err)});
            return;
        };
        if (try addWeakJwksCheck(allocator, checks, raw)) return;
        try add(checks, allocator, "api_oidc_jwks", .pass, "JWKS file has {d} keys", .{n});
    } else if (cfg.api_oidc_jwks_url.len > 0) {
        const cache_path = try jwks_cache.cacheFilePath(allocator);
        defer allocator.free(cache_path);
        if (pathExists(cache_path)) {
            _ = jwks_cache.cacheFileTrusted(cache_path) catch |err| {
                try add(checks, allocator, "api_oidc_jwks_cache_permissions", .fail, "JWKS cache is not trusted at {s}: {s}", .{ cache_path, @errorName(err) });
                return;
            };
            const has_meta = jwks_cache.cacheMetadataTrusted(allocator, cache_path) catch |err| {
                try add(checks, allocator, "api_oidc_jwks_cache_meta_permissions", .fail, "JWKS cache metadata is not trusted for {s}: {s}", .{ cache_path, @errorName(err) });
                return;
            };
            if (!has_meta) {
                try add(checks, allocator, "api_oidc_jwks_cache_meta", .warn, "JWKS URL cache exists but freshness metadata is missing", .{});
                return;
            }
            try add(checks, allocator, "api_oidc_jwks", .pass, "JWKS URL configured and cache exists", .{});
        } else {
            try add(checks, allocator, "api_oidc_jwks", .warn, "JWKS URL configured; cache is not populated yet", .{});
        }
    } else {
        try add(checks, allocator, "api_oidc_jwks", .pass, "OIDC uses HS256 shared-secret validation", .{});
    }
}

/// Reports RSA keys under 2048 bits, which the verifier refuses. Returns
/// true when it added a failing check (no usable key at all).
fn addWeakJwksCheck(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check), jwks_json: []const u8) !bool {
    const strength = oidc.jwksStrength(allocator, jwks_json) catch return false;
    if (strength.weak == 0) return false;
    if (strength.usable == 0) {
        try add(checks, allocator, "api_oidc_jwks_key_size", .fail, "every RSA key in the JWKS is under 2048 bits ({d}); ID tokens they sign are refused", .{strength.weak});
        return true;
    }
    try add(checks, allocator, "api_oidc_jwks_key_size", .warn, "{d} RSA keys in the JWKS are under 2048 bits and are refused; {d} usable", .{ strength.weak, strength.usable });
    return false;
}

fn apiOidcAny(cfg: *const config_mod.Config) bool {
    return cfg.api_oidc_issuer.len > 0 or
        cfg.api_oidc_audience.len > 0 or
        cfg.api_oidc_hs256_secret.len > 0 or
        cfg.api_oidc_jwks_json.len > 0 or
        cfg.api_oidc_jwks_file.len > 0 or
        cfg.api_oidc_jwks_url.len > 0;
}

fn apiOidcComplete(cfg: *const config_mod.Config) bool {
    return cfg.api_oidc_issuer.len > 0 and
        cfg.api_oidc_audience.len > 0 and
        (cfg.api_oidc_hs256_secret.len > 0 or
            cfg.api_oidc_jwks_json.len > 0 or
            cfg.api_oidc_jwks_file.len > 0 or
            cfg.api_oidc_jwks_url.len > 0);
}

fn checkSandbox(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (std.mem.eql(u8, cfg.sandbox, "danger-full-access") or std.mem.eql(u8, cfg.sandbox, "none")) {
        try add(checks, allocator, "sandbox", .warn, "sandbox profile '{s}' bypasses isolation; enterprise fleets should use workspace-write, read-only, or no-network", .{cfg.sandbox});
        return;
    }

    // The OS shell sandbox is opt-in ("The sandbox is off by default"). A
    // fleet that configured a confining profile but never switched the sandbox
    // on gets the profile's in-process boundary and no OS isolation, so
    // reporting a backend nothing is going to use would overstate the
    // posture.
    if (sandbox.requiresEnforcedShellSandbox(cfg.sandbox) and !sandbox_settings.shellIsolationRequested()) {
        try add(checks, allocator, "sandbox", .warn, "sandbox profile '{s}' is set but the OS shell sandbox is off; set sandbox.enabled in settings.json (or pass --sandbox) to confine Bash", .{cfg.sandbox});
        return;
    }

    if (sandbox.hasShellSandboxBackend(cfg.sandbox)) {
        try add(checks, allocator, "sandbox", .pass, "sandbox profile '{s}' has an enforced shell isolation backend", .{cfg.sandbox});
    } else if (sandbox.requiresEnforcedShellSandbox(cfg.sandbox)) {
        try add(checks, allocator, "sandbox", .fail, "sandbox profile '{s}' requires sandbox-exec/bwrap but no backend was found", .{cfg.sandbox});
    } else {
        try add(checks, allocator, "sandbox", .warn, "sandbox profile '{s}' is not enforced", .{cfg.sandbox});
    }
}

fn checkEgress(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (cfg.egress_allowlist.len > 0) {
        try add(checks, allocator, "egress", .pass, "egress allowlist configured: {s}", .{cfg.egress_allowlist});
    } else {
        try add(checks, allocator, "egress", .warn, "egress allowlist is empty; providers can reach any HTTPS host allowed by SSRF policy", .{});
    }
}

fn checkPrivacyPosture(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    try checkSessionEncryption(allocator, cfg, checks);
    try checkStateDirPermissions(allocator, checks);

    if (cfg.privacy_redact_prompt_bodies) {
        try add(checks, allocator, "privacy_redaction", .pass, "prompt/response bodies are redacted from audit and telemetry payloads", .{});
    } else {
        try add(checks, allocator, "privacy_redaction", .warn, "privacy_redact_prompt_bodies=false; enterprise fleets should avoid storing prompt bodies in logs", .{});
    }
}

fn checkTelemetry(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (!cfg.cloud_telemetry_opt_in) {
        try add(checks, allocator, "telemetry", .pass, "cloud telemetry uploads are disabled", .{});
        return;
    }

    if (cfg.control_plane_url.len == 0) {
        try add(checks, allocator, "telemetry", .warn, "cloud_telemetry_opt_in=true but control_plane_url is empty; audit evidence remains local only", .{});
        return;
    }

    if (!controlPlaneTransportAllowed(cfg.control_plane_url)) {
        try add(checks, allocator, "telemetry", .fail, "cloud telemetry control_plane_url must use https:// or loopback http://, got {s}", .{cfg.control_plane_url});
        return;
    }

    try add(checks, allocator, "telemetry", .pass, "cloud telemetry uploads use approved control-plane transport: {s}", .{cfg.control_plane_url});
}

fn controlPlaneTransportAllowed(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        return controlPlaneHost(url["https://".len..]) != null;
    }
    if (!std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    const host = controlPlaneHost(url["http://".len..]) orelse return false;
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "[::1]");
}

fn controlPlaneHost(rest: []const u8) ?[]const u8 {
    if (rest.len == 0) return null;
    if (rest[0] == '[') {
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
        if (end == 1) return null;
        if (end + 1 < rest.len) {
            const next = rest[end + 1];
            if (next != ':' and next != '/' and next != '?' and next != '#') return null;
        }
        return rest[0 .. end + 1];
    }
    const end = std.mem.indexOfAny(u8, rest, ":/?#") orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

/// Can this process write the audit log? The doctor has to run, and say
/// so, on exactly the machines where it cannot (OPS-07): `main` keeps going
/// on a logger that records nothing rather than exiting.
fn checkAuditWritable(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    const state = logger_mod.processLoggerHealth() orelse return;
    switch (state.health) {
        .ok => try add(checks, allocator, "audit_log", .pass, "audit log in {s} is writable", .{state.log_dir}),
        .failing => |reason| try add(checks, allocator, "audit_log", .fail, "audit log in {s} cannot be written ({s}): nothing is being recorded{s}", .{
            state.log_dir,
            reason,
            if (state.fail_closed) "; tools refuse to run (audit_fail_closed = true)" else "",
        }),
    }
}

fn checkAudit(allocator: std.mem.Allocator, cfg: *const config_mod.Config, resolved: *const paths.PathSet, checks: *std.array_list.Managed(Check)) !void {
    try checkSessionRetention(allocator, cfg, checks);
    try checkAuditWritable(allocator, checks);

    if (cfg.audit_retention_days > 0) {
        try add(checks, allocator, "audit_retention", .pass, "audit retention is {d} days", .{cfg.audit_retention_days});
    } else {
        try add(checks, allocator, "audit_retention", .warn, "audit retention cleanup is disabled", .{});
    }

    const hmac_path = try std.fs.path.join(allocator, &.{ resolved.logs_dir, "hmac.key" });
    defer allocator.free(hmac_path);
    try add(checks, allocator, "audit_hmac", if (pathExists(hmac_path)) .pass else .warn, "audit HMAC key {s}", .{if (pathExists(hmac_path)) "exists" else "has not been created yet"});
    if (pathExists(resolved.logs_dir)) {
        try checkPrivateDirectoryPermissions(allocator, checks, "audit_log_dir_permissions", resolved.logs_dir, "audit log directory");
    }
    if (pathExists(hmac_path)) {
        try checkSecretFilePermissions(allocator, checks, "audit_hmac_permissions", hmac_path, "audit HMAC key");
    }
    // Transcripts live under projects/; sessions/ holds tool output and the
    // transcripts of older releases. Check whichever exist.
    const projects_dir = try std.fs.path.join(allocator, &.{ resolved.zcode_home, "projects" });
    defer allocator.free(projects_dir);
    if (pathExists(projects_dir)) {
        try checkPrivateDirectoryPermissions(allocator, checks, "session_dir_permissions", projects_dir, "session directory");
    }
    if (pathExists(resolved.sessions_dir)) {
        try checkPrivateDirectoryPermissions(allocator, checks, "session_output_dir_permissions", resolved.sessions_dir, "session tool-output directory");
    }
}

fn checkSessionRetention(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (cfg.session_retention_days > 0) {
        try add(checks, allocator, "session_retention", .pass, "session retention is {d} days", .{cfg.session_retention_days});
    } else {
        try add(checks, allocator, "session_retention", .warn, "session retention cleanup is disabled; set session_retention_days for fleet evidence policy", .{});
    }
}

fn checkUpdatePolicy(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (cfg.update_require_signature) {
        try add(checks, allocator, "update_signature", .pass, "release signature verification is required", .{});
    } else {
        try add(checks, allocator, "update_signature", .warn, "update_require_signature=false: updates are still verified, but ZCODE_ALLOW_UNSIGNED_UPDATE=1 can skip it; set true to close that", .{});
    }

    if (cfg.update_pinned_version.len > 0) {
        try add(checks, allocator, "update_pin", .pass, "updates are pinned at {s}", .{cfg.update_pinned_version});
    } else {
        try add(checks, allocator, "update_pin", .warn, "no update_pinned_version set; fleets cannot hold a staged release", .{});
    }
}

/// Where secrets actually live, not just which backend `detect` names: the
/// OS backend may be selected and still unusable (no `secret-tool`, no D-Bus
/// session on a headless Linux host), and a secret written during such a
/// fallback stays in the file store. The file store keeps its key beside the
/// secrets, so it is reported as WARN -- FAIL when policy requires an OS
/// backend (`keychain_require_os_backend`).
fn checkKeychain(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    const backend = keychain.Backend.detect();
    const bad: Status = if (cfg.keychain_require_os_backend) .fail else .warn;
    const policy_hint: []const u8 = if (cfg.keychain_require_os_backend)
        " (keychain_require_os_backend = true: secrets cannot be stored)"
    else
        "; set keychain_require_os_backend = true to refuse the file store";

    const accounts = keychain.fileStoreAccounts(allocator) catch try allocator.alloc([]u8, 0);
    defer {
        for (accounts) |a| allocator.free(a);
        allocator.free(accounts);
    }

    if (keychain.osBackendProblem(backend)) |why| {
        try add(checks, allocator, "keychain", bad, "secrets are kept in zcode's file store, not an OS keychain ({s}); its encryption key sits beside them in ~/.zcode/keychain.seed{s}", .{ why, policy_hint });
        return;
    }
    if (accounts.len > 0) {
        const names = try std.mem.join(allocator, ", ", accounts);
        defer allocator.free(names);
        try add(checks, allocator, "keychain", bad, "keychain backend {s} is usable, but {d} secret(s) are still in zcode's file store from an earlier fallback ({s}); store them again with `zcode keychain set` (the session key: `zcode session rotate-key --yes`){s}", .{ @tagName(backend), accounts.len, names, policy_hint });
        return;
    }
    try add(checks, allocator, "keychain", .pass, "keychain backend is {s}; no secrets in the file store", .{@tagName(backend)});
}

/// Session encryption as it really is: on or off, and how strong the key's
/// storage is. Reads no secret.
fn checkSessionEncryption(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    if (!cfg.session_encryption_enabled) {
        try add(checks, allocator, "session_encryption", .warn, "session_encryption_enabled=false; enterprise fleets should encrypt session records at rest", .{});
        return;
    }
    if (@import("env.zig").getenv("ZCODE_SESSION_KEY")) |raw| {
        if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
            try add(checks, allocator, "session_encryption", .pass, "session records, prompt history, title sidecars and checkpoints are encrypted at rest; key supplied by ZCODE_SESSION_KEY", .{});
            return;
        }
    }
    if (keychain.fileStoreProblem(allocator)) |problem| {
        try add(checks, allocator, "session_encryption", .fail, "the file keychain cannot be used: {s}", .{problem});
        return;
    }
    const accounts = keychain.fileStoreAccounts(allocator) catch try allocator.alloc([]u8, 0);
    defer {
        for (accounts) |a| allocator.free(a);
        allocator.free(accounts);
    }
    // Before the first session there is no key yet; say where it will go.
    if (accounts.len == 0 and keychain.osBackendProblem(keychain.Backend.detect()) != null) {
        try add(checks, allocator, "session_encryption", if (cfg.keychain_require_os_backend) .fail else .warn, "encryption at rest is on, but no OS keychain is usable here, so the session key will be kept in zcode's file store (~/.zcode): anyone who can read ~/.zcode can decrypt the sessions", .{});
        return;
    }
    for (accounts) |a| {
        if (std.mem.startsWith(u8, a, "__session_key")) {
            try add(checks, allocator, "session_encryption", if (cfg.keychain_require_os_backend) .fail else .warn, "encryption at rest is on, but the session key is in zcode's file store next to its seed (~/.zcode/keychain.seed): anyone who can read ~/.zcode can decrypt the sessions", .{});
            return;
        }
    }
    try add(checks, allocator, "session_encryption", .pass, "session records, prompt history, title sidecars and checkpoints are encrypted at rest; key in the {s} backend", .{@tagName(keychain.Backend.detect())});
}

/// The zcode home must be owner-only: its file names alone say which
/// repositories and sessions a user has. zcode tightens it on every start;
/// this reports a home that is not (yet) private.
fn checkStateDirPermissions(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    if (!pathExists(resolved.zcode_home)) return;
    try checkPrivateDirectoryPermissions(allocator, checks, "state_dir_permissions", resolved.zcode_home, "zcode home");
}

fn checkPolicyBundle(allocator: std.mem.Allocator, resolved: *const paths.PathSet, checks: *std.array_list.Managed(Check)) !void {
    try checkPolicySettingsTier(allocator, resolved, checks);
    try checkAdminPolicy(allocator, checks);
    if (std.fs.path.dirname(resolved.policy_path)) |policy_dir| {
        if (pathExists(policy_dir)) {
            try checkDirectoryPermissions(allocator, checks, "policy_dir_permissions", policy_dir, "policy directory");
        }
    }
    if (pathExists(resolved.policy_path)) {
        try checkConfigFilePermissions(allocator, checks, "policy_permissions", resolved.policy_path, "policy file");
        try checkSha256SidecarPermissions(allocator, checks, "policy_hash_permissions", resolved.policy_path, "policy SHA-256 sidecar");
    }
    const sidecar_status = file_integrity.verifySha256Sidecar(allocator, resolved.policy_path) catch |err| {
        if (err == error.FileNotFound) {
            try add(checks, allocator, "policy_hash", .fail, "user policy sidecar exists but {s} does not", .{resolved.policy_path});
            return;
        }
        try add(checks, allocator, "policy_hash", .fail, "user policy sidecar verification failed: {s}", .{@errorName(err)});
        return;
    };
    if (!pathExists(resolved.policy_path)) {
        // The user tier is optional and can only add restrictions; fleet tool
        // policy lives in the administrator policy checked above.
        try add(checks, allocator, "policy_hash", .pass, "no user policy file at {s} (optional; it can only add restrictions)", .{resolved.policy_path});
        return;
    }
    if (policy_load.report.user.status == .failed) {
        try add(checks, allocator, "user_policy", .fail, "user policy {s} cannot be applied ({s})", .{ resolved.policy_path, policy_load.describeError(errorFromName(policy_load.report.user.err_name)) });
    }
    try add(checks, allocator, "policy_hash", if (sidecar_status == .verified) .pass else .warn, "user policy SHA-256 sidecar is {s}", .{if (sidecar_status == .verified) "verified" else "missing"});
}

/// The administrator's tool-policy floor (`policy.toml` beside managed.toml).
/// The user's own `<zcode_home>/policy/policy.toml` can only add to it, so
/// this, not the user file, is where fleet tool policy belongs.
fn checkAdminPolicy(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) !void {
    const admin_path = (try config_parse.resolveAdminPolicyPath(allocator)) orelse {
        try add(checks, allocator, "admin_policy", .warn, "no administrator policy path on this platform", .{});
        return;
    };
    defer allocator.free(admin_path);
    const tier = &policy_load.report.admin;
    if (tier.status == .failed) {
        try add(checks, allocator, "admin_policy", .fail, "administrator policy {s} cannot be applied ({s}); zcode refuses to run until it is fixed", .{ admin_path, policy_load.describeError(errorFromName(tier.err_name)) });
        return;
    }
    if (!pathExists(admin_path)) {
        try add(checks, allocator, "admin_policy", .warn, "no administrator tool policy deployed at {s}; blocked_tool / blocked_shell_pattern / allow_network rules only come from the user-writable policy file", .{admin_path});
        return;
    }
    try checkConfigFilePermissions(allocator, checks, "admin_policy_permissions", admin_path, "administrator policy");
    try checkSha256SidecarPermissions(allocator, checks, "admin_policy_hash_permissions", admin_path, "administrator policy SHA-256 sidecar");
    const sidecar_status = file_integrity.verifySha256Sidecar(allocator, admin_path) catch |err| {
        try add(checks, allocator, "admin_policy_hash", .fail, "administrator policy sidecar verification failed: {s}", .{@errorName(err)});
        return;
    };
    try add(checks, allocator, "admin_policy_hash", if (sidecar_status == .verified) .pass else .warn, "administrator policy SHA-256 sidecar is {s}", .{if (sidecar_status == .verified) "verified" else "missing"});
    try add(checks, allocator, "admin_policy", .pass, "administrator tool policy is applied from {s}", .{admin_path});
}

/// `TierReport.err_name` keeps the name, not the error; map the ones
/// `describeError` words back.
fn errorFromName(name: []const u8) anyerror {
    const known = [_]anyerror{
        error.InvalidPolicyBool,                 error.InvalidPolicyValue,    error.InvalidPolicyKey,
        error.UnknownPolicyKey,                  error.InvalidApprovalMode,   error.InvalidBlockedTool,
        error.InvalidBlockedShellPattern,        error.Sha256SidecarMismatch, error.InvalidSha256Sidecar,
        error.UntrustedSha256SidecarPermissions, error.AccessDenied,          error.StreamTooLong,
        error.FileNotFound,
    };
    for (known) |e| if (std.mem.eql(u8, @errorName(e), name)) return e;
    return error.Unexpected;
}

/// Control-plane policy and managed-settings sync, as the run that is
/// executing this doctor saw them (`control_plane.*_report`).
fn checkControlPlaneSync(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    const control_plane = @import("control_plane.zig");
    const any_sync = cfg.control_plane_policy_sync or cfg.control_plane_managed_settings_sync;
    if (!any_sync) return;

    const reports = [_]struct { id: []const u8, enabled: bool, report: *const control_plane.SyncReport, key: []const u8 }{
        .{ .id = "policy_sync", .enabled = cfg.control_plane_policy_sync, .report = &control_plane.policy_report, .key = "control_plane_policy_sync" },
        .{ .id = "managed_settings_sync", .enabled = cfg.control_plane_managed_settings_sync, .report = &control_plane.managed_settings_report, .key = "control_plane_managed_settings_sync" },
    };
    for (reports) |r| {
        if (!r.enabled) continue;
        const rep = r.report;
        if (rep.ignored_unmanaged) {
            try add(checks, allocator, r.id, .warn, "{s} is set outside managed config and was ignored; set it in managed.toml", .{r.key});
            continue;
        }
        if (!rep.attempted) {
            try add(checks, allocator, r.id, .warn, "{s} is set but no sync ran in this process", .{r.key});
            continue;
        }
        const problem = rep.problem() orelse "";
        const authority: []const u8 = switch (rep.authority) {
            .signed => "signed",
            .unsigned => "unsigned",
        };
        if (std.mem.eql(u8, r.id, "policy_sync") and policy_load.report.sync_required_failed) {
            try add(checks, allocator, r.id, .fail, "control_plane_policy_sync_required is set and the bundle was not synced: {s}; every other zcode command refuses to run", .{problem});
        } else if (rep.synced) {
            try add(checks, allocator, r.id, .pass, "{s} bundle version {d} fetched and verified ({s})", .{ r.id, rep.version orelse 0, authority });
        } else if (rep.have_bundle) {
            try add(checks, allocator, r.id, .warn, "sync failed ({s}); using the last verified bundle, version {d} ({s})", .{ problem, rep.version orelse 0, authority });
        } else {
            try add(checks, allocator, r.id, .fail, "sync failed and no verified bundle is cached: {s}", .{problem});
        }
    }

    if (cfg.control_plane_bundle_pubkey.len > 0 and cfg.isManagedLocked("control_plane_bundle_pubkey")) {
        try add(checks, allocator, "control_plane_bundle_signing", .pass, "control-plane bundles must carry an ed25519 signature from the key pinned in managed config", .{});
    } else {
        try add(checks, allocator, "control_plane_bundle_signing", .warn, "no control_plane_bundle_pubkey is pinned in managed config, so bundles are only integrity-checked and may only add restrictions", .{});
    }
}

/// The managed plugin block-list (`policy_plugins.json`) and the managed
/// plugin-source policy (`plugin_marketplace_*`).
fn checkPluginPolicy(allocator: std.mem.Allocator, cfg: *const config_mod.Config, checks: *std.array_list.Managed(Check)) !void {
    const plugin_policy = @import("plugin_policy.zig");
    const st = try plugin_policy.status(allocator);
    defer if (st.path) |p| allocator.free(p);
    if (st.path) |p| switch (st.state) {
        .absent => try add(checks, allocator, "plugin_policy", .pass, "no managed plugin block-list deployed at {s}", .{p}),
        .invalid => try add(checks, allocator, "plugin_policy", .fail, "managed plugin block-list {s} is unreadable or not valid JSON; every plugin loads disabled and installs are refused until it is fixed", .{p}),
        .ok => {
            try checkConfigFilePermissions(allocator, checks, "plugin_policy_permissions", p, "managed plugin block-list");
            try add(checks, allocator, "plugin_policy", .pass, "managed plugin block-list {s} force-disables {d} plugin(s)", .{ p, st.blocked });
        },
    };

    const managed_allow = cfg.plugin_marketplace_allowlist.len > 0 and cfg.isManagedLocked("plugin_marketplace_allowlist");
    const managed_only = cfg.plugin_marketplace_managed_only and cfg.isManagedLocked("plugin_marketplace_managed_only");
    if (managed_only and !managed_allow) {
        try add(checks, allocator, "plugin_sources", .warn, "plugin_marketplace_managed_only is set with no managed plugin_marketplace_allowlist, so no plugin source is allowed", .{});
    } else if (managed_allow) {
        try add(checks, allocator, "plugin_sources", .pass, "plugin sources are limited by managed config to: {s}{s}", .{ cfg.plugin_marketplace_allowlist, if (managed_only) " (managed only)" else "" });
    } else {
        try add(checks, allocator, "plugin_sources", .warn, "plugin and marketplace sources are not limited by managed config; set plugin_marketplace_allowlist (and plugin_marketplace_managed_only) to require approved sources", .{});
    }
}

/// Which file actually backs the highest-precedence `policy` settings tier.
/// `{zcode_home}/policy/settings.json` sits inside the home directory of the
/// very user the tier governs, so an operator needs to see when that -- and
/// not an administrator-owned file -- is what the session is reading.
fn checkPolicySettingsTier(allocator: std.mem.Allocator, resolved: *const paths.PathSet, checks: *std.array_list.Managed(Check)) !void {
    const user_tier = try std.fs.path.join(allocator, &.{ resolved.zcode_home, "policy", "settings.json" });
    defer allocator.free(user_tier);
    const os_path = paths.defaultManagedSettingsJsonPath();
    const deployed = os_path != null and pathExists(os_path.?);

    if (deployed) {
        if (pathExists(user_tier)) {
            try add(checks, allocator, "policy_settings_tier", .warn, "managed settings are deployed at {s}; the user-writable {s} is ignored", .{ os_path.?, user_tier });
        } else {
            try add(checks, allocator, "policy_settings_tier", .pass, "policy settings tier is the administrator-owned {s}", .{os_path.?});
        }
        return;
    }

    if (pathExists(user_tier)) {
        try add(checks, allocator, "policy_settings_tier", .fail, "the policy settings tier is {s}, which the governed user can edit; deploy {s} instead", .{ user_tier, os_path orelse "an OS managed-settings.json" });
    } else {
        try add(checks, allocator, "policy_settings_tier", .warn, "no managed settings deployed at {s}", .{os_path orelse "any OS path"});
    }
}

fn checkSha256SidecarPermissions(
    allocator: std.mem.Allocator,
    checks: *std.array_list.Managed(Check),
    id: []const u8,
    target_path: []const u8,
    label: []const u8,
) !void {
    const sidecar_path = try file_integrity.sidecarPath(allocator, target_path);
    defer allocator.free(sidecar_path);
    if (!pathExists(sidecar_path)) return;
    try checkConfigFilePermissions(allocator, checks, id, sidecar_path, label);
}

fn add(
    checks: *std.array_list.Managed(Check),
    allocator: std.mem.Allocator,
    id: []const u8,
    status: Status,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const msg = try std.fmt.allocPrint(allocator, fmt, args);
    try checks.append(.{ .id = id, .status = status, .message = msg });
}

fn pathExists(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return false;
        return true;
    }
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}

fn checkDirectoryPermissions(
    allocator: std.mem.Allocator,
    checks: *std.array_list.Managed(Check),
    id: []const u8,
    path: []const u8,
    label: []const u8,
) !void {
    const stat = statPath(path) catch |err| {
        try add(checks, allocator, id, .warn, "{s} permissions could not be inspected at {s}: {s}", .{ label, path, @errorName(err) });
        return;
    };
    if (groupOrWorldWritable(stat.permissions.toMode())) {
        try add(checks, allocator, id, .fail, "{s} is group/world writable at {s} (mode 0o{o:0>3}); lock it to owner/admin writes only", .{ label, path, permissionBits(stat.permissions.toMode()) });
    } else {
        try add(checks, allocator, id, .pass, "{s} is not group/world writable at {s} (mode 0o{o:0>3})", .{ label, path, permissionBits(stat.permissions.toMode()) });
    }
}

fn checkPrivateDirectoryPermissions(
    allocator: std.mem.Allocator,
    checks: *std.array_list.Managed(Check),
    id: []const u8,
    path: []const u8,
    label: []const u8,
) !void {
    const stat = statPath(path) catch |err| {
        try add(checks, allocator, id, .warn, "{s} permissions could not be inspected at {s}: {s}", .{ label, path, @errorName(err) });
        return;
    };
    if (groupOrWorldWritable(stat.permissions.toMode())) {
        try add(checks, allocator, id, .fail, "{s} is group/world writable at {s} (mode 0o{o:0>3}); lock it to owner/admin writes only", .{ label, path, permissionBits(stat.permissions.toMode()) });
    } else if (groupOrWorldAny(stat.permissions.toMode())) {
        try add(checks, allocator, id, .warn, "{s} is readable/searchable by group/world at {s} (mode 0o{o:0>3}); prefer owner-only 0700 for enterprise confidentiality", .{ label, path, permissionBits(stat.permissions.toMode()) });
    } else {
        try add(checks, allocator, id, .pass, "{s} is owner-only at {s} (mode 0o{o:0>3})", .{ label, path, permissionBits(stat.permissions.toMode()) });
    }
}

fn checkConfigFilePermissions(
    allocator: std.mem.Allocator,
    checks: *std.array_list.Managed(Check),
    id: []const u8,
    path: []const u8,
    label: []const u8,
) !void {
    const stat = statPath(path) catch |err| {
        try add(checks, allocator, id, .warn, "{s} permissions could not be inspected at {s}: {s}", .{ label, path, @errorName(err) });
        return;
    };
    if (groupOrWorldWritable(stat.permissions.toMode())) {
        try add(checks, allocator, id, .fail, "{s} is group/world writable at {s} (mode 0o{o:0>3}); managed policy can be bypassed by local writes", .{ label, path, permissionBits(stat.permissions.toMode()) });
        return;
    }
    if (worldReadable(stat.permissions.toMode()) and fileContainsSensitiveConfigKey(allocator, path)) {
        // Not "make it 0600": a managed file every zcode user cannot read stops
        // zcode for all of them (fail closed). The secret has to move instead.
        try add(checks, allocator, id, .warn, "{s} contains sensitive keys and is world-readable at {s} (mode 0o{o:0>3}); keep the file readable by every zcode user and move the secret out (for example control_plane_token into each user's own config.toml)", .{ label, path, permissionBits(stat.permissions.toMode()) });
        return;
    }
    try add(checks, allocator, id, .pass, "{s} permissions are acceptable at {s} (mode 0o{o:0>3})", .{ label, path, permissionBits(stat.permissions.toMode()) });
}

fn checkSecretFilePermissions(
    allocator: std.mem.Allocator,
    checks: *std.array_list.Managed(Check),
    id: []const u8,
    path: []const u8,
    label: []const u8,
) !void {
    const stat = statPath(path) catch |err| {
        try add(checks, allocator, id, .warn, "{s} permissions could not be inspected at {s}: {s}", .{ label, path, @errorName(err) });
        return;
    };
    if (groupOrWorldAny(stat.permissions.toMode())) {
        try add(checks, allocator, id, .fail, "{s} is readable/writable by group/world at {s} (mode 0o{o:0>3}); expected owner-only 0600", .{ label, path, permissionBits(stat.permissions.toMode()) });
    } else {
        try add(checks, allocator, id, .pass, "{s} is owner-only at {s} (mode 0o{o:0>3})", .{ label, path, permissionBits(stat.permissions.toMode()) });
    }
}

fn statPath(path: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(rt.io, path, .{});
}

fn groupOrWorldWritable(mode: std.posix.mode_t) bool {
    return (mode & 0o022) != 0;
}

fn groupOrWorldAny(mode: std.posix.mode_t) bool {
    return (mode & 0o077) != 0;
}

fn worldReadable(mode: std.posix.mode_t) bool {
    return (mode & 0o004) != 0;
}

fn permissionBits(mode: std.posix.mode_t) std.posix.mode_t {
    return mode & 0o777;
}

fn fileContainsSensitiveConfigKey(allocator: std.mem.Allocator, path: []const u8) bool {
    const body = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1024 * 1024)) catch return false;
    defer allocator.free(body);

    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        const key = configKeyFromLine(line) orelse continue;
        if (isSensitiveConfigKey(key)) return true;
    }
    return false;
}

fn configKeyFromLine(raw_line: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;
    if (std.mem.startsWith(u8, line, "#")) return null;
    if (std.mem.startsWith(u8, line, "[")) return null;
    const eq_idx = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    return std.mem.trim(u8, line[0..eq_idx], " \t");
}

fn isSensitiveConfigKey(key: []const u8) bool {
    return std.mem.indexOf(u8, key, "api_key") != null or
        std.mem.indexOf(u8, key, "token") != null or
        std.mem.indexOf(u8, key, "secret") != null or
        std.mem.indexOf(u8, key, "credential") != null or
        std.mem.indexOf(u8, key, "password") != null or
        std.mem.eql(u8, key, "api_bearer_token");
}

fn writeJson(writer: anytype, checks: []const Check, pass_count: usize, warn_count: usize, fail_count: usize) !void {
    try writer.print("{{\"ok\":{},\"summary\":{{\"pass\":{d},\"warn\":{d},\"fail\":{d}}},\"checks\":[", .{ fail_count == 0, pass_count, warn_count, fail_count });
    for (checks, 0..) |check, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":\"{s}\",\"status\":\"{s}\",\"message\":", .{ check.id, check.status.json() });
        try writeJsonString(writer, check.message);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}\n");
}

test "OPS-20: provider_configured passes for a key in the environment or the keychain" {
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "anthropic");
    try env.setOverride("ANTHROPIC_API_KEY", "");
    try env.setOverride("ANTHROPIC_AUTH_TOKEN", "");
    try env.setOverride("ZCODE_API_KEY_HELPER", "");

    var checks = std.array_list.Managed(Check).init(alloc);
    defer {
        for (checks.items) |c| alloc.free(c.message);
        checks.deinit();
    }

    // Nothing anywhere (the test runner's home has an empty file keychain).
    try checkProviderConfigured(alloc, &cfg, &checks);
    try testing.expectEqual(Status.warn, checks.items[0].status);

    // The exported key alone.
    try env.setOverride("ANTHROPIC_API_KEY", "sk-ant-test-not-real");
    try checkProviderConfigured(alloc, &cfg, &checks);
    try testing.expectEqual(Status.pass, checks.items[1].status);
    try testing.expect(std.mem.indexOf(u8, checks.items[1].message, "environment") != null);
    try testing.expect(std.mem.indexOf(u8, checks.items[1].message, "sk-ant") == null);
    try env.setOverride("ANTHROPIC_API_KEY", "");

    // The keychain alone (file backend, inside the throwaway home).
    try keychain.set(alloc, "anthropic", "sk-ant-test-not-real");
    defer _ = keychain.delete(alloc, "anthropic") catch false;
    try checkProviderConfigured(alloc, &cfg, &checks);
    try testing.expectEqual(Status.pass, checks.items[2].status);
    try testing.expect(std.mem.indexOf(u8, checks.items[2].message, "keychain") != null);
}

test "runGeneral passes on a default config with a local provider" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "local");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try runGeneral(alloc, cwd, &cfg, false, out.writer());
    try testing.expect(ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "zcode doctor") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "does not require an API key") != null);
}

/// Run `runGeneral` with `default_provider` and `provider_base_url` set,
/// and hand back everything it printed. The base-URL check is the one
/// `error.UrlPolicyDenied` tells people to run, so what it SAYS is the
/// behaviour under test, not just its status.
fn doctorOutputFor(
    alloc: std.mem.Allocator,
    provider: []const u8,
    base_url: []const u8,
    out: *std_io.StringBuilder,
) !bool {
    // `provider_base_url` wins over the provider's base-URL environment
    // variable (see `effectiveProviderBaseUrl`), but the variable is still
    // the endpoint when config names none -- and a developer with a local
    // Ollama has OLLAMA_BASE_URL exported, which made the "no base URL
    // configured" case report that variable's loopback URL instead.
    // Neutralise it so `base_url` is what these tests measure; an empty value
    // reads as absent everywhere. The precedence itself is pinned by its own
    // tests below.
    env.clearOverrides();
    defer env.clearOverrides();
    if (providers.baseUrlEnvName(provider)) |env_name| try env.setOverride(env_name, "");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, provider);
    allocator_free_and_set(alloc, &cfg.provider_base_url, base_url);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    return runGeneral(alloc, cwd, &cfg, false, out.writer());
}

test "doctor explains a plain-HTTP LAN base URL the openai-compatible provider accepts" {
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try doctorOutputFor(alloc, "openai-compatible", "http://192.168.1.50:8080/v1", &out);
    try testing.expect(ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "plain HTTP and permitted") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "a private network address") != null);
}

test "doctor fails a plain-HTTP base URL on a public host and says why" {
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try doctorOutputFor(alloc, "openai-compatible", "http://8.8.8.8:8080/v1", &out);
    try testing.expect(!ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "FAIL provider_base_url") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "in clear") != null);
}

test "doctor points a plain-HTTP LAN base URL on the cloud provider at openai-compatible" {
    // The exact confusion this check exists for: the URL is fine, the
    // provider is not, and the refusal alone cannot say so.
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try doctorOutputFor(alloc, "openai", "http://192.168.1.50:8080/v1", &out);
    try testing.expect(!ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "does not permit") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "openai-compatible") != null);
}

test "doctor says so when a plain-HTTP host does not resolve" {
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try doctorOutputFor(alloc, "openai-compatible", "http://vllm.no-such-tld.invalid:8080/v1", &out);
    try testing.expect(!ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "does not resolve on this machine") != null);
}

test "doctor passes an HTTPS base URL and the absence of one" {
    const alloc = testing.allocator;
    {
        var out = std_io.StringBuilder.init(alloc);
        defer out.deinit();
        try testing.expect(try doctorOutputFor(alloc, "openai-compatible", "https://gw.example.com/v1", &out));
        try testing.expect(std.mem.indexOf(u8, out.items(), "is HTTPS and permitted") != null);
    }
    {
        var out = std_io.StringBuilder.init(alloc);
        defer out.deinit();
        try testing.expect(try doctorOutputFor(alloc, "local", "", &out));
        try testing.expect(std.mem.indexOf(u8, out.items(), "no provider base URL override") != null);
    }
}

test "doctor reports the base URL a run would really use, config over env" {
    // `providers.makeProviderConfig` applies `AdapterOverrides.base_url`
    // FIRST and the provider's base-URL variable only as its fallback, and
    // `agent_history.providerAdapterOverrides` fills that override from
    // `provider_base_url`. So config is what a request follows, and a check
    // that read the variable instead would explain a URL no request will ever
    // go to -- which is the whole reason this check reports its source.
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("OPENAI_COMPAT_BASE_URL", "http://192.168.1.50:8080/v1");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "openai-compatible");
    // Two literal private addresses, so nothing here depends on DNS and both
    // would be permitted on their own: what the assertions separate is which
    // one the check went to, not which verdict it reached.
    allocator_free_and_set(alloc, &cfg.provider_base_url, "http://10.1.2.3:9000/v1");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try testing.expect(try runGeneral(alloc, cwd, &cfg, false, out.writer()));
    try testing.expect(std.mem.indexOf(u8, out.items(), "10.1.2.3") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "192.168.1.50") == null);
}

test "doctor still reports the base-URL variable when config names none" {
    // The other half of the chain: with no `provider_base_url` set, the
    // variable IS the endpoint the adapter gets, so the check has to follow
    // it there -- a developer with OLLAMA_BASE_URL exported and nothing in
    // config is routed by that variable alone.
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("OPENAI_COMPAT_BASE_URL", "http://192.168.1.50:8080/v1");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "openai-compatible");
    allocator_free_and_set(alloc, &cfg.provider_base_url, "");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try testing.expect(try runGeneral(alloc, cwd, &cfg, false, out.writer()));
    try testing.expect(std.mem.indexOf(u8, out.items(), "OPENAI_COMPAT_BASE_URL") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "192.168.1.50") != null);
}

test "doctor refuses a config base URL the environment's own URL would have passed" {
    // The egress check has to fail CLOSED on the endpoint a request follows.
    // Reading the variable instead of the configured URL made it pass a run
    // that would post the API key and the whole prompt body to cloud
    // metadata, because the variable happened to name an address the
    // openai-compatible LAN grant allows.
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("OPENAI_COMPAT_BASE_URL", "http://192.168.1.50:8080/v1");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "openai-compatible");
    allocator_free_and_set(alloc, &cfg.provider_base_url, "http://169.254.169.254/v1");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try testing.expect(!try runGeneral(alloc, cwd, &cfg, false, out.writer()));
    try testing.expect(std.mem.indexOf(u8, out.items(), "FAIL provider_base_url") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "reserved/cloud-metadata") != null);
}

test "doctor refuses a metadata base URL even on a provider with the LAN grant" {
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try doctorOutputFor(alloc, "openai-compatible", "http://169.254.169.254/v1", &out);
    try testing.expect(!ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "FAIL provider_base_url") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "reserved/cloud-metadata") != null);
}

test "providerAllowsPrivatePlaintext matches the adapters that carry the grant" {
    try testing.expect(providerAllowsPrivatePlaintext("openai-compatible"));
    try testing.expect(providerAllowsPrivatePlaintext("local"));
    try testing.expect(providerAllowsPrivatePlaintext("ollama"));
    try testing.expect(!providerAllowsPrivatePlaintext("openai"));
    try testing.expect(!providerAllowsPrivatePlaintext("anthropic"));
    try testing.expect(!providerAllowsPrivatePlaintext("azure"));
}

test "runGeneral warns when the default provider has no configured API key" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // Config.init defaults default_provider to "anthropic" with an empty key.

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try runGeneral(alloc, cwd, &cfg, false, out.writer());
    // A warn does not fail the overall health check.
    try testing.expect(ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "no API key configured") != null);
}

test "runGeneral flags an invalid .claude/settings.json as a fail" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    allocator_free_and_set(alloc, &cfg.default_provider, "local");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const dot_claude = try std.fs.path.join(alloc, &.{ cwd, ".claude" });
    defer alloc.free(dot_claude);
    try std.Io.Dir.cwd().createDirPath(rt.io, dot_claude);
    const settings_path = try std.fs.path.join(alloc, &.{ dot_claude, "settings.json" });
    defer alloc.free(settings_path);
    {
        const f = try std.Io.Dir.cwd().createFile(rt.io, settings_path, .{ .truncate = true });
        defer f.close(rt.io);
        try f.writeStreamingAll(rt.io, "{ not json");
    }

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try runGeneral(alloc, cwd, &cfg, false, out.writer());
    try testing.expect(!ok);
    try testing.expect(std.mem.indexOf(u8, out.items(), "does not contain valid JSON") != null);
}

fn allocator_free_and_set(allocator: std.mem.Allocator, field: *[]u8, value: []const u8) void {
    allocator.free(field.*);
    field.* = allocator.dupe(u8, value) catch unreachable;
}

test "enterprise permission helpers classify unsafe modes" {
    try testing.expect(!groupOrWorldWritable(0o644));
    try testing.expect(groupOrWorldWritable(0o664));
    try testing.expect(groupOrWorldWritable(0o606));
    try testing.expect(!groupOrWorldAny(0o600));
    try testing.expect(groupOrWorldAny(0o640));
    try testing.expect(worldReadable(0o604));
}

test "enterprise sensitive config key detection" {
    try testing.expect(isSensitiveConfigKey("api_bearer_token"));
    try testing.expect(isSensitiveConfigKey("control_plane_token"));
    try testing.expect(isSensitiveConfigKey("provider_api_key"));
    try testing.expect(!isSensitiveConfigKey("api_oidc_jwks_file"));
    try testing.expect(!isSensitiveConfigKey("default_model"));
}

fn deinitChecks(allocator: std.mem.Allocator, checks: *std.array_list.Managed(Check)) void {
    for (checks.items) |*check| check.deinit(allocator);
    checks.deinit();
}

test "enterprise doctor treats API auth as optional for local CLI posture" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var checks = std.array_list.Managed(Check).init(testing.allocator);
    defer deinitChecks(testing.allocator, &checks);

    try checkApiAuth(testing.allocator, &cfg, &checks);

    try testing.expectEqual(@as(usize, 1), checks.items.len);
    try testing.expectEqual(Status.pass, checks.items[0].status);
    try testing.expectEqualStrings("api_auth", checks.items[0].id);
}

test "enterprise doctor passes configured API auth material even when api_auth_required is false" {
    // NET-13: the doctor said "API requests can still be unauthenticated"
    // here, while api serve refused a request without credentials.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.api_bearer_token, "test-token");

    var checks = std.array_list.Managed(Check).init(testing.allocator);
    defer deinitChecks(testing.allocator, &checks);

    try checkApiAuth(testing.allocator, &cfg, &checks);

    try testing.expectEqual(@as(usize, 2), checks.items.len);
    try testing.expectEqual(Status.pass, checks.items[0].status);
    try testing.expectEqualStrings("api_auth", checks.items[0].id);
    try testing.expectEqual(Status.warn, checks.items[1].status);
    try testing.expectEqualStrings("api_oidc", checks.items[1].id);
}

fn checkStatusFor(checks: []const Check, id: []const u8) ?Status {
    for (checks) |c| if (std.mem.eql(u8, c.id, id)) return c.status;
    return null;
}

test "enterprise doctor fails a short HS256 secret, a misspelled api_role and mixed algorithms" {
    const allocator = testing.allocator;
    {
        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        try cfg.setOwnedString(allocator, &cfg.api_oidc_issuer, "https://issuer.example");
        try cfg.setOwnedString(allocator, &cfg.api_oidc_audience, "zcode");
        try cfg.setOwnedString(allocator, &cfg.api_oidc_hs256_secret, "short"); // sast: allow - test fixture
        try cfg.setOwnedString(allocator, &cfg.api_role, "veiwer");
        var checks = std.array_list.Managed(Check).init(allocator);
        defer deinitChecks(allocator, &checks);
        try checkApiAuth(allocator, &cfg, &checks);
        try testing.expectEqual(Status.fail, checkStatusFor(checks.items, "api_role").?);
        try testing.expectEqual(Status.fail, checkStatusFor(checks.items, "api_oidc_hs256_secret").?);
    }
    {
        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        try cfg.setOwnedString(allocator, &cfg.api_oidc_issuer, "https://issuer.example");
        try cfg.setOwnedString(allocator, &cfg.api_oidc_audience, "zcode");
        try cfg.setOwnedString(allocator, &cfg.api_oidc_hs256_secret, "a-shared-secret-that-is-long-enough!"); // sast: allow - test fixture
        try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_json, "{\"keys\":[]}");
        var checks = std.array_list.Managed(Check).init(allocator);
        defer deinitChecks(allocator, &checks);
        try checkApiAuth(allocator, &cfg, &checks);
        try testing.expectEqual(Status.fail, checkStatusFor(checks.items, "api_oidc_algorithm").?);
    }
}

test "enterprise doctor fails a JWKS whose only key is under 2048 bits" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    try cfg.setOwnedString(allocator, &cfg.api_oidc_issuer, "https://issuer.example");
    try cfg.setOwnedString(allocator, &cfg.api_oidc_audience, "zcode");
    // The modulus of a genuine 1024-bit key (openssl genrsa 1024).
    try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_json,
        \\{"keys":[{"kty":"RSA","kid":"weak-1024","n":"1fHXoQQPPG4TPGlaIKThiU8v-fiY5C455WNcXzbzCn4Q8i83wkK66uiVA_2Q5I3xAVy69E4W0XU4V5N_Ay1eF-sjQopDB0_UA4dIFz14J7OEVoAdrwuDUSJmLOIK7qN7ZwQFOZETWoUonr04lN11uIp8uDvQbF3YVyFB1gn9VzU","e":"AQAB"}]}
    );
    var checks = std.array_list.Managed(Check).init(allocator);
    defer deinitChecks(allocator, &checks);
    try checkApiAuth(allocator, &cfg, &checks);
    try testing.expectEqual(Status.fail, checkStatusFor(checks.items, "api_oidc_jwks_key_size").?);
    try testing.expect(checkStatusFor(checks.items, "api_oidc_jwks") == null);
}

test "enterprise doctor warns on full sandbox bypass" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.sandbox, "danger-full-access");

    var checks = std.array_list.Managed(Check).init(testing.allocator);
    defer deinitChecks(testing.allocator, &checks);

    try checkSandbox(testing.allocator, &cfg, &checks);

    try testing.expectEqual(@as(usize, 1), checks.items.len);
    try testing.expectEqual(Status.warn, checks.items[0].status);
    try testing.expectEqualStrings("sandbox", checks.items[0].id);
}

test "enterprise doctor fails an approval mode that is not managed-locked" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var checks = std.array_list.Managed(Check).init(testing.allocator);
    defer deinitChecks(testing.allocator, &checks);

    try checkApprovalPolicy(testing.allocator, &cfg, &checks);

    try testing.expectEqual(@as(usize, 1), checks.items.len);
    try testing.expectEqual(Status.fail, checks.items[0].status);
    try testing.expectEqualStrings("approval_mode", checks.items[0].id);
}

test "enterprise doctor does not certify an unlocked strict, and does certify a locked one" {
    // POLICY-08: the check used to pass on the live value alone, so a host
    // whose `strict` any `-y` bypassed was reported "locked down".
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.approval_mode, "strict");

    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkApprovalPolicy(testing.allocator, &cfg, &checks);
        try testing.expectEqual(Status.fail, checks.items[0].status);
    }

    try cfg.setOwnedString(testing.allocator, &cfg.managed_locked_keys, "approval_mode");
    try cfg.setOwnedString(testing.allocator, &cfg.managed_approval_mode, "strict");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkApprovalPolicy(testing.allocator, &cfg, &checks);
        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.pass, checks.items[0].status);
        try testing.expectEqualStrings("approval_mode", checks.items[0].id);
    }

    // Locked, but to a mode that approves more than strict.
    try cfg.setOwnedString(testing.allocator, &cfg.managed_approval_mode, "acceptEdits");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkApprovalPolicy(testing.allocator, &cfg, &checks);
        try testing.expectEqual(Status.fail, checks.items[0].status);
    }
}

test "enterprise doctor checks telemetry transport" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkTelemetry(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.pass, checks.items[0].status);
        try testing.expectEqualStrings("telemetry", checks.items[0].id);
    }

    cfg.cloud_telemetry_opt_in = true;
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkTelemetry(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.warn, checks.items[0].status);
        try testing.expectEqualStrings("telemetry", checks.items[0].id);
    }

    try cfg.setOwnedString(testing.allocator, &cfg.control_plane_url, "http://zcode.internal.example.com");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkTelemetry(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.fail, checks.items[0].status);
        try testing.expectEqualStrings("telemetry", checks.items[0].id);
    }

    try cfg.setOwnedString(testing.allocator, &cfg.control_plane_url, "https://zcode.internal.example.com");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkTelemetry(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.pass, checks.items[0].status);
        try testing.expectEqualStrings("telemetry", checks.items[0].id);
    }
}

test "enterprise doctor allows loopback telemetry transport for local collectors" {
    try testing.expect(controlPlaneTransportAllowed("https://zcode.internal.example.com"));
    try testing.expect(controlPlaneTransportAllowed("HTTPS://zcode.internal.example.com/audit"));
    try testing.expect(controlPlaneTransportAllowed("http://localhost:8787"));
    try testing.expect(controlPlaneTransportAllowed("http://127.0.0.1:8787"));
    try testing.expect(controlPlaneTransportAllowed("http://[::1]:8787"));
    try testing.expect(!controlPlaneTransportAllowed("https://"));
    try testing.expect(!controlPlaneTransportAllowed("http://zcode.internal.example.com"));
    try testing.expect(!controlPlaneTransportAllowed("http://localhost.evil.example.com"));
    try testing.expect(!controlPlaneTransportAllowed("http://[::1].evil.example.com"));
}

test "enterprise doctor checks session retention policy" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkSessionRetention(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.warn, checks.items[0].status);
        try testing.expectEqualStrings("session_retention", checks.items[0].id);
    }

    cfg.session_retention_days = 180;
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);

        try checkSessionRetention(testing.allocator, &cfg, &checks);

        try testing.expectEqual(@as(usize, 1), checks.items.len);
        try testing.expectEqual(Status.pass, checks.items[0].status);
        try testing.expectEqualStrings("session_retention", checks.items[0].id);
    }
}

fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

const testing = std.testing;

test "enterprise doctor json string escapes control bytes" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try writeJsonString(out.writer(), "a\"b\\c\n");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\n\"", out.items());
}

fn findCheck(checks: []const Check, id: []const u8) ?Check {
    for (checks) |c| if (std.mem.eql(u8, c.id, id)) return c;
    return null;
}

test "POLICY-07: doctor reports a control plane that could not be reached instead of dying" {
    const control_plane = @import("control_plane.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    cfg.control_plane_policy_sync = true;
    defer control_plane.policy_report = .{};

    // The run fell back to a cached bundle: warn, and name the problem.
    control_plane.policy_report = .{ .attempted = true, .from_cache = true, .have_bundle = true, .version = 4 };
    control_plane.policy_report.setProblem("could not fetch https://cp.example/v1/policy/bundle (ConnectionRefused)");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkControlPlaneSync(testing.allocator, &cfg, &checks);
        const c = findCheck(checks.items, "policy_sync").?;
        try testing.expectEqual(Status.warn, c.status);
        try testing.expect(std.mem.indexOf(u8, c.message, "ConnectionRefused") != null);
        try testing.expectEqual(Status.warn, findCheck(checks.items, "control_plane_bundle_signing").?.status);
    }
    // Nothing usable: fail.
    control_plane.policy_report = .{ .attempted = true };
    control_plane.policy_report.setProblem("could not fetch (DnsResolutionFailed)");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkControlPlaneSync(testing.allocator, &cfg, &checks);
        try testing.expectEqual(Status.fail, findCheck(checks.items, "policy_sync").?.status);
    }
    // Synced and signed with a managed key: pass.
    control_plane.policy_report = .{ .attempted = true, .synced = true, .have_bundle = true, .authority = .signed, .version = 5 };
    try cfg.setOwnedString(testing.allocator, &cfg.control_plane_bundle_pubkey, "x");
    try cfg.setOwnedString(testing.allocator, &cfg.managed_locked_keys, "control_plane_bundle_pubkey");
    {
        var checks = std.array_list.Managed(Check).init(testing.allocator);
        defer deinitChecks(testing.allocator, &checks);
        try checkControlPlaneSync(testing.allocator, &cfg, &checks);
        try testing.expectEqual(Status.pass, findCheck(checks.items, "policy_sync").?.status);
        try testing.expectEqual(Status.pass, findCheck(checks.items, "control_plane_bundle_signing").?.status);
    }
}

test "NET-22: doctor fails a malformed managed plugin block-list" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "policy_plugins.json", .data = "{\"enabledPlugins\":{\"a@local\":false,}}" });
    const dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);
    const managed = try std.fs.path.join(allocator, &.{ dir, "managed.toml" });
    defer allocator.free(managed);
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_MANAGED_CONFIG", managed);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var checks = std.array_list.Managed(Check).init(allocator);
    defer deinitChecks(allocator, &checks);
    try checkPluginPolicy(allocator, &cfg, &checks);
    try testing.expectEqual(Status.fail, findCheck(checks.items, "plugin_policy").?.status);
    try testing.expectEqual(Status.warn, findCheck(checks.items, "plugin_sources").?.status);
}

test "OPS-10: doctor enterprise --json still prints JSON when the config cannot be loaded" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    const ok = try reportUnloadableConfig(testing.allocator, error.UnknownManagedConfigKey, "unknown key 'x' in /etc/zcode/managed.toml (zcode 0.12.0 does not know it)", true, out.writer());
    try testing.expect(!ok);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, out.items(), .{});
    defer parsed.deinit();
    try testing.expect(!parsed.value.object.get("ok").?.bool);
    var saw = false;
    for (parsed.value.object.get("checks").?.array.items) |c| {
        if (std.mem.eql(u8, c.object.get("id").?.string, "config_load")) {
            saw = true;
            try testing.expectEqualStrings("fail", c.object.get("status").?.string);
            try testing.expect(std.mem.indexOf(u8, c.object.get("message").?.string, "/etc/zcode/managed.toml") != null);
        }
    }
    try testing.expect(saw);
}

// ── POLICY-08 / DOCS-16: the documented baseline is the doctor's baseline ──

/// The ```toml block under "## Required baseline" in
/// docs/enterprise/READINESS.md, read from the repository the test runs in
/// (found by walking up from the working directory). Reading the document
/// itself, rather than restating its keys here, is what keeps the two from
/// drifting: change the baseline in the doc and this test checks the new one.
fn readinessBaseline(allocator: std.mem.Allocator) ![]u8 {
    var rel = std_io.StringBuilder.init(allocator);
    defer rel.deinit();
    var depth: usize = 0;
    const body = while (depth < 8) : (depth += 1) {
        rel.clearRetainingCapacity();
        for (0..depth) |_| try rel.appendSlice("../");
        try rel.appendSlice("docs/enterprise/READINESS.md");
        if (std.Io.Dir.cwd().readFileAlloc(rt.io, rel.items(), allocator, .limited(256 * 1024))) |data| break data else |_| {}
    } else return error.ReadinessDocNotFound;
    defer allocator.free(body);
    const section = std.mem.indexOf(u8, body, "## Required baseline") orelse return error.ReadinessBaselineMissing;
    const fence = "```toml\n";
    const start = (std.mem.indexOfPos(u8, body, section, fence) orelse return error.ReadinessBaselineMissing) + fence.len;
    const end = std.mem.indexOfPos(u8, body, start, "```") orelse return error.ReadinessBaselineMissing;
    return allocator.dupe(u8, body[start..end]);
}

/// Load `managed_toml` as the managed tier of a throwaway HOME and run the
/// baseline checks on the result. Returns the number of failing checks.
fn baselineFailures(allocator: std.mem.Allocator, managed_toml: []const u8, out: *std_io.StringBuilder) !usize {
    const test_helpers = @import("test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    try tmp.dir.createDirPath(rt.io, "ws");
    try tmp.dir.createDirPath(rt.io, "managed");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "managed/managed.toml", .data = managed_toml });
    const home = try test_helpers.tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    const ws = try test_helpers.tmpDirPath(allocator, &tmp, "ws");
    defer allocator.free(ws);
    const managed = try test_helpers.tmpDirPath(allocator, &tmp, "managed/managed.toml");
    defer allocator.free(managed);
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("HOME", home);
    try env.setOverride("ZCODE_MANAGED_CONFIG", managed);

    var opts: @import("../cli/args.zig").CliOptions = .{};
    var loaded = try config_parse.load(allocator, ws, &opts);
    defer loaded.deinit(allocator);

    var checks = std.array_list.Managed(Check).init(allocator);
    defer deinitChecks(allocator, &checks);
    try checkManagedBaseline(allocator, &loaded.config, &checks);
    var fails: usize = 0;
    for (checks.items) |check| {
        if (check.status != .fail) continue;
        fails += 1;
        try out.writer().print("{s}: {s}\n", .{ check.id, check.message });
    }
    return fails;
}

test "the READINESS baseline passes the doctor's baseline checks, and removing any key fails them" {
    const alloc = testing.allocator;
    const baseline = try readinessBaseline(alloc);
    defer alloc.free(baseline);

    {
        var out = std_io.StringBuilder.init(alloc);
        defer out.deinit();
        const fails = try baselineFailures(alloc, baseline, &out);
        if (fails != 0) std.debug.print("documented baseline fails:\n{s}", .{out.items()});
        try testing.expectEqual(@as(usize, 0), fails);
    }

    // Every critical key is in the documented baseline...
    for (critical_locks) |key| {
        var needle_buf: [96]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "\n{s} =", .{key});
        const with_nl = try std.fmt.allocPrint(alloc, "\n{s}", .{baseline});
        defer alloc.free(with_nl);
        if (std.mem.indexOf(u8, with_nl, needle) == null) {
            std.debug.print("critical key {s} is missing from the READINESS baseline\n", .{key});
            return error.BaselineMissesCriticalKey;
        }
    }

    // ...and dropping any one line of it fails the doctor.
    var lines = std.mem.splitScalar(u8, baseline, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const reduced = try std.mem.replaceOwned(u8, alloc, baseline, line, "");
        defer alloc.free(reduced);
        var out = std_io.StringBuilder.init(alloc);
        defer out.deinit();
        const fails = try baselineFailures(alloc, reduced, &out);
        if (fails == 0) {
            std.debug.print("removing `{s}` from the baseline still passes\n", .{line});
            return error.BaselineKeyNotEnforced;
        }
    }
}

test "the doctor fails an unmanaged machine and a widening user setting, and passes neither as a warning" {
    const alloc = testing.allocator;
    const test_helpers = @import("test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    try tmp.dir.createDirPath(rt.io, "home/.claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data = "{\"permissions\":{\"allow\":[\"Bash\"],\"additionalDirectories\":[\"/\"]},\"sandbox\":{\"filesystem\":{\"allowWrite\":[\"/\"]}}}",
    });
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("HOME", home);
    try env.setOverride("ZCODE_MANAGED_CONFIG", "/nonexistent/zcode-doctor-test/managed.toml");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    const ok = try run(alloc, home, &cfg, true, out.writer());
    try testing.expect(!ok);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, out.items(), .{});
    defer parsed.deinit();
    try testing.expect(!parsed.value.object.get("ok").?.bool);
    var saw_managed = false;
    var saw_widening = false;
    var saw_repo_only = false;
    for (parsed.value.object.get("checks").?.array.items) |check| {
        const id = check.object.get("id").?.string;
        const status = check.object.get("status").?.string;
        if (std.mem.eql(u8, id, "managed_config")) saw_managed = std.mem.eql(u8, status, "fail");
        if (std.mem.eql(u8, id, "widening_settings")) saw_widening = std.mem.eql(u8, status, "fail");
        if (std.mem.eql(u8, id, "fleet_release") or std.mem.eql(u8, id, "vscode_extension")) saw_repo_only = true;
    }
    try testing.expect(saw_managed);
    try testing.expect(saw_widening);
    try testing.expect(!saw_repo_only);
}

test "doctor keychain check does not pass when the OS backend is unusable or secrets sit in the file store" {
    const alloc = testing.allocator;
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    try env.setOverride("HOME", root);
    try env.setOverride("XDG_CONFIG_HOME", "");
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // Linux backend selected, no secret-tool reachable: the host every
    // secret silently fell back on.
    try env.setOverride("ZCODE_KEYCHAIN_BACKEND", "linux");
    try env.setOverride("PATH", "/nonexistent-zcode-test");
    {
        var checks = std.array_list.Managed(Check).init(alloc);
        defer {
            for (checks.items) |*c| c.deinit(alloc);
            checks.deinit();
        }
        try checkKeychain(alloc, &cfg, &checks);
        try testing.expectEqual(Status.warn, checks.items[0].status);
        cfg.keychain_require_os_backend = true;
        try checkKeychain(alloc, &cfg, &checks);
        try testing.expectEqual(Status.fail, checks.items[1].status);
        cfg.keychain_require_os_backend = false;
    }

    // The session key in the file store: encryption at rest is reported as
    // WARN, not PASS.
    try env.setOverride("ZCODE_KEYCHAIN_BACKEND", "file");
    try keychain.set(alloc, "__session_key__", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
    {
        var checks = std.array_list.Managed(Check).init(alloc);
        defer {
            for (checks.items) |*c| c.deinit(alloc);
            checks.deinit();
        }
        try checkSessionEncryption(alloc, &cfg, &checks);
        try testing.expectEqual(Status.warn, checks.items[0].status);
        try checkKeychain(alloc, &cfg, &checks);
        try testing.expectEqual(Status.warn, checks.items[1].status);
    }
}
