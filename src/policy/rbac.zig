//! Role-based access control for the remote daemon / API surface.
//!
//! Roles are a linear hierarchy (owner > editor > auditor > viewer > none).
//! Each tool or daemon endpoint declares a minimum required role. The
//! daemon's bearer-token principal is `owner` unless `ZCODE_DAEMON_ROLE`
//! names another role (an unknown name stops the daemon). For `api serve`,
//! an OIDC token's `role` claim is the principal's role, capped by the
//! operator's `api_role` (`Role.min`).
//!
//! The auditor role sits just above viewer: it inherits read-only
//! session access and adds the exclusive ability to read the audit
//! log. If you need an auditor who is barred from reading session
//! bodies, rely on `privacy_redact_prompt_bodies=true` so no role can
//! see prompt content even through session reads.

const std = @import("std");

pub const Role = enum(u8) {
    none = 0,
    viewer = 1,
    auditor = 2, // above viewer: inherits session-list reads, adds audit-read
    editor = 3,
    owner = 4,

    /// Lenient: anything that is not a role name maps to `.none`. Prefer
    /// `parse` wherever a value comes from an operator or a token, so a typo
    /// can be refused with a message instead of silently becoming a role.
    pub fn fromString(s: []const u8) Role {
        return parse(s) orelse .none;
    }

    /// Strict: one of the five role names (any case, surrounding whitespace
    /// ignored), or null. Callers refuse a null rather than substituting a
    /// role: an unknown `ZCODE_DAEMON_ROLE` used to become `owner`, and an
    /// unknown `api_role` switched role checks off altogether.
    pub fn parse(raw: []const u8) ?Role {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "owner")) return .owner;
        if (std.ascii.eqlIgnoreCase(s, "editor")) return .editor;
        if (std.ascii.eqlIgnoreCase(s, "viewer")) return .viewer;
        if (std.ascii.eqlIgnoreCase(s, "auditor")) return .auditor;
        if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
        return null;
    }

    /// The less privileged of two roles. An identity provider's role can only
    /// narrow the operator's configured ceiling, never widen it.
    pub fn min(a: Role, b: Role) Role {
        return if (@backingInt(a) <= @backingInt(b)) a else b;
    }

    pub const names = "none, viewer, auditor, editor, owner";

    pub fn toString(self: Role) []const u8 {
        return switch (self) {
            .none => "none",
            .auditor => "auditor",
            .viewer => "viewer",
            .editor => "editor",
            .owner => "owner",
        };
    }

    pub fn atLeast(self: Role, minimum: Role) bool {
        return @backingInt(self) >= @backingInt(minimum);
    }
};

/// Minimum role required for each daemon endpoint. Keep in sync with
/// the routing in remote_daemon.zig; adding a new route with auth
/// implications should force a change here to make the policy choice
/// explicit at review time.
pub const Endpoint = enum {
    health,
    share_read,
    view_render,
    session_list,
    session_read,
    session_write,
    /// Creating a session whose permission prompts are bypassed
    /// (`dangerously_skip_permissions`). It runs tools unasked, so only the
    /// owner may ask for it.
    session_bypass,
    audit_read,

    pub fn requiredRole(self: Endpoint) Role {
        return switch (self) {
            .health => .none, // reachable without a role for liveness probes
            .audit_read => .auditor,
            .share_read, .view_render, .session_list => .viewer,
            .session_read => .viewer,
            .session_write => .editor,
            .session_bypass => .owner,
        };
    }
};

pub fn authorize(principal: Role, endpoint: Endpoint) bool {
    return principal.atLeast(endpoint.requiredRole());
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

test "role hierarchy" {
    try testing.expect(Role.owner.atLeast(.editor));
    try testing.expect(Role.owner.atLeast(.viewer));
    try testing.expect(Role.owner.atLeast(.auditor));
    try testing.expect(Role.owner.atLeast(.owner));
    try testing.expect(!Role.viewer.atLeast(.editor));
    // Auditor is above viewer, so it CAN perform viewer actions.
    try testing.expect(Role.auditor.atLeast(.viewer));
    try testing.expect(!Role.viewer.atLeast(.auditor));
}

test "endpoint requirements" {
    try testing.expect(authorize(.viewer, .session_list));
    try testing.expect(!authorize(.viewer, .session_write));
    try testing.expect(authorize(.editor, .session_write));
    // Owner sits above auditor in the linear hierarchy, so owner CAN
    // read the audit log. Pure-auditor roles can read audit but not
    // mutate sessions.
    try testing.expect(authorize(.owner, .audit_read));
    try testing.expect(authorize(.auditor, .audit_read));
    try testing.expect(!authorize(.auditor, .session_write));
    // A bypass-permission session is owner-only.
    try testing.expect(!authorize(.editor, .session_bypass));
    try testing.expect(authorize(.owner, .session_bypass));
}

test "role from string is case-insensitive" {
    try testing.expectEqual(Role.owner, Role.fromString("Owner"));
    try testing.expectEqual(Role.auditor, Role.fromString("AUDITOR"));
    try testing.expectEqual(Role.none, Role.fromString("unknown"));
}

test "strict role parse refuses typos instead of guessing" {
    try testing.expectEqual(Role.viewer, Role.parse(" viewer\n").?);
    try testing.expectEqual(Role.none, Role.parse("NONE").?);
    try testing.expect(Role.parse("veiwer") == null);
    try testing.expect(Role.parse("admin") == null);
    try testing.expect(Role.parse("") == null);
}

test "min keeps the less privileged role" {
    try testing.expectEqual(Role.viewer, Role.min(.viewer, .owner));
    try testing.expectEqual(Role.viewer, Role.min(.owner, .viewer));
    try testing.expectEqual(Role.none, Role.min(.none, .owner));
    try testing.expectEqual(Role.auditor, Role.min(.editor, .auditor));
}
