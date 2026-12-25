const std = @import("std");
const comptime_str = @import("../core/comptime_str.zig");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("../core/rng.zig");
const uuid = @import("../core/uuid.zig");
const clock = @import("../core/clock.zig");
const types = @import("../core/types.zig");
const paths = @import("../core/paths.zig");
const parse_helpers = @import("../core/parse_helpers.zig");
const keychain = @import("../core/keychain.zig");
const git_fs = @import("../core/git_fs.zig");
const session_registry = @import("../core/session_registry.zig");
const build_options = @import("build_options");
const at_rest = @import("at_rest.zig");
const erase = @import("erase.zig");
const tool_artifacts = @import("../core/tool_artifacts.zig");
const repl_history = @import("../cli/repl_history.zig");
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const encrypted_record_type = at_rest.record_type;

pub const SessionEntry = struct {
    id: []u8,
    updated_ts: i64,
    /// Optional human-readable label set via /rename. Stored as a
    /// sidecar file `<id>.label` next to `<id>.jsonl`. null when the
    /// session has no label (which is every session until the user
    /// renames it). Owned by the entry; freed via freeSessionEntries.
    label: ?[]u8 = null,
    /// Optional list of tags set via `/tag add`. Stored as a sidecar
    /// file `<id>.tags` with one newline-delimited tag per line.
    /// Empty slice when the session has no tags yet. Owned by the
    /// entry; freed via freeSessionEntries.
    tags: [][]u8 = &.{},
    /// Cheap best-effort origin cwd (sessions-storage-04), read from the
    /// `<id>.origin` sidecar written by appendTurn/appendSnapshot the first
    /// time a session is touched with a known `active_cwd`. null when the
    /// sidecar is missing (legacy session, or a session that has never been
    /// written to with a known cwd). Owned by the entry; freed via
    /// freeSessionEntries.
    origin_cwd: ?[]u8 = null,
};

pub const LoadedSession = struct {
    id: []u8,
    history: []types.HistoryTurn,
    snapshot: types.SessionSnapshot,
    conversation_summary: []u8,
    /// Optional breadcrumb recording the working directory the session
    /// was last active in (sessions-04). Persisted on the snapshot
    /// record so a picker can display "(from <dir>)" without any
    /// cross-project resume machinery. Empty string when no snapshot
    /// carried an origin (legacy sessions, or replay-created sessions
    /// that pass "" through appendSnapshot). Always owned/duped so the
    /// matching free is unconditional.
    origin_cwd: []u8,
    /// What the load found besides the conversation: records it could not
    /// open or place, and records that predate binding. See `Integrity`.
    integrity: Integrity = .{},

    pub fn deinit(self: *LoadedSession, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        for (self.history) |turn| {
            allocator.free(turn.content);
            allocator.free(@constCast(turn.uuid));
        }
        allocator.free(self.history);

        freeStringList(allocator, self.snapshot.facts);
        freeStringList(allocator, self.snapshot.decisions);
        freeStringList(allocator, self.snapshot.open_tasks);
        freeStringList(allocator, self.snapshot.file_focus);
        freeStringList(allocator, self.snapshot.recent_tool_outcomes);
        allocator.free(self.snapshot.handoff_summary);
        freeStringList(allocator, self.snapshot.pinned_facts);
        freeStringList(allocator, self.snapshot.completed_tasks);
        freeStringList(allocator, self.snapshot.activated_conditional_skills);

        allocator.free(self.conversation_summary);
        allocator.free(self.origin_cwd);
    }
};

/// The integrity report `Store.load` builds while reading a transcript.
///
/// A record that cannot be read must not silently vanish from a resumed or
/// exported conversation: that answers (or hands a data subject) a transcript
/// with turns missing while reporting success. So every such record is
/// counted here, and `load` refuses -- `error.SessionIntegrity` -- unless the
/// caller asked for a partial result (`Store.allow_partial`).
pub const Integrity = struct {
    /// Encrypted records that would not open: no key loaded, a key id this
    /// install does not have, or a tag that does not verify (altered bytes).
    undecryptable: usize = 0,
    /// Of those, records from 0.12.117 or earlier, which name no key.
    undecryptable_legacy: usize = 0,
    /// Bound records that say they belong to a different session: spliced in
    /// from another transcript.
    foreign: usize = 0,
    /// Bound records whose position goes backwards, or skips ahead (records
    /// removed from the middle).
    out_of_order: usize = 0,
    missing: usize = 0,
    /// Readable records written before records were bound to their session
    /// and position (0.12.117 and earlier). Informational: they load, but
    /// splicing or reordering them cannot be detected.
    unbound: usize = 0,
    /// Lines that are not JSON at all -- a write torn by a crash. Not a
    /// failure (the store heals the tail before its next append), but
    /// reported.
    torn: usize = 0,
    /// First unknown key id met, for the message.
    unknown_kid: [16]u8 = @splat(0),
    unknown_kid_set: bool = false,

    pub fn failures(self: Integrity) usize {
        return self.undecryptable + self.foreign + self.out_of_order + self.missing;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    sessions_dir: []u8,
    encryption_enabled: bool,
    /// The session-key ring (current key plus every older key this install
    /// still has), or null when encryption is off and no key exists. Owned.
    keyring: ?*at_rest.Keyring,
    /// `--allow-partial`: let `load` return the readable records of a
    /// transcript some of whose records could not be opened, instead of
    /// failing. Set once from `main.zig`.
    allow_partial: bool = false,
    /// Suppress `load`'s integrity message (erasure reads a transcript only
    /// to learn its span, and reports on its own).
    integrity_quiet: bool = false,
    /// `<zcode_home>` -- the parent directory of `sessions_dir`. Computed
    /// once at init so per-project bucket paths
    /// (`<zcode_home>/projects/<slug>/`, sessions-storage-02) can be derived
    /// without re-deriving it on every call. Owned; freed in deinit.
    zcode_home: []u8,
    /// The live working directory this Store instance is operating on
    /// (sessions-storage-02/04). Borrowed: every current production entry
    /// point (session_mgmt.runInteractive/runOneShot/resumeSessionInteractive,
    /// the cwd-aware session_cmds commands) sets this directly --
    /// `store.active_cwd = cwd;` -- right after construction, from a `cwd`
    /// string that already outlives the Store, so Store never copies or
    /// frees it. The default "" means "no project context known": every
    /// path resolution falls back to the pre-migration flat
    /// `<zcode_home>/sessions/` layout, so any caller that never opts in
    /// (background replay, bundle fork/checkpoint helpers, test harnesses)
    /// is byte-for-byte unaffected by the sessions-storage-02 migration.
    active_cwd: []const u8 = "",
    /// One-shot override consumed by the very next `createSessionId` call
    /// (sessions-storage-03: `--session-id <uuid>`). Sessions minted
    /// without a pin get a fresh UUIDv4 as usual. Owned; freed by deinit if
    /// a caller sets it but nothing ever consumes it (e.g. a rejected run).
    pinned_next_session_id: ?[]u8 = null,
    /// One-shot flag consumed by the very next `appendSnapshot` call
    /// (sessions-storage-missed-199): when set, the snapshot record is
    /// marked `isCompactSummary: true` and preceded by a
    /// `{"type":"system","subtype":"compact_boundary",...}` marker record,
    /// mirroring the reference's post-/compact transcript shape.
    mark_next_snapshot_compact: bool = false,
    /// Cap on a single session's on-disk `.jsonl` size before
    /// `trimIfOversized` drops the oldest whole records
    /// (sessions-storage-missed-200). Matches `load()`'s own 256 MiB read
    /// cap by default; a test can shrink this to exercise the trim path
    /// without writing hundreds of megabytes.
    max_session_bytes: u64 = 256 * 1024 * 1024,
    /// cli-repl-sessions-01: session ids THIS process is about to open,
    /// resume or continue, which `cleanupOldSessions` must spare however old
    /// their transcript looks -- the startup sweep runs before the command
    /// switch, so it would otherwise be free to delete the very session the
    /// invocation was launched to resume. Matched exactly or as an id prefix,
    /// because `--resume <prefix>` takes one. Borrowed (main.zig points this
    /// at argv/config strings that outlive the Store) and empty by default,
    /// so a caller that knows of no such session is unaffected. Live
    /// sessions in OTHER processes come from the registry instead; see
    /// `liveSessionGuard`.
    retention_protected_ids: []const []const u8 = &.{},
    /// sessions-storage-resume-path: session ids whose `.jsonl` lives OUTSIDE
    /// this store's directories, mapped to the absolute path it lives at.
    ///
    /// `--resume <transcript-path>` "Resumes the session stored in the .jsonl
    /// transcript file at that absolute path" (sessions, "Resume a session"),
    /// so that file IS the session: `sessionPath` hands back the registered
    /// path verbatim for such an id, which is what makes `load` read it and
    /// the answering turn append to it rather than to a divergent copy in the
    /// project bucket. Populated only by `adoptExternalTranscript` (see
    /// `session/transcript.zig`); empty for every other store, so no
    /// pre-existing path resolution changes. Keys and values are owned and
    /// freed in `deinit`.
    ///
    /// bench-r19 FIX-UP -- the file is the user's, not the store's. Adopting
    /// it moves the CONVERSATION there and nothing else:
    ///
    ///   * `sidecarPath` keeps every `<id>.<suffix>` metadata file in this
    ///     store's own bucket (`isExternal` is what it asks), so resuming
    ///     `~/notes/chat.jsonl` does not scatter `.origin`/`.label`/
    ///     `.firstprompt`/... beside the user's notes, nor `ensureDir` a
    ///     directory zcode was never given.
    ///   * `appendTurn` does not chmod it. 0600 is the right mode for a file
    ///     the store created; silently tightening the permissions of a file
    ///     the caller merely POINTED AT is not part of resuming it.
    ///   * nothing deletes it. `removeOwnArtifacts` -- what
    ///     `--no-session-persistence` reaches -- refuses an external id, so
    ///     the flag cannot unlink a transcript zcode did not create.
    external_paths: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Session ids whose transcript is a SUBAGENT's own, rather than a
    /// resumable conversation of its own.
    ///
    /// A spawned subagent mints its own `session_id` and so gets its own
    /// `.jsonl`, but that file is not a session a user resumes: it is the
    /// sidechain of the turn that delegated to it, and the hooks contract
    /// says where it lives -- "`agent_transcript_path` is the subagent's own
    /// transcript stored in a nested `subagents/` folder" (hooks,
    /// SubagentStop input). `ownedSessionPath` therefore resolves a marked id
    /// to `<bucket>/subagents/<id>.jsonl`, which is what keeps the main
    /// session's bucket a list of real sessions while still giving the
    /// delegated run a transcript a hook can point an auditor at.
    ///
    /// Keys are owned and freed in `deinit`. Empty for every store that never
    /// spawns a subagent, so no pre-existing path resolution changes.
    subagent_sessions: std.StringHashMapUnmanaged(void) = .empty,
    /// Guards `subagent_sessions` ONLY.
    ///
    /// It is the one map on this Store that is written mid-session, and the
    /// Store is shared with every background agent's thread -- each of which
    /// calls `appendTurn` and so reads this map through `ownedSessionPath`.
    /// A `getOrPut` that rehashes while another thread is reading is not a
    /// stale answer, it is a corrupt one, so the insert and the lookup are
    /// both taken under this. `external_paths` needs no such guard: it is
    /// populated once from `--resume` before any thread exists.
    subagent_lock: std.Io.Mutex = .init,
    /// Whether this run was asked to leave nothing on disk
    /// (`--no-session-persistence` / `CLAUDE_CODE_SKIP_PROMPT_HISTORY`; set
    /// once from `main.zig`, default false).
    ///
    /// It gates exactly one thing: appending to an ADOPTED transcript. A
    /// store-owned session keeps being written and then deleted, which is
    /// what every existing caller expects. But "sessions are not saved to
    /// disk" cannot be honoured after the fact for a file the user named --
    /// deleting it is out of the question (it is theirs), and truncating the
    /// appended turns back off is a rewrite of their file. So the turn is
    /// simply not written: the named transcript is byte-for-byte what it was,
    /// and the run is as unrecorded as the flag asks.
    persistence_disabled: bool = false,
    /// The last key id `decodeLine` could not find, for error messages.
    last_unknown_kid: [16]u8 = @splat(0),
    last_unknown_kid_set: bool = false,

    pub fn init(allocator: std.mem.Allocator, sessions_dir: []const u8, encryption_enabled: bool) !Store {
        const home = std.fs.path.dirname(sessions_dir) orelse sessions_dir;
        // Owner-only state, checked on every start (one readdir when already
        // right; see `paths.tightenStateDirs`). Only a directory that IS a
        // zcode home is touched: a store opened on some other directory (a
        // test's temp dir) must not re-mode its parent's tree.
        if (paths.isPrivateStatePath(home)) paths.tightenStateDirs(home);
        // A home that cannot be written (read-only mount, wrong owner) must not
        // stop the commands that only read or diagnose. Whatever needs to
        // write reports it then: a missing session key just below, a turn
        // that cannot be saved in `appendTurn`.
        paths.ensureDir(sessions_dir) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => {},
            else => return err,
        };
        const kr = try at_rest.load(allocator, home, encryption_enabled);
        errdefer if (kr) |k| at_rest.destroy(k);
        // The prompt history is sealed with the same ring by code that never
        // sees this Store. Whenever a session key exists, everything it
        // protects is sealed with it -- the transcript always was -- so the
        // first store with a key installs it.
        if (kr) |k| {
            if (at_rest.active() == null) at_rest.install(k);
        }
        var store: Store = .{
            .allocator = allocator,
            .sessions_dir = try allocator.dupe(u8, sessions_dir),
            .encryption_enabled = encryption_enabled,
            .keyring = kr,
            .zcode_home = try allocator.dupe(u8, home),
        };
        if (kr) |k| {
            if (k.first_run_of_release and paths.isPrivateStatePath(home)) store.sealLegacyState();
        }
        return store;
    }

    /// Seal, once, what 0.12.117 and earlier (or a run without a key) left in
    /// plaintext that is now sealed: the title and first-prompt sidecars, the
    /// prompt history, and checkpoints. Each file is replaced atomically.
    /// Transcripts are NOT rewritten -- another process may be appending to
    /// one -- their plaintext or unbound records stay readable as they are.
    /// Best-effort: anything that fails is sealed the next time it is read.
    pub fn sealLegacyState(self: *Store) void {
        const kr = self.keyring orelse return;
        var dirs: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (dirs.items) |d| self.allocator.free(d);
            dirs.deinit(self.allocator);
        }
        dirs.append(self.allocator, self.allocator.dupe(u8, self.sessions_dir) catch return) catch return;
        const projects = std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects" }) catch return;
        defer self.allocator.free(projects);
        if (std.Io.Dir.cwd().openDir(rt.io, projects, .{ .iterate = true })) |pd_const| {
            var pd = pd_const;
            defer pd.close(rt.io);
            var it = pd.iterate();
            while (it.next(rt.io) catch null) |e| {
                if (e.kind != .directory) continue;
                const d = std.fs.path.join(self.allocator, &.{ projects, e.name }) catch continue;
                dirs.append(self.allocator, d) catch self.allocator.free(d);
            }
        } else |_| {}

        for (dirs.items) |d| {
            var ids: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (ids.items) |i| self.allocator.free(i);
                ids.deinit(self.allocator);
            }
            {
                var dir = std.Io.Dir.cwd().openDir(rt.io, d, .{ .iterate = true }) catch continue;
                defer dir.close(rt.io);
                var it = dir.iterate();
                while (it.next(rt.io) catch null) |e| {
                    if (e.kind != .file) continue;
                    for (PRIVATE_SIDECARS) |suffix| {
                        if (!std.mem.endsWith(u8, e.name, suffix)) continue;
                        const id = e.name[0 .. e.name.len - suffix.len];
                        validateSessionId(id) catch continue;
                        const name = self.allocator.dupe(u8, e.name) catch continue;
                        ids.append(self.allocator, name) catch self.allocator.free(name);
                    }
                }
            }
            for (ids.items) |name| {
                for (PRIVATE_SIDECARS) |suffix| {
                    if (!std.mem.endsWith(u8, name, suffix)) continue;
                    const id = name[0 .. name.len - suffix.len];
                    const p = std.fs.path.join(self.allocator, &.{ d, name }) catch continue;
                    defer self.allocator.free(p);
                    const v = self.readPrivateSidecarAt(p, id, suffix, 16 * 1024, true) catch null;
                    if (v) |val| self.allocator.free(val);
                }
            }
        }
        repl_history.sealLegacyLines(self.allocator, self.zcode_home, kr);
        @import("bundles.zig").sealLegacyCheckpoints(self.allocator, self);
    }

    /// Does this store seal what it writes?
    pub fn hasKey(self: *const Store) bool {
        return self.keyring != null;
    }

    /// Test seam: write plaintext from here on, whatever key the host's
    /// keychain held when the store was opened.
    pub fn dropKeyForTest(self: *Store) void {
        if (self.keyring) |k| at_rest.destroy(k);
        self.keyring = null;
    }

    /// Test seam: seal under `key`, with no keychain involved.
    pub fn useTestKey(self: *Store, key: [Aes256Gcm.key_length]u8) !void {
        self.dropKeyForTest();
        const k = try self.allocator.create(at_rest.Keyring);
        k.* = at_rest.Keyring.initForTest(self.allocator, key);
        self.keyring = k;
    }

    /// Pin the id the next `createSessionId` call returns (sessions-storage-03
    /// `--session-id <uuid>`). Consumed exactly once; a second call to
    /// `createSessionId` before another `pinNextSessionId` mints a fresh
    /// UUIDv4 as usual.
    pub fn pinNextSessionId(self: *Store, id: []const u8) !void {
        if (self.pinned_next_session_id) |old| self.allocator.free(old);
        self.pinned_next_session_id = try self.allocator.dupe(u8, id);
    }

    /// Mark the next `appendSnapshot` call as a post-compaction summary
    /// (sessions-storage-missed-199). See `mark_next_snapshot_compact`.
    pub fn markNextSnapshotAsCompact(self: *Store) void {
        self.mark_next_snapshot_compact = true;
    }

    pub const RotateResult = struct {
        old_id: ?at_rest.KeyId,
        new_id: at_rest.KeyId,
    };

    /// Make a fresh key the one new items are sealed under, KEEPING every
    /// key in use so far: nothing already written becomes unreadable.
    ///
    /// Survives a kill at any point. Each key is first written to its own
    /// write-once keychain account (`__session_key_<kid>__`) and read back;
    /// only then does the key index name the new key current, and only then
    /// is `__session_key__` (what older releases read) overwritten. A run
    /// interrupted between any two steps still finds every key on the next
    /// start (`at_rest.load` reconciles), and the old key is never deleted.
    ///
    /// `replace_lost` is the explicit, opt-in path for an install whose key
    /// is gone: there is no old key to keep, so a fresh one is minted and the
    /// lost key's id stays in the index, so items under it are reported as
    /// sealed under a missing key rather than as damaged.
    pub fn rotateSessionKey(allocator: std.mem.Allocator, zcode_home: []const u8, current: ?*at_rest.Keyring, replace_lost: bool) !RotateResult {
        if (current == null and !replace_lost) return error.SessionKeyMissing;
        // One rotation (or first-run mint) at a time across processes.
        var lock = try at_rest.KeyLock.acquire(allocator, zcode_home);
        defer lock.release();
        var new_key: at_rest.Key = undefined;
        rng.secureBytes(&new_key);
        defer std.crypto.secureZero(u8, &new_key);
        const new_id = at_rest.keyId(new_key);

        var old_id: ?at_rest.KeyId = null;
        if (current) |kr| {
            if (kr.source == .env) return error.SessionKeyFromEnvironment;
            old_id = kr.current_id;
            // 1. The old key under its own id (it may predate per-key
            //    accounts). Verified by reading it back.
            const have = at_rest.readPerKeyAccount(allocator, kr.current_id) catch null;
            if (have == null or !std.mem.eql(u8, &have.?, &kr.current)) {
                try at_rest.writePerKeyAccount(allocator, kr.current);
                const back = try at_rest.readPerKeyAccount(allocator, kr.current_id);
                if (!std.mem.eql(u8, &back, &kr.current)) return error.SessionKeyPersistFailed;
            }
        }
        // 2. The new key under its own id, verified.
        try at_rest.writePerKeyAccount(allocator, new_key);
        const back = try at_rest.readPerKeyAccount(allocator, new_id);
        if (!std.mem.eql(u8, &back, &new_key)) return error.SessionKeyPersistFailed;

        // 3. The index: every id so far, the new one current.
        var index = at_rest.readIndex(allocator, zcode_home) catch |err| switch (err) {
            error.FileNotFound => at_rest.Index{},
            else => return err,
        };
        defer index.deinit(allocator);
        var ids: std.ArrayListUnmanaged(at_rest.KeyId) = .empty;
        defer ids.deinit(allocator);
        for (index.keys) |k| try ids.append(allocator, k);
        if (old_id) |o| {
            if (!index.contains(o)) try ids.append(allocator, o);
        }
        try ids.append(allocator, new_id);
        try at_rest.writeIndex(allocator, zcode_home, new_id, ids.items);

        // 4. The account every release reads.
        try at_rest.writeCurrentAccount(allocator, new_key);
        return .{ .old_id = old_id, .new_id = new_id };
    }

    pub fn deinit(self: *Store) void {
        if (self.keyring) |k| at_rest.destroy(k);
        self.allocator.free(self.sessions_dir);
        self.allocator.free(self.zcode_home);
        if (self.pinned_next_session_id) |p| self.allocator.free(p);
        var it = self.external_paths.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.external_paths.deinit(self.allocator);
        var sub_it = self.subagent_sessions.keyIterator();
        while (sub_it.next()) |key| self.allocator.free(key.*);
        self.subagent_sessions.deinit(self.allocator);
    }

    /// Record that `session_id` is a spawned subagent's own session, so its
    /// transcript resolves into the nested `subagents/` folder the hooks
    /// contract names. See `subagent_sessions`.
    ///
    /// Idempotent: marking an id twice keeps one owned key.
    pub fn markSubagentSession(self: *Store, session_id: []const u8) !void {
        try validateSessionId(session_id);
        try self.subagent_lock.lock(rt.io);
        defer self.subagent_lock.unlock(rt.io);
        const gop = try self.subagent_sessions.getOrPut(self.allocator, session_id);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, session_id) catch |err| {
                _ = self.subagent_sessions.remove(session_id);
                return err;
            };
        }
    }

    /// Is `session_id` a spawned subagent's own session? See
    /// `subagent_sessions`.
    ///
    /// A failed lock answers "no" rather than guessing: the flat path is
    /// where every subagent transcript lived before this existed, so it is
    /// the safe answer, and a transcript is not worth failing a turn over.
    pub fn isSubagentSession(self: *Store, session_id: []const u8) bool {
        self.subagent_lock.lock(rt.io) catch return false;
        defer self.subagent_lock.unlock(rt.io);
        return self.subagent_sessions.contains(session_id);
    }

    /// Record that `session_id`'s transcript lives at `abs_path`, outside this
    /// store's own directories -- `--resume <transcript-path>`. See
    /// `external_paths`. Re-registering an id replaces the path: a run resumes
    /// one transcript.
    pub fn adoptExternalTranscript(self: *Store, session_id: []const u8, abs_path: []const u8) !void {
        try validateSessionId(session_id);
        const path_copy = try self.allocator.dupe(u8, abs_path);
        errdefer self.allocator.free(path_copy);
        const gop = try self.external_paths.getOrPut(self.allocator, session_id);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = self.allocator.dupe(u8, session_id) catch |err| {
                _ = self.external_paths.remove(session_id);
                return err;
            };
        }
        gop.value_ptr.* = path_copy;
    }

    /// Does `session_id` name a transcript this store ADOPTED from a path the
    /// caller gave it, rather than one it created?
    ///
    /// The distinction decides what may be done to the file: an adopted
    /// transcript is read and (unless persistence is off) appended to, and
    /// that is all. It is never deleted, never chmod'd, and never has
    /// sidecars written beside it. See `external_paths`.
    pub fn isExternal(self: *const Store, session_id: []const u8) bool {
        return self.external_paths.contains(session_id);
    }

    /// Delete the on-disk artifacts THIS STORE created for `session_id` --
    /// what `--no-session-persistence` (and
    /// `CLAUDE_CODE_SKIP_PROMPT_HISTORY`) reach, via
    /// `sdk/headless.removeSessionArtifacts`.
    ///
    /// "zcode created it" is the whole precondition, which is why the removal
    /// lives here rather than being re-derived by the caller from
    /// `sessionPath`. For an ADOPTED transcript (`--resume <path>`)
    /// `sessionPath` is a file somewhere in the user's own tree, and
    /// `--no-session-persistence` is not consent to unlink it: the transcript
    /// is left exactly as it was found. Its store-side sidecars are still
    /// swept, because those ARE zcode's.
    ///
    /// Best-effort throughout: a missing file, or any other filesystem error,
    /// is ignored. This runs after the turn has already been answered and
    /// must never fail it.
    pub fn removeOwnArtifacts(self: *Store, session_id: []const u8) void {
        // Resolved BEFORE anything is deleted. Both resolvers answer by
        // looking for the file (project bucket, then the legacy flat dir,
        // then every other bucket), so asking again after the transcript is
        // gone can hand back a DIFFERENT directory -- the fresh-session
        // fallback -- and the `.origin` beside the real transcript would
        // survive.
        const origin = self.sidecarPath(session_id, ".origin") catch return;
        defer self.allocator.free(origin);

        if (!self.isExternal(session_id)) {
            const path = self.sessionPath(session_id) catch return;
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
        }

        // `.origin` is the breadcrumb a picker/resume flow discovers a
        // session by, so leaving it behind would still advertise a session
        // that is supposed to have left nothing -- it goes whether or not the
        // transcript was ours, since the sidecar always is. So does every
        // other sidecar (`.firstprompt` is the prompt itself).
        std.Io.Dir.cwd().deleteFile(rt.io, origin) catch {};
        const base = origin[0 .. origin.len - ".origin".len];
        for (SIDECAR_SUFFIXES) |suffix| {
            const p = std.mem.concat(self.allocator, u8, &.{ base, suffix }) catch continue;
            defer self.allocator.free(p);
            std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
        }

        // And the session's own directories outside the bucket: tool output
        // and spill files, notes, the cost record, checkpoints.
        var report: erase.Report = .{};
        erase.erasePerSessionDirsFor(self, session_id, &report);
    }

    /// Mint a session id. sessions-storage-03: Claude Code session ids are
    /// RFC4122 UUIDv4 strings (and `--session-id <uuid>` lets a caller pin an
    /// exact one via `pinNextSessionId`), so we mint the same shape
    /// `core/uuid.v4Hex` already produces for per-turn ids, rather than the
    /// previous `<epoch>-<32-hex-nonce>` format.
    pub fn createSessionId(self: *Store) ![]u8 {
        if (self.pinned_next_session_id) |pinned| {
            self.pinned_next_session_id = null;
            return pinned; // ownership transferred to the caller
        }
        var buf: [36]u8 = undefined;
        uuid.v4Hex(&buf);
        return self.allocator.dupe(u8, &buf);
    }

    /// Append a turn record to the session JSONL. `turn_uuid` is the
    /// stable per-turn id; pass "" to have the store mint a fresh
    /// canonical UUID-v4 (the common replay path -- e.g. resuming a
    /// bundle). When the in-memory `History` already minted a uuid for
    /// the live turn it passes that same id so the on-disk record and the
    /// in-memory turn share it.
    ///
    /// sessions-storage-01: the on-disk shape is Claude Code's own
    /// transcript record -- `type` (user/assistant/system), `uuid`,
    /// `parentUuid` (chains turns into a linked list; null for the first
    /// turn a session ever writes), `sessionId`, an ISO-8601 `timestamp`,
    /// `cwd`/`version`/`gitBranch`, `message: {role, content}`,
    /// `isSidechain`, `userType`, `requestId`, and (for a tool-result turn)
    /// `toolUseResult` -- rather than the previous zcode-only
    /// `{type:"turn",role,content,timestamp,uuid}` shape. `load()` still
    /// reads the legacy shape transparently (additive migration: existing
    /// session files are never rewritten).
    pub fn appendTurn(self: *Store, session_id: []const u8, role: types.HistoryRole, content: []const u8, turn_uuid: []const u8) !void {
        const external = self.isExternal(session_id);

        // bench-r19 FIX-UP: a run that was told to leave nothing on disk does
        // not write into an ADOPTED transcript. For a store-owned session the
        // write still happens and the file is deleted afterwards (unchanged
        // behaviour, and the only way the live turn's own replay reads back);
        // but the file behind `--resume <path>` belongs to the caller, so
        // there is no after-the-fact way to honour the flag on it -- deleting
        // it is not ours to do and truncating it is a rewrite. Not appending
        // is. See `persistence_disabled`.
        if (external and self.persistence_disabled) return;

        const path = try self.sessionPath(session_id);
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| try paths.ensureDir(dir);

        // The conversation whose tools run next: spilled tool output lands in
        // its artifact directory and is erased with it. A subagent's tools
        // work for the session that delegated, which stays the one noted.
        if (!self.isSubagentSession(session_id)) tool_artifacts.noteActiveSession(session_id);

        // sessions-storage-04: cheap, write-once origin breadcrumb so a
        // picker/resume command can learn where this session started
        // without a full Store.load. Best-effort -- a failure here must
        // never block the turn append itself.
        if (self.active_cwd.len > 0) {
            _ = self.setOriginIfAbsent(session_id, self.active_cwd) catch {};
        }

        const file = try openAppendFile(path);
        defer file.close(rt.io);
        // Another zcode process may be appending to this same transcript.
        // The record's position (`seq`) is read from the tail and written
        // after it, so the two must not interleave with another writer's.
        lockForAppend(file);
        defer file.unlock(rt.io);
        // 0600 is the right mode for a transcript the store CREATED. An
        // adopted one is the caller's file: silently tightening its
        // permissions (irreversibly, as far as this process is concerned) is
        // no part of "resume the session stored in that file".
        if (!external) {
            file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
                std.log.warn("session: failed to chmod {s}: {s}", .{ path, @errorName(err) });
            };
        }
        healTornTail(path, file);
        const seq = self.nextRecordSeq(path);

        var minted: [36]u8 = undefined;
        const effective_uuid: []const u8 = if (turn_uuid.len > 0) turn_uuid else blk: {
            uuid.v4Hex(&minted);
            break :blk &minted;
        };

        const parent_uuid = self.lastRecordUuid(path);
        defer if (parent_uuid) |p| self.allocator.free(p);

        const timestamp = try formatIso8601(self.allocator, clock.nowSeconds());
        defer self.allocator.free(timestamp);

        const branch: ?[]u8 = if (self.active_cwd.len > 0) git_fs.currentBranch(self.allocator, self.active_cwd) else null;
        defer if (branch) |b| self.allocator.free(b);

        const cc_type = ccRecordTypeForRole(role);
        // A delegated run's turns ARE the sidechain Claude's own transcript
        // schema uses the flag for, and `agent_transcript_path` hands a hook
        // this very file -- so the records say which conversation they
        // belong to rather than claiming to be the main one. False for every
        // session nothing marked; see `subagent_sessions`.
        const is_sidechain = self.isSubagentSession(session_id);

        var record_buf = std_io.StringBuilder.init(self.allocator);
        defer record_buf.deinit();

        if (role == .tool) {
            // Tool-result turns are `user`-typed at the top level (there is
            // no separate "tool" type in Claude's own transcript schema)
            // and carry a sibling `toolUseResult` field -- that's how a
            // reader distinguishes a plain user turn from a tool result.
            // `message.role` keeps the more precise "tool" tag (rather than
            // "user") so `load()`'s `parseRole` round-trips `.tool` exactly
            // -- compaction/export/session_memory all branch on it.
            try record_buf.writer().print("{f}", .{std.json.fmt(.{
                .type = cc_type,
                .uuid = effective_uuid,
                .parentUuid = parent_uuid,
                .sessionId = session_id,
                .timestamp = timestamp,
                .cwd = self.active_cwd,
                .version = build_options.app_version,
                .gitBranch = branch orelse "",
                .message = .{ .role = "tool", .content = content },
                .isSidechain = is_sidechain,
                .userType = "external",
                .requestId = @as(?[]const u8, null),
                .toolUseResult = content,
            }, .{})});
        } else {
            try record_buf.writer().print("{f}", .{std.json.fmt(.{
                .type = cc_type,
                .uuid = effective_uuid,
                .parentUuid = parent_uuid,
                .sessionId = session_id,
                .timestamp = timestamp,
                .cwd = self.active_cwd,
                .version = build_options.app_version,
                .gitBranch = branch orelse "",
                .message = .{ .role = cc_type, .content = content },
                .isSidechain = is_sidechain,
                .userType = "external",
                .requestId = @as(?[]const u8, null),
            }, .{})});
        }

        try self.appendRecordLine(file, session_id, seq, record_buf.items());
        // zcode's own size cap is a policy for zcode's own storage. Dropping
        // the oldest records out of a transcript the caller named -- and
        // splicing a `transcript_trimmed` marker into it -- is a destructive
        // rewrite of someone else's file, which no part of "resume the
        // session stored in that file" asks for.
        if (!external) self.trimIfOversized(path);
    }

    /// Append a snapshot record. `origin_cwd` is an optional breadcrumb
    /// (sessions-04) recording the working directory the session was
    /// active in; pass "" for replay-created sessions where origin has
    /// no meaning (bundle restore, CLI re-snapshot). The live REPL path
    /// passes the runtime's cwd so a picker can later display origin.
    ///
    /// sessions-storage-01/missed-201: the record now also carries the
    /// Claude-Code envelope fields (`uuid`, `parentUuid`, `sessionId`,
    /// ISO-8601 `timestamp`, `cwd`, `version`, `gitBranch`) around zcode's
    /// own extension fields (facts/decisions/etc, kept as-is -- CC's own
    /// `summary` record type is exactly meant to be extended like this).
    /// sessions-storage-missed-199: when `markNextSnapshotAsCompact` was
    /// called, this snapshot is preceded by a `compact_boundary` system
    /// record and marked `isCompactSummary: true`.
    pub fn appendSnapshot(self: *Store, session_id: []const u8, snapshot: *const types.SessionSnapshot, conversation_summary: []const u8, origin_cwd: []const u8) !void {
        // Same two rules as `appendTurn`, for the same reason: an ADOPTED
        // transcript is written to only when the run is allowed to persist
        // anything at all, and its permissions are the caller's business.
        const external = self.isExternal(session_id);
        if (external and self.persistence_disabled) return;

        const path = try self.sessionPath(session_id);
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| try paths.ensureDir(dir);

        if (origin_cwd.len > 0) {
            _ = self.setOriginIfAbsent(session_id, origin_cwd) catch {};
        }

        const file = try openAppendFile(path);
        defer file.close(rt.io);
        lockForAppend(file);
        defer file.unlock(rt.io);
        if (!external) {
            file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
                std.log.warn("session: failed to chmod {s}: {s}", .{ path, @errorName(err) });
            };
        }
        healTornTail(path, file);
        var seq = self.nextRecordSeq(path);

        const timestamp = try formatIso8601(self.allocator, clock.nowSeconds());
        defer self.allocator.free(timestamp);

        const effective_cwd = if (origin_cwd.len > 0) origin_cwd else self.active_cwd;
        const branch: ?[]u8 = if (effective_cwd.len > 0) git_fs.currentBranch(self.allocator, effective_cwd) else null;
        defer if (branch) |b| self.allocator.free(b);

        const is_compact = self.mark_next_snapshot_compact;
        self.mark_next_snapshot_compact = false;
        if (is_compact) {
            try self.appendCompactBoundaryRecord(file, session_id, seq, timestamp);
            seq += 1;
        }

        var minted: [36]u8 = undefined;
        uuid.v4Hex(&minted);
        const parent_uuid = self.lastRecordUuid(path);
        defer if (parent_uuid) |p| self.allocator.free(p);

        // sessions-storage-missed-201: re-stamp the sidecar-backed metadata
        // fields onto EVERY summary record (this runs after every turn --
        // see agent_runtime.zig's call site) so the sidecar-absent jsonl
        // fallback in readLabel/readAiTitle/readTags/readMode/readColor/
        // readPrLinks always has a value as-of the last turn, even when the
        // sidecars themselves never make it along with the `.jsonl` (copied
        // to another machine, or simply deleted). customTitle/aiTitle/tag
        // mirror the reference's own field names; zcodeMode/zcodeColor/
        // prLinks are zcode extensions (coordinator mode, the prompt-bar
        // accent color, and a flat PR-link list have no reference
        // equivalent) -- consistent with every other zcode-only field
        // already on this record (facts/decisions/etc).
        const custom_title = try self.readLabel(session_id);
        defer if (custom_title) |v| self.allocator.free(v);
        const ai_title = try self.readAiTitle(session_id);
        defer if (ai_title) |v| self.allocator.free(v);
        const zcode_mode = try self.readMode(session_id);
        defer if (zcode_mode) |v| self.allocator.free(v);
        const zcode_color = try self.readColor(session_id);
        defer if (zcode_color) |v| self.allocator.free(v);

        const tags = try self.readTags(session_id);
        defer self.freeTags(tags);
        const tag_joined = try std.mem.join(self.allocator, ",", tags);
        defer self.allocator.free(tag_joined);

        const pr_links = try self.readPrLinks(session_id);
        defer self.freeTags(pr_links);
        const pr_joined = try std.mem.join(self.allocator, ",", pr_links);
        defer self.allocator.free(pr_joined);

        var record_buf = std_io.StringBuilder.init(self.allocator);
        defer record_buf.deinit();

        try record_buf.writer().print("{f}", .{std.json.fmt(.{
            .type = "summary",
            .uuid = &minted,
            .parentUuid = parent_uuid,
            .sessionId = session_id,
            .timestamp = timestamp,
            .cwd = effective_cwd,
            .version = build_options.app_version,
            .gitBranch = branch orelse "",
            .isSidechain = false,
            .userType = "external",
            .isCompactSummary = is_compact,
            .conversation_summary = conversation_summary,
            .facts = snapshot.facts,
            .decisions = snapshot.decisions,
            .open_tasks = snapshot.open_tasks,
            .file_focus = snapshot.file_focus,
            .recent_tool_outcomes = snapshot.recent_tool_outcomes,
            .handoff_summary = snapshot.handoff_summary,
            .pinned_facts = snapshot.pinned_facts,
            .completed_tasks = snapshot.completed_tasks,
            .activated_conditional_skills = snapshot.activated_conditional_skills,
            .origin_cwd = origin_cwd,
            .message_count_at_snapshot = snapshot.message_count_at_snapshot,
            .customTitle = custom_title,
            .aiTitle = ai_title,
            .tag = tag_joined,
            .zcodeMode = zcode_mode,
            .zcodeColor = zcode_color,
            .prLinks = pr_joined,
        }, .{})});

        try self.appendRecordLine(file, session_id, seq, record_buf.items());
        if (!external) self.trimIfOversized(path);
    }

    /// Emit a `{"type":"system","subtype":"compact_boundary",...}` marker
    /// record (sessions-storage-missed-199) immediately before the
    /// post-compaction summary record, mirroring the reference's
    /// `$l(e) => e?.type==="system" && e.subtype==="compact_boundary"`
    /// transcript marker so downstream consumers can skip/collapse the
    /// summarized region.
    fn appendCompactBoundaryRecord(self: *Store, file: std.Io.File, session_id: []const u8, seq: u64, timestamp: []const u8) !void {
        var minted: [36]u8 = undefined;
        uuid.v4Hex(&minted);

        var record_buf = std_io.StringBuilder.init(self.allocator);
        defer record_buf.deinit();
        try record_buf.writer().print("{f}", .{std.json.fmt(.{
            .type = "system",
            .subtype = "compact_boundary",
            .uuid = &minted,
            .sessionId = session_id,
            .timestamp = timestamp,
            .isSidechain = false,
        }, .{})});
        try self.appendRecordLine(file, session_id, seq, record_buf.items());
    }

    pub fn load(self: *Store, session_id: []const u8) !LoadedSession {
        const path = try self.sessionPath(session_id);
        defer self.allocator.free(path);

        // Session JSONL files grow with history. 8 MiB was too small for real
        // coding sessions and caused silent data-loss when the next load returned
        // FileTooBig. 256 MiB gives us multi-day sessions before needing compaction.
        const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(256 * 1024 * 1024));
        defer self.allocator.free(bytes);

        var history = std.array_list.Managed(types.HistoryTurn).init(self.allocator);
        // Declared BEFORE the errdefer below so it runs AFTER it: scope-exit
        // actions run in reverse order, and the other way round the errdefer
        // walked `history.items` after `deinit` had freed them -- a crash on
        // any error return past the first turn.
        defer history.deinit();
        // errdefer frees each appended turn's duped content on error exit
        // (the `defer` above only frees the ArrayList storage, not the
        // content strings, so a mid-load OOM leaked every turn parsed so
        // far). On success, toOwnedSlice empties history.items, so the
        // errdefer's item loop runs over zero items -- no double-free.
        errdefer for (history.items) |t| {
            self.allocator.free(t.content);
            self.allocator.free(@constCast(t.uuid));
        };

        var facts = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &facts);

        var decisions = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &decisions);

        var open_tasks = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &open_tasks);

        var file_focus = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &file_focus);

        var outcomes = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &outcomes);

        var pinned_facts = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &pinned_facts);

        var completed_tasks = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &completed_tasks);

        var activated_conditional_skills = std.array_list.Managed([]u8).init(self.allocator);
        errdefer freeArrayListStrings(self.allocator, &activated_conditional_skills);

        var handoff_summary = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(handoff_summary);

        var conversation_summary = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(conversation_summary);

        // sessions-04 origin breadcrumb. Defaults to "" so legacy
        // sessions (and replay sessions that wrote "") load empty. The
        // latest snapshot wins, mirroring conversation_summary above.
        var origin_cwd = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(origin_cwd);

        // sessions-08 consistency reference. The latest snapshot's
        // recorded turn count wins; 0 when no snapshot carried one
        // (legacy / replay snapshots). Scalar, so no alloc dance.
        var message_count_at_snapshot: usize = 0;

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var line_number: usize = 0;
        var integrity: Integrity = .{};
        // Position of the last bound record seen. Bound records must not go
        // backwards (reordered) or skip (removed from the middle). Records
        // from two processes appending at once may share a position, which
        // is fine.
        var last_seq: ?u64 = null;
        // A transcript the caller pointed at by path keeps whatever session
        // id its own records were bound to; only store-owned sessions must
        // match the id they are loaded under.
        const expect_sid: ?[]const u8 = if (self.isExternal(session_id)) null else session_id;
        self.last_unknown_kid_set = false;
        while (lines.next()) |line| {
            line_number += 1;
            if (line.len == 0) continue;

            const decoded = self.decodeLine(line, expect_sid) catch |err| {
                if (err == error.OutOfMemory) return err;
                // An encrypted record that will not open. It is NOT skipped
                // quietly: the conversation would come back with turns
                // missing while reporting success. Counted, and `load`
                // refuses below unless a partial result was asked for. Its
                // clear position still counts, so the next record is not
                // also reported as a gap.
                integrity.undecryptable += 1;
                // A record with no key id was sealed by 0.12.117 or earlier:
                // when no key opens it, the likeliest cause is a key this
                // install no longer has, not tampering.
                if (std.mem.indexOf(u8, line[0..@min(line.len, 512)], "\"kid\":") == null) integrity.undecryptable_legacy += 1;
                std.log.debug("session: record {d} of {s} cannot be decrypted: {s}", .{ line_number, path, @errorName(err) });
                if (envelopeSeq(line)) |s| last_seq = if (last_seq) |ls| @max(ls, s) else s;
                continue;
            };
            const decoded_line = decoded.bytes;
            defer self.allocator.free(decoded_line);

            if (decoded.bound) {
                if (!decoded.sid_ok) {
                    integrity.foreign += 1;
                    continue;
                }
                if (last_seq) |ls| {
                    if (decoded.seq < ls) {
                        integrity.out_of_order += 1;
                    } else if (decoded.seq > ls + 1) {
                        integrity.missing += @intCast(decoded.seq - ls - 1);
                    }
                }
                last_seq = if (last_seq) |ls| @max(ls, decoded.seq) else decoded.seq;
            } else if (decoded.sealed) {
                integrity.unbound += 1;
            }

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, decoded_line, .{}) catch |err| {
                // A torn write from a crashed process: `healTornTail` isolates
                // it on its own line before the next append, so it costs only
                // itself. Skipped, as before, and counted.
                integrity.torn += 1;
                if (integrity.torn <= 3) {
                    std.log.warn("session: skipping unparseable record in {s} at line {d}: {s}", .{ path, line_number, @errorName(err) });
                }
                continue;
            };
            defer parsed.deinit();

            const root = parsed.value;
            if (root != .object) continue;
            const obj = root.object;

            const kind = getString(obj, "type") orelse continue;
            if (std.mem.eql(u8, kind, "turn")) {
                const role_str = getString(obj, "role") orelse continue;
                const content = getString(obj, "content") orelse continue;
                const ts = getInteger(obj, "timestamp") orelse clock.nowSeconds();
                // Legacy records (written before the uuid field existed)
                // load with uuid == "". We always dup (even "") so the
                // matching free in LoadedSession.deinit is unconditional
                // and never aliases an empty string literal.
                const turn_uuid = getString(obj, "uuid") orelse "";

                // Reserve the slot first so the final append is infallible;
                // otherwise the duped content/uuid leak when history.append OOMs.
                try history.ensureUnusedCapacity(1);
                const owned_content = try self.allocator.dupe(u8, content);
                errdefer self.allocator.free(owned_content);
                const owned_uuid = try self.allocator.dupe(u8, turn_uuid);
                history.appendAssumeCapacity(.{
                    .role = parseRole(role_str),
                    .content = owned_content,
                    .timestamp = ts,
                    .uuid = owned_uuid,
                });
            } else if (std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "system")) {
                // sessions-storage-01: Claude-Code-shaped turn record. A
                // bare `type:"system"` (no `subtype`) is a role turn; a
                // `subtype:"compact_boundary"` system record
                // (sessions-storage-missed-199) is a structural marker with
                // no `message` payload, so it falls through untouched.
                if (getString(obj, "subtype") != null) continue;
                const message_obj = switch (obj.get("message") orelse continue) {
                    .object => |m| m,
                    else => continue,
                };
                const role_str = getString(message_obj, "role") orelse kind;
                // `message` is the API message verbatim, so `content` is
                // either the plain string `appendTurn` writes or the API's
                // content-BLOCK array -- which is the shape a transcript
                // written by another CLI, or handed to `--resume` as a file
                // path, carries. Both flatten to the single string a
                // `HistoryTurn` holds.
                const content_value = message_obj.get("content") orelse continue;
                const owned_content = (try flattenMessageContent(self.allocator, content_value)) orelse continue;
                errdefer self.allocator.free(owned_content);
                const ts_iso = getString(obj, "timestamp");
                const ts = if (ts_iso) |s| (parseIso8601ToEpoch(s) orelse clock.nowSeconds()) else clock.nowSeconds();
                const turn_uuid = getString(obj, "uuid") orelse "";

                try history.ensureUnusedCapacity(1);
                const owned_uuid = try self.allocator.dupe(u8, turn_uuid);
                history.appendAssumeCapacity(.{
                    .role = parseRole(role_str),
                    .content = owned_content,
                    .timestamp = ts,
                    .uuid = owned_uuid,
                });
            } else if (std.mem.eql(u8, kind, "snapshot") or std.mem.eql(u8, kind, "summary")) {
                // Two sequential dupes must be guarded so the first is
                // freed if the second OOMs -- previously the first leaked.
                // The `committed` flag disables the errdefer once both
                // dupes have been aliased into conversation_summary /
                // handoff_summary, so the outer function-scope errdefers
                // on those two vars take over and we don't double-free.
                var committed = false;
                const next_conversation_summary = try self.allocator.dupe(u8, getString(obj, "conversation_summary") orelse "");
                errdefer if (!committed) self.allocator.free(next_conversation_summary);
                const next_handoff_summary = try self.allocator.dupe(u8, getString(obj, "handoff_summary") orelse "");
                errdefer if (!committed) self.allocator.free(next_handoff_summary);
                // origin_cwd absent on legacy/pre-breadcrumb snapshots -> "".
                const next_origin_cwd = try self.allocator.dupe(u8, getString(obj, "origin_cwd") orelse "");
                errdefer if (!committed) self.allocator.free(next_origin_cwd);

                self.allocator.free(conversation_summary);
                conversation_summary = next_conversation_summary;
                self.allocator.free(handoff_summary);
                handoff_summary = next_handoff_summary;
                self.allocator.free(origin_cwd);
                origin_cwd = next_origin_cwd;
                committed = true;

                // sessions-08: record the latest snapshot's turn count
                // (absent on legacy snapshots -> leave the prior value).
                if (getInteger(obj, "message_count_at_snapshot")) |n| {
                    message_count_at_snapshot = if (n < 0) 0 else @intCast(n);
                }

                clearArrayListStrings(self.allocator, &facts);
                clearArrayListStrings(self.allocator, &decisions);
                clearArrayListStrings(self.allocator, &open_tasks);
                clearArrayListStrings(self.allocator, &file_focus);
                clearArrayListStrings(self.allocator, &outcomes);
                clearArrayListStrings(self.allocator, &pinned_facts);
                clearArrayListStrings(self.allocator, &completed_tasks);
                clearArrayListStrings(self.allocator, &activated_conditional_skills);

                try copyJsonArrayStrings(self.allocator, obj, "facts", &facts);
                try copyJsonArrayStrings(self.allocator, obj, "decisions", &decisions);
                try copyJsonArrayStrings(self.allocator, obj, "open_tasks", &open_tasks);
                try copyJsonArrayStrings(self.allocator, obj, "file_focus", &file_focus);
                try copyJsonArrayStrings(self.allocator, obj, "recent_tool_outcomes", &outcomes);
                try copyJsonArrayStrings(self.allocator, obj, "pinned_facts", &pinned_facts);
                try copyJsonArrayStrings(self.allocator, obj, "completed_tasks", &completed_tasks);
                try copyJsonArrayStrings(self.allocator, obj, "activated_conditional_skills", &activated_conditional_skills);
            }
        }

        // Refuse before anything below takes ownership: every errdefer above
        // still owns what it frees.
        if (self.last_unknown_kid_set) {
            integrity.unknown_kid = self.last_unknown_kid;
            integrity.unknown_kid_set = true;
        }
        if (integrity.failures() > 0) {
            if (!self.integrity_quiet) self.reportIntegrity(session_id, integrity);
            if (!self.allow_partial) return error.SessionIntegrity;
        }

        const facts_owned = try arrayListToConstSlice(self.allocator, facts.items);
        errdefer freeStringList(self.allocator, facts_owned);

        const decisions_owned = try arrayListToConstSlice(self.allocator, decisions.items);
        errdefer freeStringList(self.allocator, decisions_owned);

        const open_tasks_owned = try arrayListToConstSlice(self.allocator, open_tasks.items);
        errdefer freeStringList(self.allocator, open_tasks_owned);

        const file_focus_owned = try arrayListToConstSlice(self.allocator, file_focus.items);
        errdefer freeStringList(self.allocator, file_focus_owned);

        const outcomes_owned = try arrayListToConstSlice(self.allocator, outcomes.items);
        errdefer freeStringList(self.allocator, outcomes_owned);

        const pinned_facts_owned = try arrayListToConstSlice(self.allocator, pinned_facts.items);
        errdefer freeStringList(self.allocator, pinned_facts_owned);

        const completed_tasks_owned = try arrayListToConstSlice(self.allocator, completed_tasks.items);
        errdefer freeStringList(self.allocator, completed_tasks_owned);

        const activated_conditional_skills_owned = try arrayListToConstSlice(self.allocator, activated_conditional_skills.items);
        errdefer freeStringList(self.allocator, activated_conditional_skills_owned);

        facts.deinit();
        decisions.deinit();
        open_tasks.deinit();
        file_focus.deinit();
        outcomes.deinit();
        pinned_facts.deinit();
        completed_tasks.deinit();
        activated_conditional_skills.deinit();

        return .{
            .integrity = integrity,
            .id = try self.allocator.dupe(u8, session_id),
            .history = try history.toOwnedSlice(),
            .snapshot = .{
                .facts = facts_owned,
                .decisions = decisions_owned,
                .open_tasks = open_tasks_owned,
                .file_focus = file_focus_owned,
                .recent_tool_outcomes = outcomes_owned,
                .handoff_summary = handoff_summary,
                .pinned_facts = pinned_facts_owned,
                .completed_tasks = completed_tasks_owned,
                .activated_conditional_skills = activated_conditional_skills_owned,
                .message_count_at_snapshot = message_count_at_snapshot,
            },
            .conversation_summary = conversation_summary,
            .origin_cwd = origin_cwd,
        };
    }

    /// Tell the user, on stderr, which records of `session_id` could not be
    /// used and what to do about it. Written once per load.
    fn reportIntegrity(self: *Store, session_id: []const u8, integrity: Integrity) void {
        const w = std_io.stderrWriter();
        const verb: []const u8 = if (self.allow_partial) "warning" else "error";
        w.print("{s}: session {s}: {d} record(s) cannot be used", .{ verb, session_id, integrity.failures() }) catch return;
        w.writeAll(" (") catch return;
        var first = true;
        const parts = [_]struct { n: usize, what: []const u8 }{
            .{ .n = integrity.undecryptable, .what = "cannot be decrypted" },
            .{ .n = integrity.foreign, .what = "belong to another session" },
            .{ .n = integrity.out_of_order, .what = "out of order" },
            .{ .n = integrity.missing, .what = "missing from the middle" },
        };
        for (parts) |p| {
            if (p.n == 0) continue;
            if (!first) w.writeAll(", ") catch return;
            first = false;
            w.print("{d} {s}", .{ p.n, p.what }) catch return;
        }
        w.writeAll(").\n") catch return;
        if (integrity.undecryptable > 0) {
            if (self.keyring == null) {
                w.writeAll("  - No session key is loaded. Restore the keychain entry zcode/__session_key__, or set ZCODE_SESSION_KEY to the key the session was written under.\n") catch {};
            } else if (integrity.unknown_kid_set) {
                w.print("  - They were sealed under key {s}, which this install does not have. Restore that key (keychain entry zcode/__session_key_{s}__, or ZCODE_SESSION_KEY).\n", .{ &integrity.unknown_kid, &integrity.unknown_kid }) catch {};
            } else if (integrity.undecryptable_legacy == integrity.undecryptable) {
                w.writeAll("  - They were written by zcode 0.12.117 or earlier, which recorded no key id, and no key this install has opens them: the key they were sealed under was lost or replaced (or the records were altered). Restore that key, or set ZCODE_SESSION_KEY to it.\n") catch {};
            } else {
                w.writeAll("  - Their authentication tags do not verify: the transcript was altered.\n") catch {};
            }
        }
        if (integrity.foreign + integrity.out_of_order + integrity.missing > 0) {
            w.writeAll("  - The transcript was edited outside zcode: records were moved, reordered or removed.\n") catch {};
        }
        if (self.allow_partial) {
            w.writeAll("  - Continuing with the readable records only (--allow-partial).\n") catch {};
        } else {
            w.writeAll("  - Refusing to continue with part of the conversation missing. Re-run with --allow-partial to use only the readable records.\n") catch {};
        }
    }

    /// List every session in `self.sessions_dir` (the pre-migration flat
    /// layout). This is the ORIGINAL `list()` behavior, preserved exactly
    /// so every caller that never opts into a `cwd` (background replay, the
    /// REPL session switcher, tests) keeps seeing what it always did.
    /// sessions-storage-02's per-project view lives in `listForActiveProject`
    /// / `listAllProjects` below.
    pub fn list(self: *Store) ![]SessionEntry {
        return self.listDir(self.sessions_dir);
    }

    /// List sessions in the CURRENT project's bucket (sessions-storage-02/04:
    /// `<zcode_home>/projects/<slug(active_cwd)>/`) when `active_cwd` is
    /// known; otherwise falls back to `list()`'s flat-directory scan so a
    /// caller that never set `active_cwd` is unaffected.
    ///
    /// Also folds in `self.sessions_dir`, the pre-migration flat layout: a
    /// session sitting there predates per-project sharding (or was written
    /// by a caller that never set `active_cwd`) and so carries no project
    /// affiliation at all -- it belongs in every project's default view,
    /// not only under `--all-projects`. Without this, such a session
    /// silently vanished from `session list` the instant `active_cwd` was
    /// set (it still resumed fine via `sessionPath`'s cross-project scan;
    /// it just stopped being listed).
    pub fn listForActiveProject(self: *Store) ![]SessionEntry {
        if (self.active_cwd.len == 0) return self.list();
        const project_dir = try self.projectDirForCwd(self.active_cwd);
        defer self.allocator.free(project_dir);
        const project_entries = try self.withLegacyBucketEntries(project_dir, try self.listDir(project_dir));
        errdefer self.freeSessionEntries(project_entries);

        if (std.mem.eql(u8, self.sessions_dir, project_dir)) return project_entries;

        const legacy_entries = try self.listDir(self.sessions_dir);
        if (legacy_entries.len == 0) {
            self.allocator.free(legacy_entries);
            return project_entries;
        }
        errdefer self.freeSessionEntries(legacy_entries);

        var out = std.array_list.Managed(SessionEntry).init(self.allocator);
        errdefer {
            for (out.items) |e| {
                self.allocator.free(e.id);
                if (e.label) |l| self.allocator.free(l);
                if (e.origin_cwd) |o| self.allocator.free(o);
            }
            out.deinit();
        }
        try out.appendSlice(project_entries);
        try out.appendSlice(legacy_entries);
        // Both source slices' entries have been copied (moved, not
        // duplicated) into `out`; free only the now-empty backing slices.
        self.allocator.free(project_entries);
        self.allocator.free(legacy_entries);

        std.mem.sort(SessionEntry, out.items, {}, lessRecentFirst);
        return out.toOwnedSlice();
    }

    /// List every session across the legacy flat directory AND every
    /// `<zcode_home>/projects/<slug>/` bucket (sessions-storage-02
    /// `--all-projects` / `-a`). Each entry's `origin_cwd` (when present)
    /// tells the caller which project it came from.
    pub fn listAllProjects(self: *Store) ![]SessionEntry {
        var out = std.array_list.Managed(SessionEntry).init(self.allocator);
        errdefer {
            for (out.items) |e| {
                self.allocator.free(e.id);
                if (e.label) |l| self.allocator.free(l);
                if (e.origin_cwd) |o| self.allocator.free(o);
            }
            out.deinit();
        }

        // Legacy flat dir. list() dupes id/label/origin -- take ownership by
        // moving each entry into `out` and freeing only the outer slice.
        const legacy = try self.list();
        defer self.allocator.free(legacy);
        try out.appendSlice(legacy);

        const projects_root = try std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects" });
        defer self.allocator.free(projects_root);
        var dir = std.Io.Dir.cwd().openDir(rt.io, projects_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                std.mem.sort(SessionEntry, out.items, {}, lessRecentFirst);
                return out.toOwnedSlice();
            },
            else => return err,
        };
        defer dir.close(rt.io);

        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .directory) continue;
            const sub_dir = try std.fs.path.join(self.allocator, &.{ projects_root, entry.name });
            defer self.allocator.free(sub_dir);
            const sub_entries = self.listDir(sub_dir) catch continue;
            defer self.allocator.free(sub_entries);
            try out.appendSlice(sub_entries);
        }

        std.mem.sort(SessionEntry, out.items, {}, lessRecentFirst);
        return out.toOwnedSlice();
    }

    /// Shared readdir scan behind `list`/`listForActiveProject`/
    /// `listAllProjects`. Reads the `.label`/`.origin` sidecars directly out
    /// of `dir_path` (rather than through the general `sessionPath`
    /// resolver) since the caller already knows exactly where the `.jsonl`
    /// lives -- this keeps a directory listing to two stats per entry
    /// instead of triggering the resolver's cross-project scan fallback.
    fn listDir(self: *Store, dir_path: []const u8) ![]SessionEntry {
        var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return self.allocator.alloc(SessionEntry, 0),
            else => return err,
        };
        defer dir.close(rt.io);

        var it = dir.iterate();
        var out = std.array_list.Managed(SessionEntry).init(self.allocator);
        defer out.deinit();

        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;

            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            const file_path = try std.fs.path.join(self.allocator, &.{ dir_path, entry.name });
            defer self.allocator.free(file_path);

            const stat = try std.Io.Dir.cwd().statFile(rt.io, file_path, .{});
            const ts: i64 = @intCast(@divTrunc(stat.mtime.toNanoseconds(), std.time.ns_per_s));

            // Reserve the out slot first so the final append is
            // infallible; otherwise id_owned and label_slice (if non-null)
            // leaked when out.append OOM'd.
            try out.ensureUnusedCapacity(1);
            const id_owned = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_owned);
            // Best-effort sidecar reads: missing is the common case (never
            // renamed / no known origin), so swallow errors.
            const label_slice = self.readSidecarInDir(dir_path, id, ".label", 1024) catch null;
            const origin_slice = self.readSidecarInDir(dir_path, id, ".origin", 4096) catch null;
            // Tags are an opt-in per-session sidecar read; most
            // sessions have none. list() stays cheap by leaving
            // entry.tags empty -- callers that actually need tags
            // call readTags(id) themselves.
            out.appendAssumeCapacity(.{
                .id = id_owned,
                .updated_ts = ts,
                .label = label_slice,
                .origin_cwd = origin_slice,
            });
        }

        std.mem.sort(SessionEntry, out.items, {}, lessRecentFirst);
        return out.toOwnedSlice();
    }

    fn readSidecarInDir(self: *Store, dir_path: []const u8, id: []const u8, suffix: []const u8, limit: usize) !?[]u8 {
        const filename = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ id, suffix });
        defer self.allocator.free(filename);
        const path = try std.fs.path.join(self.allocator, &.{ dir_path, filename });
        defer self.allocator.free(path);
        // No opportunistic re-sealing here: this runs inside a directory
        // listing, and writing into the directory being iterated is how a
        // readdir loop skips entries.
        if (isPrivateSidecar(suffix)) return self.readPrivateSidecarAt(path, id, suffix, limit, false);
        return readTrimmedSidecar(self.allocator, path, limit);
    }

    /// The sidecars that hold conversation-derived text: the user's title,
    /// the model's title, and the first prompt verbatim. They are sealed
    /// with the session key whenever this store has one, like the transcript
    /// they summarise. The others (`.origin`, `.branch`, `.mode`, ...) hold
    /// paths and flags a directory listing reads, and stay plaintext 0600.
    pub const PRIVATE_SIDECARS = [_][]const u8{ ".label", ".aititle", ".firstprompt" };

    fn isPrivateSidecar(suffix: []const u8) bool {
        for (PRIVATE_SIDECARS) |p| if (std.mem.eql(u8, p, suffix)) return true;
        return false;
    }

    /// Read a private sidecar: sealed, or (written by 0.12.117 or earlier,
    /// or while encryption was off) plaintext. A plaintext one is re-sealed
    /// in place, atomically, when this store has a key and `convert` is set.
    /// Returns the trimmed value, or null when absent, empty, or sealed under
    /// a key this install does not have (it is display metadata; the
    /// transcript it summarises is what `load` reports on).
    fn readPrivateSidecarAt(self: *Store, path: []const u8, session_id: []const u8, suffix: []const u8, limit: usize, convert: bool) !?[]u8 {
        const raw = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(limit * 2 + 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(raw);
        const trimmed_raw = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed_raw.len == 0) return null;

        if (at_rest.looksSealedLine(trimmed_raw)) {
            const opened = at_rest.openText(self.allocator, self.keyring, trimmed_raw, .sidecar, &.{ session_id, suffix }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    std.log.debug("session: {s} sidecar of {s} cannot be opened: {s}", .{ suffix, session_id, @errorName(err) });
                    return null;
                },
            };
            defer self.allocator.free(opened);
            const t = std.mem.trim(u8, opened, " \t\r\n");
            if (t.len == 0) return null;
            return try self.allocator.dupe(u8, t);
        }

        if (trimmed_raw.len > limit) return error.StreamTooLong;
        const value = try self.allocator.dupe(u8, trimmed_raw);
        if (convert and self.keyring != null) {
            self.writePrivateSidecarAt(path, session_id, suffix, value) catch |err| {
                std.log.warn("session: could not re-seal {s} sidecar of {s}: {s}", .{ suffix, session_id, @errorName(err) });
            };
        }
        return value;
    }

    fn writePrivateSidecarAt(self: *Store, path: []const u8, session_id: []const u8, suffix: []const u8, value: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try paths.ensureDir(dir);
        if (self.keyring) |kr| {
            const sealed = try at_rest.sealText(self.allocator, kr, value, .sidecar, &.{ session_id, suffix });
            defer self.allocator.free(sealed);
            const line = try std.mem.concat(self.allocator, u8, &.{ sealed, "\n" });
            defer self.allocator.free(line);
            try writeSidecarAtomic(self.allocator, path, line);
            return;
        }
        try writeSidecarAtomic(self.allocator, path, value);
    }

    pub fn freeSessionEntries(self: *Store, entries: []SessionEntry) void {
        for (entries) |entry| {
            self.allocator.free(entry.id);
            if (entry.label) |label| self.allocator.free(label);
            if (entry.origin_cwd) |origin| self.allocator.free(origin);
            if (entry.tags.len > 0) self.freeTags(entry.tags);
        }
        self.allocator.free(entries);
    }

    /// Shared sidecar-path builder for every `<id>.<suffix>` metadata file
    /// (`.label`, `.tags`, `.aititle`, `.branch`, `.mode`, `.color`,
    /// `.firstprompt`, `.prlinks`, `.origin`, `.parent`). Resolves through
    /// `sessionPath` (rather than hardcoding `self.sessions_dir`) so a
    /// sidecar always lives next to wherever this session's `.jsonl`
    /// actually is (or will be) -- essential once sessions-storage-02
    /// per-project buckets exist, since a session's real directory is no
    /// longer always the flat `sessions_dir`.
    ///
    /// bench-r19 FIX-UP: resolved through `ownedSessionPath`, so it is always
    /// a path in a directory this store owns. An ADOPTED transcript
    /// (`--resume <path>`) is the one case where that differs from
    /// `sessionPath`, and the difference is the point: resuming
    /// `~/notes/chat.jsonl` must not start writing `~/notes/chat.origin`,
    /// `.label`, `.firstprompt`, `.aititle`, `.parent`, `.branch`, `.mode`,
    /// `.color` or `.prlinks` beside the user's own file, nor `ensureDir` a
    /// directory zcode was only ever given one file in. The conversation goes
    /// where the caller pointed; zcode's bookkeeping stays zcode's.
    fn sidecarPath(self: *Store, session_id: []const u8, suffix: []const u8) ![]u8 {
        const session_file = try self.ownedSessionPath(session_id);
        defer self.allocator.free(session_file);
        const base = session_file[0 .. session_file.len - ".jsonl".len];
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, suffix });
    }

    fn tagsPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".tags");
    }

    /// Read the tag list for `session_id` from its sidecar file.
    /// Returns a heap-allocated slice (possibly empty) when the
    /// sidecar is missing -- callers ALWAYS pair the return with
    /// `freeTags` to keep ownership rules uniform. This matters
    /// because conditional-free based on `len > 0` leaked the
    /// empty-slice alloc in the FileNotFound path.
    pub fn freeTags(self: *Store, tags: [][]u8) void {
        for (tags) |t| self.allocator.free(t);
        self.allocator.free(tags);
    }

    /// Read the tag list for `session_id`. Prefers the `.tags` sidecar; when
    /// it is missing (sessions-storage-missed-201 -- a session predating the
    /// sidecar, or a `.jsonl` copied elsewhere without it) falls back to the
    /// comma-joined `tag` field `appendSnapshot` stamps onto every summary
    /// record with the tags current as of that turn, mirroring the
    /// reference's own `tag` field. Returns an empty slice when neither
    /// source has any tags. Caller owns the result (free via `freeTags`).
    pub fn readTags(self: *Store, session_id: []const u8) ![][]u8 {
        const path = try self.tagsPath(session_id);
        defer self.allocator.free(path);

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return self.tagsFromJsonlFallback(session_id),
            else => return err,
        };
        defer self.allocator.free(bytes);

        var out = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (out.items) |item| self.allocator.free(item);
            out.deinit();
        }
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            try out.append(try self.allocator.dupe(u8, trimmed));
        }
        return out.toOwnedSlice();
    }

    /// sessions-storage-missed-201: split the last record's comma-joined
    /// `tag` field back into individual tags. Returns an empty slice (never
    /// an error) when the session file is missing or has no `tag` field.
    fn tagsFromJsonlFallback(self: *Store, session_id: []const u8) ![][]u8 {
        const session_path = self.sessionPath(session_id) catch return try self.allocator.alloc([]u8, 0);
        defer self.allocator.free(session_path);
        const joined = self.lastRecordField(session_path, "tag") orelse return try self.allocator.alloc([]u8, 0);
        defer self.allocator.free(joined);

        var out = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (out.items) |item| self.allocator.free(item);
            out.deinit();
        }
        var it = std.mem.splitScalar(u8, joined, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            try out.append(try self.allocator.dupe(u8, trimmed));
        }
        return out.toOwnedSlice();
    }

    /// Overwrite the tag list for `session_id`. Empty input deletes
    /// the sidecar file. Each tag is trimmed and whitespace-free
    /// tags are dropped.
    pub fn setTags(self: *Store, session_id: []const u8, tags: []const []const u8) !void {
        const path = try self.tagsPath(session_id);
        defer self.allocator.free(path);

        var rendered = std_io.StringBuilder.init(self.allocator);
        defer rendered.deinit();
        for (tags) |tag| {
            const trimmed = std.mem.trim(u8, tag, " \t\r\n");
            if (trimmed.len == 0) continue;
            try rendered.appendSlice(trimmed);
            try rendered.append('\n');
        }

        if (rendered.items().len == 0) {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }

        try paths.ensureDir(self.sessions_dir);
        try writeSidecarAtomic(self.allocator, path, rendered.items());
    }

    /// Add a tag. Returns true when the tag was appended, false
    /// when it was already present. Tags are case-sensitive to
    /// match how users type them.
    pub fn addTag(self: *Store, session_id: []const u8, tag_raw: []const u8) !bool {
        const trimmed = std.mem.trim(u8, tag_raw, " \t\r\n");
        if (trimmed.len == 0) return false;

        const existing = try self.readTags(session_id);
        defer self.freeTags(existing);
        for (existing) |t| if (std.mem.eql(u8, t, trimmed)) return false;

        var next = std.array_list.Managed([]const u8).init(self.allocator);
        defer next.deinit();
        for (existing) |t| try next.append(t);
        try next.append(trimmed);
        try self.setTags(session_id, next.items);
        return true;
    }

    /// Remove a tag. Returns true when removed, false when it
    /// wasn't present.
    pub fn removeTag(self: *Store, session_id: []const u8, tag_raw: []const u8) !bool {
        const trimmed = std.mem.trim(u8, tag_raw, " \t\r\n");
        if (trimmed.len == 0) return false;

        const existing = try self.readTags(session_id);
        defer self.freeTags(existing);

        var next = std.array_list.Managed([]const u8).init(self.allocator);
        defer next.deinit();
        var removed = false;
        for (existing) |t| {
            if (!removed and std.mem.eql(u8, t, trimmed)) {
                removed = true;
                continue;
            }
            try next.append(t);
        }
        if (!removed) return false;
        try self.setTags(session_id, next.items);
        return true;
    }

    /// Return the path to the sidecar label file for `session_id`.
    /// Caller owns the returned slice.
    fn labelPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".label");
    }

    /// Read the human-readable label for `session_id`. Prefers the
    /// `.label` sidecar file `<sessions_dir>/<session_id>.label`; when it is
    /// missing (sessions-storage-missed-201 -- a session predating the
    /// sidecar, or a `.jsonl` copied elsewhere without it) falls back to the
    /// `customTitle` field `appendSnapshot` stamps onto every summary
    /// record, mirroring the reference's own `customTitle` field. Returns
    /// null when neither source has one (the common case -- sessions start
    /// without a label). Caller owns the returned slice.
    pub fn readLabel(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.labelPath(session_id);
        defer self.allocator.free(path);

        if (!fileExists(path)) {
            const session_path = self.sessionPath(session_id) catch return null;
            defer self.allocator.free(session_path);
            return self.lastRecordField(session_path, "customTitle");
        }
        // Trimmed, so a newline at the end of an editor-edited file doesn't
        // pollute the rendered label.
        return self.readPrivateSidecarAt(path, session_id, ".label", 1024, true);
    }

    /// Write `label` to the sidecar file for `session_id`. Passing
    /// an empty label deletes the sidecar file (equivalent to
    /// clearing the label). The sessions directory is created if it
    /// does not already exist.
    pub fn setLabel(self: *Store, session_id: []const u8, label: []const u8) !void {
        const path = try self.labelPath(session_id);
        defer self.allocator.free(path);

        const trimmed = std.mem.trim(u8, label, " \t\r\n");
        if (trimmed.len == 0) {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }

        try paths.ensureDir(self.sessions_dir);
        try self.writePrivateSidecarAt(path, session_id, ".label", trimmed);
    }

    /// Return the path to the AI-title sidecar file for `session_id`.
    /// Caller owns the returned slice. The AI title lives in a distinct
    /// `<id>.aititle` sidecar (Phase 11 sessions-06) so it never collides
    /// with a user-set `.label` -- this is what lets a `/rename` always win.
    fn aiTitlePath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".aititle");
    }

    /// Read the AI-generated title for `session_id`. Prefers the
    /// `.aititle` sidecar file `<sessions_dir>/<session_id>.aititle`; when
    /// it is missing (sessions-storage-missed-201 -- predates the sidecar,
    /// or a `.jsonl` copied elsewhere without it) falls back to the
    /// `aiTitle` field `appendSnapshot` stamps onto every summary record,
    /// mirroring the reference's own `aiTitle` field. Returns null when
    /// neither source has one (common case -- a title is generated
    /// best-effort after the first turn and may never exist offline).
    /// Caller owns the returned slice.
    pub fn readAiTitle(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.aiTitlePath(session_id);
        defer self.allocator.free(path);

        if (!fileExists(path)) {
            const session_path = self.sessionPath(session_id) catch return null;
            defer self.allocator.free(session_path);
            return self.lastRecordField(session_path, "aiTitle");
        }
        return self.readPrivateSidecarAt(path, session_id, ".aititle", 1024, true);
    }

    /// Write `title` to the AI-title sidecar for `session_id`. Passing an
    /// empty title deletes the sidecar. Newlines are stripped (the caller's
    /// title parser already does this, but guard here too) so a stray
    /// newline cannot corrupt a TSV `/session list` row. The sessions
    /// directory is created if it does not already exist.
    pub fn setAiTitle(self: *Store, session_id: []const u8, title: []const u8) !void {
        const path = try self.aiTitlePath(session_id);
        defer self.allocator.free(path);

        const trimmed = std.mem.trim(u8, title, " \t\r\n");
        if (trimmed.len == 0) {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }

        // Replace any embedded line terminators with spaces so the title is
        // always single-line on disk.
        var safe = std_io.StringBuilder.init(self.allocator);
        defer safe.deinit();
        for (trimmed) |ch| {
            if (ch == '\n' or ch == '\r') {
                try safe.append(' ');
            } else {
                try safe.append(ch);
            }
        }

        try paths.ensureDir(self.sessions_dir);
        try self.writePrivateSidecarAt(path, session_id, ".aititle", safe.items());
    }

    // ── Session metadata sidecars (Phase 11 sessions-07) ──────────────
    // git branch / first prompt / PR links live in distinct sidecar
    // files next to the session jsonl, mirroring the .label / .tags /
    // .aititle pattern so the JSONL record schema stays stable (no
    // migration). All writes go through writeSidecarAtomic so a reader
    // never sees a torn file, and all sidecars are 0o600.

    /// Return the path to the git-branch sidecar (`<id>.branch`).
    /// Caller owns the returned slice.
    fn branchPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".branch");
    }

    /// Read the persisted git branch for `session_id`. Prefers the `.branch`
    /// sidecar (cheap, and reflects the branch as of the LAST write to it);
    /// when the sidecar is missing (session predates the sidecar, or the
    /// `.jsonl` was copied to another machine without it -- sessions-
    /// storage-missed-201) falls back to the `gitBranch` field zcode's own
    /// Claude-Code-shaped schema (sessions-storage-01) already stamps on
    /// every turn record, so the branch is never silently lost even when
    /// only the `.jsonl` survives. Returns null when neither source has it.
    /// Caller owns the returned slice.
    pub fn readBranch(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.branchPath(session_id);
        defer self.allocator.free(path);
        if (try readTrimmedSidecar(self.allocator, path, 1024)) |sidecar| return sidecar;

        const session_path = self.sessionPath(session_id) catch return null;
        defer self.allocator.free(session_path);
        return self.lastRecordField(session_path, "gitBranch");
    }

    /// Persist the git branch for `session_id`. Empty input deletes the
    /// sidecar. Embedded newlines are replaced with spaces so the value
    /// stays single-line (it feeds TSV `/session list` rows).
    pub fn setBranch(self: *Store, session_id: []const u8, branch: []const u8) !void {
        const path = try self.branchPath(session_id);
        defer self.allocator.free(path);
        try self.writeSingleLineSidecar(path, branch);
    }

    /// Return the path to the session-mode sidecar (`<id>.mode`).
    /// Caller owns the returned slice.
    fn modePath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".mode");
    }

    /// Read the persisted session mode for `session_id` (e.g. "coordinator" or
    /// "normal"). Prefers the `.mode` sidecar; when it is missing
    /// (sessions-storage-missed-201 -- pre-feature, a session that never
    /// recorded a mode, or a `.jsonl` copied elsewhere without its sidecar)
    /// falls back to the `zcodeMode` field `appendSnapshot` stamps onto
    /// every summary record (a zcode extension -- coordinator mode has no
    /// reference equivalent). Returns null when neither source has one.
    /// Caller owns the returned slice. Used by the resume path to
    /// reconcile coordinator mode (remote-server-01).
    pub fn readMode(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.modePath(session_id);
        defer self.allocator.free(path);
        if (try readTrimmedSidecar(self.allocator, path, 256)) |sidecar| return sidecar;

        const session_path = self.sessionPath(session_id) catch return null;
        defer self.allocator.free(session_path);
        return self.lastRecordField(session_path, "zcodeMode");
    }

    /// Persist the session mode for `session_id`. Empty input deletes the
    /// sidecar. Mirrors the `.branch` / `.label` sidecar pattern so the JSONL
    /// record schema stays stable.
    pub fn setMode(self: *Store, session_id: []const u8, mode: []const u8) !void {
        const path = try self.modePath(session_id);
        defer self.allocator.free(path);
        try self.writeSingleLineSidecar(path, mode);
    }

    /// Return the path to the prompt-bar accent color sidecar (`<id>.color`).
    /// Caller owns the returned slice.
    fn colorPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".color");
    }

    /// Read the persisted prompt-bar accent color for `session_id`
    /// (commands-sweep-03). Prefers the `.color` sidecar; when it is
    /// missing (sessions-storage-missed-201 -- a `.jsonl` copied elsewhere
    /// without its sidecar) falls back to the `zcodeColor` field
    /// `appendSnapshot` stamps onto every summary record (a zcode
    /// extension -- the accent color has no reference equivalent). Returns
    /// null when neither source has one (default color). Caller owns the
    /// returned slice.
    pub fn readColor(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.colorPath(session_id);
        defer self.allocator.free(path);
        if (try readTrimmedSidecar(self.allocator, path, 64)) |sidecar| return sidecar;

        const session_path = self.sessionPath(session_id) catch return null;
        defer self.allocator.free(session_path);
        return self.lastRecordField(session_path, "zcodeColor");
    }

    /// Persist the prompt-bar accent color for `session_id`. Empty input
    /// deletes the sidecar (resets to the default color). Mirrors the
    /// `.branch` / `.mode` sidecar pattern so the JSONL record schema stays
    /// stable.
    pub fn setColor(self: *Store, session_id: []const u8, color: []const u8) !void {
        const path = try self.colorPath(session_id);
        defer self.allocator.free(path);
        try self.writeSingleLineSidecar(path, color);
    }

    /// Return the path to the first-prompt sidecar (`<id>.firstprompt`).
    /// Caller owns the returned slice.
    fn firstPromptPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".firstprompt");
    }

    /// Read the persisted first user prompt for `session_id`. Prefers the
    /// `.firstprompt` sidecar (a cheap, pre-truncated cache); when it is
    /// missing (session predates the sidecar, or the `.jsonl` was copied
    /// elsewhere without it -- sessions-storage-missed-201) falls back to
    /// scanning the `.jsonl` itself for its first user turn's content,
    /// mirroring the reference's own `extractFirstPromptFromEntries` (the
    /// first prompt IS just the first user message; no separate write is
    /// needed for a reader that has the transcript). Returns null when
    /// neither source has one. Caller owns the returned slice.
    pub fn readFirstPrompt(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.firstPromptPath(session_id);
        defer self.allocator.free(path);
        if (try self.readPrivateSidecarAt(path, session_id, ".firstprompt", 16 * 1024, true)) |sidecar| return sidecar;

        const session_path = self.sessionPath(session_id) catch return null;
        defer self.allocator.free(session_path);
        return self.firstUserTurnContent(session_path);
    }

    /// Persist the first user prompt for `session_id` ONLY if no first-prompt
    /// sidecar exists yet. Returns true when it wrote, false when one was
    /// already present (write-once). Embedded newlines are replaced with
    /// spaces so the preview stays single-line. An empty/whitespace prompt
    /// is ignored (returns false).
    pub fn setFirstPromptIfAbsent(self: *Store, session_id: []const u8, prompt: []const u8) !bool {
        const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
        if (trimmed.len == 0) return false;

        const path = try self.firstPromptPath(session_id);
        defer self.allocator.free(path);

        // Existence check: a torn/empty file counts as absent and will be
        // overwritten, which is the desired self-heal.
        if (readTrimmedSidecar(self.allocator, path, 16 * 1024)) |existing| {
            if (existing) |e| {
                self.allocator.free(e);
                return false;
            }
        } else |_| {}

        // Verbatim user text: sealed like the transcript it comes from.
        var safe = std_io.StringBuilder.init(self.allocator);
        defer safe.deinit();
        for (trimmed) |ch| try safe.append(if (ch == '\n' or ch == '\r') ' ' else ch);
        try paths.ensureDir(self.sessions_dir);
        try self.writePrivateSidecarAt(path, session_id, ".firstprompt", safe.items());
        return true;
    }

    /// Return the path to the PR-links sidecar (`<id>.prlinks`).
    /// Caller owns the returned slice.
    fn prLinksPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".prlinks");
    }

    /// Return the path to the origin-cwd sidecar (`<id>.origin`,
    /// sessions-storage-04). Caller owns the returned slice.
    fn originPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".origin");
    }

    /// Read the cheap origin-cwd breadcrumb for `session_id` without a full
    /// `Store.load` (sessions-storage-04). Returns null when the sidecar is
    /// missing (a legacy session, or one that was never written to with a
    /// known `active_cwd`). Caller owns the returned slice.
    pub fn readOrigin(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.originPath(session_id);
        defer self.allocator.free(path);
        return readTrimmedSidecar(self.allocator, path, 4096);
    }

    /// Persist `cwd` as `session_id`'s origin breadcrumb ONLY if no
    /// `.origin` sidecar exists yet (write-once, mirroring
    /// `setFirstPromptIfAbsent`). Returns true when it wrote, false when one
    /// was already present or `cwd` is blank. Called from
    /// appendTurn/appendSnapshot whenever `active_cwd`/`origin_cwd` is known.
    pub fn setOriginIfAbsent(self: *Store, session_id: []const u8, cwd: []const u8) !bool {
        const trimmed = std.mem.trim(u8, cwd, " \t\r\n");
        if (trimmed.len == 0) return false;

        const path = try self.originPath(session_id);
        defer self.allocator.free(path);

        if (readTrimmedSidecar(self.allocator, path, 4096)) |existing| {
            if (existing) |e| {
                self.allocator.free(e);
                return false;
            }
        } else |_| {}

        try paths.ensureDir(std.fs.path.dirname(path) orelse self.sessions_dir);
        try writeSidecarAtomic(self.allocator, path, trimmed);
        return true;
    }

    /// Return the path to the parent-session-id sidecar (`<id>.parent`,
    /// sessions-storage-08): the id of the session `/clear` regenerated
    /// THIS one from, for traceability. Caller owns the returned slice.
    fn parentSessionIdPath(self: *Store, session_id: []const u8) ![]u8 {
        return self.sidecarPath(session_id, ".parent");
    }

    /// Read the parent-session-id breadcrumb for `session_id`
    /// (sessions-storage-08). Returns null when absent (every session that
    /// wasn't minted by `/clear`). Caller owns the returned slice.
    pub fn readParentSessionId(self: *Store, session_id: []const u8) !?[]u8 {
        const path = try self.parentSessionIdPath(session_id);
        defer self.allocator.free(path);
        return readTrimmedSidecar(self.allocator, path, 512);
    }

    /// Record that `session_id` was regenerated from `parent_id` by
    /// `/clear` (sessions-storage-08).
    pub fn setParentSessionId(self: *Store, session_id: []const u8, parent_id: []const u8) !void {
        const path = try self.parentSessionIdPath(session_id);
        defer self.allocator.free(path);
        try paths.ensureDir(std.fs.path.dirname(path) orelse self.sessions_dir);
        try writeSidecarAtomic(self.allocator, path, parent_id);
    }

    /// Regenerate the session id for `/clear`/`/reset`/`/new`
    /// (sessions-storage-08): mirrors edualc's
    /// `regenerateSessionId({ setCurrentAsParent: true })` +
    /// `resetSessionFilePointer()` (src/commands/clear/conversation.ts:203-208).
    /// Writes `old_session_id` a final snapshot (best-effort -- a failure here
    /// must never block the caller from actually clearing, since the whole
    /// point is to leave a clean, resumable stopping point, not to guarantee
    /// one), mints a brand-new UUIDv4 id via `createSessionId` (honoring any
    /// pending `pinNextSessionId`), and records `old_session_id` as the new
    /// id's `.parent` sidecar for traceability. The OLD session's `.jsonl` is
    /// left completely untouched apart from that final snapshot line; the
    /// returned id has no turns on disk yet. Caller owns the result and is
    /// responsible for pointing the live runtime at it (free the old id,
    /// assign the new one) -- this function only touches the store.
    pub fn regenerateSessionForClear(
        self: *Store,
        old_session_id: []const u8,
        final_snapshot: *const types.SessionSnapshot,
        conversation_summary: []const u8,
    ) ![]u8 {
        self.appendSnapshot(old_session_id, final_snapshot, conversation_summary, self.active_cwd) catch |err| {
            std.log.warn("session: /clear final snapshot on {s} failed: {s}", .{ old_session_id, @errorName(err) });
        };
        const new_id = try self.createSessionId();
        errdefer self.allocator.free(new_id);
        self.setParentSessionId(new_id, old_session_id) catch |err| {
            std.log.warn("session: /clear could not record parent sidecar for {s}: {s}", .{ new_id, @errorName(err) });
        };
        return new_id;
    }

    /// Best-effort size-based transcript trim (sessions-storage-missed-200):
    /// the reference tracks and can shrink an oversized transcript rather
    /// than growing it unbounded (bundle symbols `oversized`, `keptBytes`,
    /// `straddleSnapCarryLen`, `boundaryStartOffset` sit right next to its
    /// isCompactSummary logic). Once `path` exceeds `self.max_session_bytes`
    /// this drops the OLDEST whole records until the file is back under half
    /// the cap, and writes a `{"type":"system","subtype":"transcript_trimmed",
    /// "droppedBytes":N,"droppedRecords":M}` marker record in their place so
    /// a reader knows earlier history was cut from disk -- the in-memory
    /// conversation and any compaction summary already taken are unaffected;
    /// this only bounds the on-disk file. Records are kept/dropped as OPAQUE
    /// raw lines (never decoded), so trimming behaves identically whether or
    /// not session encryption is enabled. Called after every append; never
    /// propagates an error -- a failed trim just leaves the file oversized
    /// until the next successful append, exactly like the pre-this-gap
    /// behavior.
    fn trimIfOversized(self: *Store, path: []const u8) void {
        const stat = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return;
        if (stat.size <= self.max_session_bytes) return;

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(self.max_session_bytes * 4 + 1024)) catch return;
        defer self.allocator.free(bytes);

        var lines = std.array_list.Managed([]const u8).init(self.allocator);
        defer lines.deinit();
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            lines.append(line) catch return;
        }
        if (lines.items.len <= 1) return; // nothing safe to drop

        const target: usize = @intCast(self.max_session_bytes / 2);

        // Walk from the tail, keeping whole lines until the next one would
        // push us past target -- but always keep at least the last line so
        // a very large single record can never leave the file empty.
        var kept_bytes: usize = 0;
        var keep_from: usize = lines.items.len;
        while (keep_from > 0) {
            const candidate_len = lines.items[keep_from - 1].len + 1; // + '\n'
            if (kept_bytes > 0 and kept_bytes + candidate_len > target) break;
            kept_bytes += candidate_len;
            keep_from -= 1;
        }
        if (keep_from == 0) return; // whole file already fits from the tail

        var dropped_bytes: usize = 0;
        for (lines.items[0..keep_from]) |line| dropped_bytes += line.len + 1;

        const timestamp = formatIso8601(self.allocator, clock.nowSeconds()) catch return;
        defer self.allocator.free(timestamp);
        var minted: [36]u8 = undefined;
        uuid.v4Hex(&minted);

        var out = std_io.StringBuilder.init(self.allocator);
        defer out.deinit();
        out.writer().print("{f}\n", .{std.json.fmt(.{
            .type = "system",
            .subtype = "transcript_trimmed",
            .uuid = &minted,
            .timestamp = timestamp,
            .isSidechain = false,
            .droppedBytes = dropped_bytes,
            .droppedRecords = keep_from,
        }, .{})}) catch return;
        for (lines.items[keep_from..]) |line| {
            out.writer().print("{s}\n", .{line}) catch return;
        }

        writeJsonlAtomic(self.allocator, path, out.items()) catch {};
    }

    /// Read the PR links for `session_id` (one per line). Prefers the
    /// `.prlinks` sidecar; when it is missing (sessions-storage-missed-201
    /// -- a `.jsonl` copied elsewhere without its sidecar) falls back to
    /// the comma-joined `prLinks` field `appendSnapshot` stamps onto every
    /// summary record (a zcode extension bundling what the reference keeps
    /// as separate `prNumber`/`prRepository` fields). Returns a
    /// heap-allocated slice (possibly empty when neither source has any).
    /// Callers ALWAYS pair the return with `freeTags` to keep ownership
    /// uniform (same shape/free rule as readTags).
    pub fn readPrLinks(self: *Store, session_id: []const u8) ![][]u8 {
        const path = try self.prLinksPath(session_id);
        defer self.allocator.free(path);

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return self.prLinksFromJsonlFallback(session_id),
            else => return err,
        };
        defer self.allocator.free(bytes);

        var out = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (out.items) |item| self.allocator.free(item);
            out.deinit();
        }
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            try out.append(try self.allocator.dupe(u8, trimmed));
        }
        return out.toOwnedSlice();
    }

    /// sessions-storage-missed-201: split the last record's comma-joined
    /// `prLinks` field back into individual links. Returns an empty slice
    /// (never an error) when the session file is missing or has no
    /// `prLinks` field.
    fn prLinksFromJsonlFallback(self: *Store, session_id: []const u8) ![][]u8 {
        const session_path = self.sessionPath(session_id) catch return try self.allocator.alloc([]u8, 0);
        defer self.allocator.free(session_path);
        const joined = self.lastRecordField(session_path, "prLinks") orelse return try self.allocator.alloc([]u8, 0);
        defer self.allocator.free(joined);

        var out = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (out.items) |item| self.allocator.free(item);
            out.deinit();
        }
        var it = std.mem.splitScalar(u8, joined, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            try out.append(try self.allocator.dupe(u8, trimmed));
        }
        return out.toOwnedSlice();
    }

    /// Append a PR link to `session_id` (newline-delimited, deduped).
    /// Returns true when appended, false when the link was already present
    /// or empty. Mirrors addTag's read-dedup-rewrite shape.
    pub fn addPrLink(self: *Store, session_id: []const u8, url_raw: []const u8) !bool {
        const trimmed = std.mem.trim(u8, url_raw, " \t\r\n");
        if (trimmed.len == 0) return false;

        const existing = try self.readPrLinks(session_id);
        defer self.freeTags(existing);
        for (existing) |e| if (std.mem.eql(u8, e, trimmed)) return false;

        const path = try self.prLinksPath(session_id);
        defer self.allocator.free(path);

        var rendered = std_io.StringBuilder.init(self.allocator);
        defer rendered.deinit();
        for (existing) |e| {
            try rendered.appendSlice(e);
            try rendered.append('\n');
        }
        try rendered.appendSlice(trimmed);
        try rendered.append('\n');

        try paths.ensureDir(self.sessions_dir);
        try writeSidecarAtomic(self.allocator, path, rendered.items());
        return true;
    }

    /// Shared single-line sidecar write: trims, deletes the file when the
    /// trimmed value is empty, and replaces embedded line terminators with
    /// spaces so the persisted value never spans rows. Used by setBranch /
    /// setFirstPromptIfAbsent.
    fn writeSingleLineSidecar(self: *Store, path: []const u8, value: []const u8) !void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0) {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }

        var safe = std_io.StringBuilder.init(self.allocator);
        defer safe.deinit();
        for (trimmed) |ch| {
            if (ch == '\n' or ch == '\r') {
                try safe.append(' ');
            } else {
                try safe.append(ch);
            }
        }

        try paths.ensureDir(self.sessions_dir);
        try writeSidecarAtomic(self.allocator, path, safe.items());
    }

    /// Resolve the title to display for `session_id` with user-rename
    /// precedence (Phase 11 sessions-06): a user-set `.label` (via /rename)
    /// always wins; otherwise the AI-generated `.aititle`; otherwise the raw
    /// id. The returned slice is ALWAYS freshly allocated (even in the id
    /// fallback), so the caller frees it uniformly without tracking which
    /// branch produced it.
    pub fn currentTitle(self: *Store, session_id: []const u8) ![]u8 {
        if (try self.readLabel(session_id)) |label| return label;
        if (try self.readAiTitle(session_id)) |ai| return ai;
        return self.allocator.dupe(u8, session_id);
    }

    /// Result of a cleanup pass: how many session files were deleted
    /// and how many failed to delete (file system error, race, etc).
    /// Mirrors claude-code-main/src/utils/cleanup.ts CleanupResult.
    pub const CleanupResult = struct {
        deleted: usize = 0,
        errors: usize = 0,
        /// How many session directories the sweep actually opened: the
        /// legacy flat `sessions_dir` plus every per-project bucket that
        /// exists. Zero means the sweep found nowhere to look, which is
        /// the state the sweep silently sat in while live sessions were
        /// being written to `<zcode_home>/projects/<slug>/` and it only
        /// ever read `<zcode_home>/sessions/`.
        dirs_scanned: usize = 0,
        /// How many expired-by-mtime sessions the sweep deliberately left
        /// alone because a live process still holds them (or because
        /// liveness could not be established at all). Lets a caller tell
        /// "nothing was old enough" apart from "something was old enough and
        /// still in use", which are very different answers.
        spared_live: usize = 0,
    };

    /// Which sessions the retention sweep is forbidden to touch, and whether
    /// that list can be trusted.
    ///
    /// Eligibility below is decided from the transcript's mtime, which says
    /// how long ago a session was last WRITTEN -- not whether somebody still
    /// has it open. A session left open in another terminal whose last prompt
    /// predates the retention window is "expired" by mtime and very much
    /// alive in fact, and the sweep no longer just unlinks one transcript: it
    /// takes the ten sidecars and `deleteTree`s the session's entire
    /// checkpoint-bundle directory with it, which no amount of in-memory REPL
    /// history can reconstruct. So age is not allowed to stand in for
    /// liveness, and when liveness is unknown the sweep does nothing.
    const LiveGuard = struct {
        /// Ids a live process holds, owned by `session_registry`.
        live: session_registry.LiveSessions,
        /// Ids/prefixes this process itself is about to use (borrowed).
        mine: []const []const u8,

        fn protects(self: *const LiveGuard, id: []const u8) bool {
            // Fail CLOSED. Skipping one sweep costs the user a day of
            // retention; getting it wrong costs them every restore point of
            // a session they are still typing into. (A dead process's stale
            // or corrupt registry file does NOT reach this branch -- see
            // `LiveSessions.unknown` -- so one crashed session cannot make
            // retention permanently inert.)
            if (self.live.unknown) return true;
            if (self.live.holds(id)) return true;
            for (self.mine) |p| {
                if (p.len == 0) continue;
                if (std.mem.startsWith(u8, id, p)) return true;
            }
            return false;
        }
    };

    /// Ask the cross-session registry which sessions other live zcode
    /// processes are holding. Resolved from this Store's own `sessions_dir`
    /// (plus the `ZCODE_SESSIONS_DIR` override the registry writers honor) so
    /// the sweep reads the same registry those writers wrote, without
    /// re-deriving `$HOME`.
    /// Does a live zcode process hold `session_id` open (or can liveness not
    /// be established)? Erasure refuses such a session, as retention does.
    pub fn isSessionLive(self: *Store, session_id: []const u8) bool {
        const guard = self.liveSessionGuard();
        defer guard.live.deinit(self.allocator);
        if (guard.live.unknown) return true;
        return guard.live.holds(session_id);
    }

    fn liveSessionGuard(self: *Store) LiveGuard {
        const registry_dir = session_registry.registryDirFor(self.allocator, self.sessions_dir) catch {
            return .{ .live = .{ .unknown = true }, .mine = self.retention_protected_ids };
        };
        defer self.allocator.free(registry_dir);
        return .{
            .live = session_registry.liveSessionIdsIn(self.allocator, registry_dir),
            .mine = self.retention_protected_ids,
        };
    }

    /// The nested folder a spawned subagent's own transcript lives in, inside
    /// whichever bucket the parent session's transcript lives in. Named by
    /// the hooks contract (`agent_transcript_path` is "the subagent's own
    /// transcript stored in a nested `subagents/` folder"), so it is a
    /// constant rather than a literal spelled at each of the three places
    /// that need it: `ownedSessionPath`, the retention sweep, and the tests.
    pub const SUBAGENT_DIR_NAME = "subagents";

    /// Every `<id>.<suffix>` metadata file written next to a session's
    /// `.jsonl`. ONE list: the retention sweep has to delete all of them,
    /// and a suffix that is added to `sidecarPath`'s callers but forgotten
    /// here is a file that outlives its session forever. `.firstprompt`
    /// holds verbatim user prompt text and is written in plaintext even
    /// when per-record session encryption is on, so leaving it behind is
    /// cleartext PII that retention claimed to have removed.
    pub const SIDECAR_SUFFIXES = [_][]const u8{
        ".label",
        ".aititle",
        ".tags",
        ".branch",
        ".mode",
        ".color",
        ".firstprompt",
        ".prlinks",
        ".origin",
        ".parent",
    };

    /// Delete sessions older than `retention_days` based on the `.jsonl`
    /// mtime, together with every sidecar and checkpoint bundle belonging
    /// to them. Returns how many sessions were removed, how many were spared
    /// for being in use, how many failed, and how many directories were
    /// scanned. `retention_days = 0` disables cleanup (no-op) so the caller
    /// can wire this up unconditionally and let the user opt in via config.
    ///
    /// A session a live process holds is never eligible, however old its
    /// transcript is, and neither is one named in `retention_protected_ids`:
    /// see `LiveGuard`.
    ///
    /// Scans the SAME set of directories `listAllProjects` does: the
    /// legacy flat `sessions_dir` plus every `<zcode_home>/projects/<slug>/`
    /// bucket. It used to read only `sessions_dir`, which is not where a
    /// live session goes -- `sessionPath` prefers the per-project bucket
    /// whenever `active_cwd` is set, and production always sets it -- so on
    /// any install created after per-project sharding landed the sweep
    /// scanned an empty legacy directory and reported `deleted=0` forever
    /// while nothing was ever pruned.
    pub fn cleanupOldSessions(self: *Store, retention_days: u32) !CleanupResult {
        if (retention_days == 0) return .{};

        const days_ns: i128 = @as(i128, retention_days) * @as(i128, std.time.ns_per_s) * 24 * 60 * 60;
        const cutoff_ns: i128 = clock.nowNanos() - days_ns;

        var result: CleanupResult = .{};

        // One liveness snapshot for the whole sweep, taken before anything is
        // deleted. A process that registers AFTER the snapshot is not covered
        // by it -- a millisecond-wide window against someone resuming an
        // already-expired session at the exact moment this sweep runs.
        // Re-reading the registry per directory, or per candidate, would
        // narrow that window without closing it, and would turn a sweep over
        // N project buckets into N registry scans.
        const guard = self.liveSessionGuard();
        defer guard.live.deinit(self.allocator);

        // Legacy flat layout first: a session sitting there predates
        // sharding (or was written by a caller that never set `active_cwd`).
        try self.cleanupSessionDir(self.sessions_dir, cutoff_ns, &guard, &result);
        self.cleanupSubagentDir(self.sessions_dir, cutoff_ns, &guard, &result);

        const projects_root = try std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects" });
        defer self.allocator.free(projects_root);
        var dir = std.Io.Dir.cwd().openDir(rt.io, projects_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                var report: erase.Report = .{};
                erase.pruneGlobal(self.allocator, self, @intCast(@divTrunc(cutoff_ns, std.time.ns_per_s)), &report);
                result.errors += report.errors;
                return result;
            },
            else => return err,
        };
        defer dir.close(rt.io);

        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .directory) continue;
            const sub_dir = try std.fs.path.join(self.allocator, &.{ projects_root, entry.name });
            defer self.allocator.free(sub_dir);
            // One unreadable bucket must not abort the whole sweep.
            self.cleanupSessionDir(sub_dir, cutoff_ns, &guard, &result) catch {
                result.errors += 1;
            };
            self.cleanupSubagentDir(sub_dir, cutoff_ns, &guard, &result);
        }
        // Retention covers the global files too: prompt-history lines, the
        // cost log, spill files, share bundles and orphaned leftovers older
        // than the window.
        var report: erase.Report = .{};
        erase.pruneGlobal(self.allocator, self, @intCast(@divTrunc(cutoff_ns, std.time.ns_per_s)), &report);
        result.errors += report.errors;
        return result;
    }

    /// Sweep a bucket's nested `subagents/` folder with the same rules as the
    /// bucket itself.
    ///
    /// `cleanupSessionDir` skips every non-file entry, so a bucket's
    /// `subagents/` directory is invisible to it -- which would make a
    /// delegated run's transcript the one thing retention never removed. It
    /// is a plain extra directory to sweep, not a recursive walk: the layout
    /// is exactly one level deep by construction (`ownedSessionPath`).
    ///
    /// A missing folder is the common case and an unreadable one is counted,
    /// never fatal: the parent sweep has already deleted real transcripts by
    /// the time this runs.
    fn cleanupSubagentDir(self: *Store, bucket: []const u8, cutoff_ns: i128, guard: *const LiveGuard, result: *CleanupResult) void {
        const nested = std.fs.path.join(self.allocator, &.{ bucket, SUBAGENT_DIR_NAME }) catch {
            result.errors += 1;
            return;
        };
        defer self.allocator.free(nested);
        self.cleanupSessionDir(nested, cutoff_ns, guard, result) catch {
            result.errors += 1;
        };
    }

    /// Sweep one session directory. Collects the expired ids first and only
    /// then deletes, because unlinking entries out from under an open
    /// `iterate()` is exactly the shape that makes a readdir loop skip
    /// files -- and the sweep now unlinks up to eleven files per session,
    /// not one.
    fn cleanupSessionDir(self: *Store, dir_path: []const u8, cutoff_ns: i128, guard: *const LiveGuard, result: *CleanupResult) !void {
        var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        result.dirs_scanned += 1;

        var expired = std.array_list.Managed([]u8).init(self.allocator);
        defer {
            for (expired.items) |id| self.allocator.free(id);
            expired.deinit();
        }

        {
            defer dir.close(rt.io);
            var it = dir.iterate();
            while (try it.next(rt.io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;

                // The id is a readdir filename -- attacker-influenceable
                // input -- and it is about to be joined into a path that
                // `deleteSessionArtifacts` hands to `deleteTree`.
                // `std.fs.path.join` does not normalise and `deleteTree` has
                // no `..` guard, so a file literally named `...jsonl` yields
                // the id ".." and would have the sweep recursively delete
                // `<zcode_home>/checkpoints/..`, i.e. all of `<zcode_home>`.
                // `validateSessionId` is the repo's existing guard for
                // exactly this (it rejects a leading '.' and anything outside
                // [A-Za-z0-9._:-]); fail CLOSED here, before the name can
                // reach any destructive call.
                const id = entry.name[0 .. entry.name.len - ".jsonl".len];
                validateSessionId(id) catch continue;

                const file_path = try std.fs.path.join(self.allocator, &.{ dir_path, entry.name });
                defer self.allocator.free(file_path);

                const stat = std.Io.Dir.cwd().statFile(rt.io, file_path, .{}) catch {
                    result.errors += 1;
                    continue;
                };
                if (stat.mtime.toNanoseconds() >= cutoff_ns) continue;

                // Old enough is not the same as unused. `LiveGuard` is the
                // only thing between a session another terminal still has
                // open and the loss of its whole checkpoint tree.
                if (guard.protects(id)) {
                    result.spared_live += 1;
                    continue;
                }

                try expired.append(try self.allocator.dupe(u8, id));
            }
        }

        for (expired.items) |id| {
            const jsonl_name = try std.fmt.allocPrint(self.allocator, "{s}.jsonl", .{id});
            defer self.allocator.free(jsonl_name);
            const jsonl_path = try std.fs.path.join(self.allocator, &.{ dir_path, jsonl_name });
            defer self.allocator.free(jsonl_path);

            std.Io.Dir.cwd().deleteFile(rt.io, jsonl_path) catch {
                result.errors += 1;
                continue;
            };
            result.deleted += 1;
            // Sidecars and bundles are secondary: a failure to remove one
            // is counted but does not un-delete the transcript.
            self.deleteSessionArtifacts(dir_path, id, result);
        }
    }

    /// Remove every non-transcript artifact belonging to `session_id`: the
    /// `SIDECAR_SUFFIXES` files next to its `.jsonl` in `dir_path`, and the
    /// checkpoint-bundle directory `<zcode_home>/checkpoints/<id>/` that
    /// `session/bundles.zig` writes into. Best-effort per file: a missing
    /// one is the normal case (most sessions have two or three sidecars),
    /// anything else bumps `result.errors`.
    ///
    /// The paths are built from `dir_path` rather than through
    /// `sidecarPath`, because that resolver runs `sessionPath`, which
    /// prefers the CURRENT project bucket -- for a session being pruned out
    /// of some other project's bucket it would resolve to the wrong
    /// directory (and, since the `.jsonl` is already gone, to a
    /// not-yet-existing path).
    fn deleteSessionArtifacts(self: *Store, dir_path: []const u8, session_id: []const u8, result: *CleanupResult) void {
        // Second, independent check of the same invariant the caller already
        // enforces. This function joins `session_id` into a path it then
        // `deleteTree`s, so it must not rely on its caller having validated:
        // a future caller that forgets would otherwise get a path-traversal
        // primitive for free.
        validateSessionId(session_id) catch {
            result.errors += 1;
            return;
        };

        for (SIDECAR_SUFFIXES) |suffix| {
            const name = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ session_id, suffix }) catch {
                result.errors += 1;
                continue;
            };
            defer self.allocator.free(name);
            const path = std.fs.path.join(self.allocator, &.{ dir_path, name }) catch {
                result.errors += 1;
                continue;
            };
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => result.errors += 1,
            };
        }

        // `session/bundles.zig` roots checkpoints at
        // `dirname(sessions_dir)/checkpoints/<session_id>`, which is
        // `self.zcode_home` by construction (see `Store.init`). The bundle
        // JSON embeds the full transcript, so a surviving bundle keeps the
        // whole conversation that retention was asked to delete.
        const checkpoints = std.fs.path.join(self.allocator, &.{ self.zcode_home, "checkpoints", session_id }) catch {
            result.errors += 1;
            return;
        };
        defer self.allocator.free(checkpoints);
        // `deleteTree` already treats a missing path as success, so every
        // error it can return is a real one.
        std.Io.Dir.cwd().deleteTree(rt.io, checkpoints) catch {
            result.errors += 1;
        };

        // The rest of the per-session inventory (see `session/erase.zig`):
        // large tool output and spill files, the session-memory notes, and
        // the cost sidecar. Each is a full copy of conversation content or
        // keyed by the session, so retention takes them with the transcript.
        var report: erase.Report = .{};
        erase.erasePerSessionDirsFor(self, session_id, &report);
        result.errors += report.errors;
    }

    fn appendRecordLine(self: *Store, file: std.Io.File, session_id: []const u8, seq: u64, record_json: []const u8) !void {
        // Escape U+2028/U+2029 so a prompt or tool output that
        // contains those Unicode line terminators doesn't break
        // external tools that split the .jsonl file by ECMA-262
        // line-terminator semantics. parse_helpers.ndjsonSafeEscape
        // short-circuits to a simple dupe when there's nothing to
        // replace so the common case still pays one copy.
        const safe = try parse_helpers.ndjsonSafeEscape(self.allocator, record_json);
        defer self.allocator.free(safe);

        // sessions-memory-07: ONE write per record, newline included.
        //
        // The record and its newline used to be two separate
        // `writeStreamingAll` calls. The file is opened O_APPEND precisely so
        // two zcode processes on the same session cannot interleave (see
        // `openAppendFile`), but that is a per-write() guarantee, not a
        // per-pair one -- so a second writer could land a whole record between
        // a record and its newline, merging two lines into one that `load()`
        // then discards as unparseable, losing BOTH turns. A crash between the
        // two writes left the same torn tail, which `lastRecordField` (whose
        // tail walk assumes "the file always ends with '\n'") then computed the
        // `parentUuid` chain from.
        if (self.keyring) |kr| {
            // Encrypt the record, not the newline: the newline is the record
            // SEPARATOR that `load()` splits on and must stay cleartext. The
            // record is bound to this session and to its position, so it
            // cannot be spliced into another transcript or reordered.
            const encrypted = try at_rest.sealRecord(self.allocator, kr, safe, session_id, seq);
            defer self.allocator.free(encrypted);
            const enc_line = try std.mem.concat(self.allocator, u8, &.{ encrypted, "\n" });
            defer self.allocator.free(enc_line);
            try file.writeStreamingAll(rt.io, enc_line);
            return;
        }

        const line = try std.mem.concat(self.allocator, u8, &.{ safe, "\n" });
        defer self.allocator.free(line);
        try file.writeStreamingAll(rt.io, line);
    }

    /// Public so `session/transcript.zig` validates an externally-named
    /// transcript through the same decoder `load` reads one with, rather than
    /// growing a second idea of what a record line is.
    pub fn decodeRecordLine(self: *Store, line: []const u8) ![]u8 {
        return (try self.decodeLine(line, null)).bytes;
    }

    /// One transcript line, decoded, with what the envelope said about it.
    const DecodedLine = struct {
        /// The record JSON (a copy of `line` when it was not encrypted).
        bytes: []u8,
        sealed: bool = false,
        bound: bool = false,
        seq: u64 = 0,
        /// False when a bound record names a session other than the
        /// expected one. Always true when no session was expected.
        sid_ok: bool = true,
    };

    /// Decode `line`. A non-JSON line (a torn write) and a plaintext record
    /// come back as copies; an encrypted record is opened with the keyring,
    /// and, when `expect_sid` is given, checked against it.
    fn decodeLine(self: *Store, line: []const u8, expect_sid: ?[]const u8) !DecodedLine {
        // Plaintext records never mention the envelope type, so most of them
        // skip the extra parse entirely.
        if (!at_rest.looksSealedLine(line)) return .{ .bytes = try self.allocator.dupe(u8, line) };

        var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch {
            // A torn encrypted line: returned as-is, so the caller's JSON
            // parse rejects it exactly as it rejects any other torn line.
            return .{ .bytes = try self.allocator.dupe(u8, line) };
        };
        defer parsed.deinit();
        if (parsed.value != .object) return .{ .bytes = try self.allocator.dupe(u8, line) };
        const obj = parsed.value.object;
        const kind = getString(obj, "type") orelse return .{ .bytes = try self.allocator.dupe(u8, line) };
        if (!std.mem.eql(u8, kind, encrypted_record_type)) return .{ .bytes = try self.allocator.dupe(u8, line) };

        const opened = at_rest.openRecord(self.allocator, self.keyring, obj) catch |err| {
            if (err == error.SessionKeyUnknown) {
                if (getString(obj, "kid")) |kid| {
                    if (kid.len == 16) {
                        @memcpy(&self.last_unknown_kid, kid);
                        self.last_unknown_kid_set = true;
                    }
                }
            }
            return err;
        };
        const sid_ok = if (expect_sid) |want| (!opened.bound or std.mem.eql(u8, opened.sid, want)) else true;
        return .{ .bytes = opened.plaintext, .sealed = true, .bound = opened.bound, .seq = opened.seq, .sid_ok = sid_ok };
    }

    /// The position the next record appended to `path` takes: one past the
    /// last bound record already there, or 0. Reads backwards from the end
    /// in 64 KiB steps, looking only at each line's start (the envelope's
    /// clear fields), so a normal append costs one small read. Plaintext
    /// stores do not bind records and skip this entirely.
    fn nextRecordSeq(self: *Store, path: []const u8) u64 {
        if (self.keyring == null) return 0;
        return if (lastBoundSeq(self.allocator, path)) |s| s + 1 else 0;
    }

    /// Read the `uuid` of the LAST record already on disk at `path`
    /// (sessions-storage-01 `parentUuid` chaining). Best-effort thin
    /// wrapper over `lastRecordField`.
    fn lastRecordUuid(self: *Store, path: []const u8) ?[]u8 {
        return self.lastRecordField(path, "uuid");
    }

    /// Read a top-level string `field` off the LAST record already on disk
    /// at `path` (sessions-storage-01 `parentUuid` chaining;
    /// sessions-storage-missed-201's `readBranch`/`readFirstPrompt`
    /// sidecar-free fallback -- mirrors the reference's own
    /// `extractFieldFromLastEntryStrict` JSONL-native metadata extraction
    /// rather than a side file). Reads only the tail of the file (64 KiB,
    /// mirroring `core/logger.reseedPrevHashFromFile`'s tail-read idiom) so
    /// this stays cheap even on a very large session. Returns null when the
    /// file doesn't exist, is empty, the last line is corrupt/unparseable/
    /// larger than the tail window, or lacks that field -- every caller
    /// treats a miss as "no such record", not an error. Best-effort by
    /// design: no error is ever propagated to the caller.
    fn lastRecordField(self: *Store, path: []const u8, field: []const u8) ?[]u8 {
        const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return null;
        defer file.close(rt.io);

        const end_pos = file.length(rt.io) catch return null;
        if (end_pos == 0) return null;

        const tail_cap: u64 = 64 * 1024;
        const tail_len: u64 = @min(end_pos, tail_cap);
        const tail_start = end_pos - tail_len;

        const buf = self.allocator.alloc(u8, @intCast(tail_len)) catch return null;
        defer self.allocator.free(buf);
        const read_len = file.readPositionalAll(rt.io, buf, tail_start) catch return null;
        if (read_len == 0) return null;
        const tail = buf[0..read_len];

        // The file always ends with '\n' (every append writes one), so walk
        // back past trailing newlines, then back to the start of that line.
        var end: usize = tail.len;
        while (end > 0 and tail[end - 1] == '\n') : (end -= 1) {}
        if (end == 0) return null;
        var start: usize = end;
        while (start > 0 and tail[start - 1] != '\n') : (start -= 1) {}
        const last_line = tail[start..end];
        if (last_line.len == 0) return null;
        // A last "line" spanning the entire tail window with no newline
        // before it, when the file is bigger than the window, means a
        // single record wider than 64 KiB precedes it -- we can't safely
        // tell where it starts. Skip rather than guess.
        if (start == 0 and tail_start > 0) return null;

        const decoded = self.decodeRecordLine(last_line) catch return null;
        defer self.allocator.free(decoded);

        var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, decoded, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const found = getString(parsed.value.object, field) orelse return null;
        if (found.len == 0) return null;
        return self.allocator.dupe(u8, found) catch null;
    }

    /// Scan `path` from the START for the first "user"-typed turn record's
    /// `message.content` (sessions-storage-missed-201: mirrors the
    /// reference's `extractFirstPromptFromEntries` -- the very first user
    /// message already IS the session's "first prompt", no separate write
    /// needed). Reads at most `first_prompt_scan_cap` bytes so a very large
    /// session cannot make this scan expensive; returns null on any error,
    /// a missing file, or no user turn found in that scanned prefix.
    /// Best-effort: never propagates an error.
    fn firstUserTurnContent(self: *Store, path: []const u8) ?[]u8 {
        const first_prompt_scan_cap: usize = 256 * 1024;
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(first_prompt_scan_cap)) catch return null;
        defer self.allocator.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const decoded = self.decodeRecordLine(line) catch continue;
            defer self.allocator.free(decoded);

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, decoded, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const kind = getString(obj, "type") orelse continue;
            if (!(std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "turn"))) continue;
            if (getString(obj, "subtype") != null) continue; // a structural marker, not a turn
            // Legacy `{"type":"turn","role":"user",...}` shape.
            if (std.mem.eql(u8, kind, "turn")) {
                const role = getString(obj, "role") orelse continue;
                if (!std.mem.eql(u8, role, "user")) continue;
                const content = getString(obj, "content") orelse continue;
                if (content.len == 0) continue;
                return self.allocator.dupe(u8, content) catch null;
            }
            // sessions-storage-01-shaped `{"type":"user","message":{"role":...}}`.
            const message_obj = switch (obj.get("message") orelse continue) {
                .object => |m| m,
                else => continue,
            };
            const role = getString(message_obj, "role") orelse continue;
            if (!std.mem.eql(u8, role, "user")) continue;
            const content = getString(message_obj, "content") orelse continue;
            if (content.len == 0) continue;
            return self.allocator.dupe(u8, content) catch null;
        }
        return null;
    }

    pub const TurnCounts = struct {
        total: usize = 0,
        user: usize = 0,
        assistant: usize = 0,
        bytes: u64 = 0,
    };

    /// Coarse turn counts for `session_id`, derived by scanning the
    /// jsonl file for the `"type":"turn"` / `"role":"..."` markers.
    /// Used by stats_report for /stats and /insights. Keeps file
    /// access inside the Store so callers never read the raw jsonl.
    pub fn countTurns(self: *Store, session_id: []const u8) !TurnCounts {
        const path = try self.sessionPath(session_id);
        defer self.allocator.free(path);

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return TurnCounts{},
            else => return err,
        };
        defer self.allocator.free(bytes);

        var counts = TurnCounts{ .bytes = bytes.len };
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            const raw_trimmed = std.mem.trim(u8, line, " \t\r");
            if (raw_trimmed.len == 0) continue;
            // An encrypted session's records say nothing until they are
            // decrypted: without this every one of them counted as zero
            // turns, and the /resume picker said "0 messages" for a session
            // with a whole conversation in it.
            var decoded: ?[]u8 = null;
            defer if (decoded) |d| self.allocator.free(d);
            if (self.keyring != null and at_rest.looksSealedLine(raw_trimmed)) {
                decoded = self.decodeRecordLine(raw_trimmed) catch null;
            }
            const trimmed = decoded orelse raw_trimmed;

            // sessions-storage-01: a fresh session writes `"type":"user"` /
            // `"type":"assistant"` turn records instead of the legacy
            // `"type":"turn","role":"..."` shape. Recognize both so /stats
            // and /insights don't undercount sessions written post-migration.
            // (Encrypted lines match neither substring and are silently
            // undercounted here, same pre-existing limitation as before --
            // this heuristic never decrypts.)
            const legacy_turn = std.mem.indexOf(u8, trimmed, "\"type\":\"turn\"") != null;
            const new_user = std.mem.indexOf(u8, trimmed, "\"type\":\"user\"") != null;
            const new_assistant = std.mem.indexOf(u8, trimmed, "\"type\":\"assistant\"") != null;
            if (!legacy_turn and !new_user and !new_assistant) continue;

            counts.total += 1;
            if (new_user) {
                counts.user += 1;
            } else if (new_assistant) {
                counts.assistant += 1;
            } else if (std.mem.indexOf(u8, trimmed, "\"role\":\"user\"") != null) {
                counts.user += 1;
            } else if (std.mem.indexOf(u8, trimmed, "\"role\":\"assistant\"") != null) {
                counts.assistant += 1;
            }
        }
        return counts;
    }

    /// Resolve `session_id` to its `.jsonl` path, transparently handling
    /// both the pre-migration flat layout AND the sessions-storage-02
    /// per-project layout: (1) `<zcode_home>/projects/<slug(active_cwd)>/`
    /// when a session already lives there, (2) the legacy flat
    /// `sessions_dir`, (3) a scan across every OTHER project bucket
    /// (sessions-storage-04 cross-directory resume: the session may have
    /// been started from a different cwd than the one we're running from
    /// now). When none of those find it, this is a brand-new session: it
    /// lands in the project bucket when `active_cwd` is known, else the
    /// legacy flat dir -- so every caller that never sets `active_cwd`
    /// keeps writing exactly where it always did.
    pub fn sessionPath(self: *Store, session_id: []const u8) ![]u8 {
        try validateSessionId(session_id);

        // An id adopted from a transcript PATH resolves to that path and
        // nowhere else -- the file the caller named is the session (see
        // `external_paths`), so neither the project bucket nor the
        // cross-project scan below may win over it.
        if (self.external_paths.get(session_id)) |p| return self.allocator.dupe(u8, p);

        return self.ownedSessionPath(session_id);
    }

    /// Where `session_id`'s `.jsonl` lives (or would live) in THIS STORE's own
    /// directories, ignoring any adopted external path.
    ///
    /// This is `sessionPath`'s body; the split exists so the store's own
    /// metadata can be addressed independently of where the conversation is
    /// being read from. `sidecarPath` is the caller that needs it: an adopted
    /// transcript's `.origin`/`.label`/`.tags`/... belong in zcode's bucket,
    /// not scattered next to a file in the user's tree (see
    /// `external_paths`).
    fn ownedSessionPath(self: *Store, session_id: []const u8) ![]u8 {
        const filename = try std.fmt.allocPrint(self.allocator, "{s}.jsonl", .{session_id});
        defer self.allocator.free(filename);

        // A subagent's transcript has exactly one home and is never searched
        // for: it is written by the run that just minted the id, so none of
        // the "where might this already be?" fallbacks below apply -- and
        // letting them apply would resolve the nested path to the bucket's
        // flat one, which is the layout this exists to keep it out of. See
        // `subagent_sessions`.
        if (self.isSubagentSession(session_id)) {
            if (self.active_cwd.len > 0) {
                const project_dir = try self.projectDirForCwd(self.active_cwd);
                defer self.allocator.free(project_dir);
                return std.fs.path.join(self.allocator, &.{ project_dir, SUBAGENT_DIR_NAME, filename });
            }
            return std.fs.path.join(self.allocator, &.{ self.sessions_dir, SUBAGENT_DIR_NAME, filename });
        }

        var project_candidate: ?[]u8 = null;
        errdefer if (project_candidate) |p| self.allocator.free(p);
        if (self.active_cwd.len > 0) {
            const project_dir = try self.projectDirForCwd(self.active_cwd);
            defer self.allocator.free(project_dir);
            const candidate = try std.fs.path.join(self.allocator, &.{ project_dir, filename });
            if (fileExists(candidate)) return candidate;
            project_candidate = candidate;
        }

        const legacy = try std.fs.path.join(self.allocator, &.{ self.sessions_dir, filename });
        errdefer self.allocator.free(legacy);
        if (fileExists(legacy)) {
            if (project_candidate) |p| self.allocator.free(p);
            return legacy;
        }

        if (self.findInAnyProject(filename)) |found| {
            self.allocator.free(legacy);
            if (project_candidate) |p| self.allocator.free(p);
            return found;
        }

        if (project_candidate) |p| {
            self.allocator.free(legacy);
            return p;
        }
        return legacy;
    }

    /// `<zcode_home>/projects/<slug(cwd)>` (sessions-storage-02), resolving
    /// `cwd` to its git worktree's shared main-repo root first
    /// (sessions-storage-missed-202) so every worktree of one repo lands in
    /// the same bucket. Does not create the directory -- callers that are
    /// about to write into it call `paths.ensureDir` on the result (or its
    /// dirname) themselves.
    /// The project bucket `cwd`'s sessions are recorded in. Caller owns it.
    pub fn projectDirFor(self: *Store, cwd: []const u8) ![]u8 {
        return self.projectDirForCwd(cwd);
    }

    fn projectDirForCwd(self: *Store, cwd: []const u8) ![]u8 {
        // `CLAUDE_CODE_PROJECT_DIR_NAME` names this directory outright, so
        // neither the path-derived slug nor the worktree-root resolution that
        // feeds it is consulted: the whole point of the variable is that the
        // launcher, not the checkout's location, decides where the run is
        // recorded. See `paths.projectDirNameOverride`.
        if (paths.projectDirNameOverride()) |name| {
            return std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects", name });
        }

        const resolved = self.resolveWorktreeRoot(cwd);
        defer if (resolved) |r| self.allocator.free(r);
        const effective = resolved orelse cwd;

        const slug = try paths.projectSlug(self.allocator, effective);
        defer self.allocator.free(slug);
        return std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects", slug });
    }

    /// OPS-14: the bucket a NON-ASCII project used before `paths.projectSlug`
    /// started hashing the raw path, when that differs from today's bucket;
    /// null otherwise (ASCII paths never moved, and an explicit
    /// `CLAUDE_CODE_PROJECT_DIR_NAME` has no legacy form). Caller owns it.
    fn legacyProjectDirForCwd(self: *Store, cwd: []const u8) !?[]u8 {
        if (paths.projectDirNameOverride() != null) return null;
        const resolved = self.resolveWorktreeRoot(cwd);
        defer if (resolved) |r| self.allocator.free(r);
        const effective = resolved orelse cwd;
        const slug = try paths.projectSlug(self.allocator, effective);
        defer self.allocator.free(slug);
        const legacy = try paths.legacyProjectSlug(self.allocator, effective);
        defer self.allocator.free(legacy);
        if (std.mem.eql(u8, slug, legacy)) return null;
        return try std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects", legacy });
    }

    /// OPS-14: fold the sessions of THIS project that an older build wrote to
    /// the shared legacy bucket into `entries` (which this takes ownership
    /// of). The legacy bucket may also hold another project's sessions --
    /// that collision is the bug -- so an entry is accepted only when its
    /// recorded working directory (`.origin`) maps to `project_dir`. One with
    /// no recorded origin cannot be attributed and is left out.
    fn withLegacyBucketEntries(self: *Store, project_dir: []const u8, entries: []SessionEntry) ![]SessionEntry {
        const legacy_dir = (self.legacyProjectDirForCwd(self.active_cwd) catch null) orelse return entries;
        defer self.allocator.free(legacy_dir);
        const legacy_entries = self.listDir(legacy_dir) catch return entries;
        defer self.allocator.free(legacy_entries);

        var out = std.array_list.Managed(SessionEntry).init(self.allocator);
        defer out.deinit();
        errdefer for (out.items) |e| self.freeEntry(e);
        out.appendSlice(entries) catch {
            self.freeSessionEntries(legacy_entries[0..legacy_entries.len]);
            return entries;
        };
        self.allocator.free(entries);
        for (legacy_entries) |entry| {
            const keep = blk: {
                const origin = entry.origin_cwd orelse break :blk false;
                for (out.items) |existing| {
                    if (std.mem.eql(u8, existing.id, entry.id)) break :blk false;
                }
                if (std.mem.eql(u8, origin, self.active_cwd)) break :blk true;
                const origin_dir = self.projectDirForCwd(origin) catch break :blk false;
                defer self.allocator.free(origin_dir);
                break :blk std.mem.eql(u8, origin_dir, project_dir);
            };
            if (keep) {
                out.append(entry) catch {
                    self.freeEntry(entry);
                    continue;
                };
            } else {
                self.freeEntry(entry);
            }
        }
        std.mem.sort(SessionEntry, out.items, {}, lessRecentFirst);
        return out.toOwnedSlice();
    }

    fn freeEntry(self: *Store, entry: SessionEntry) void {
        self.allocator.free(entry.id);
        if (entry.label) |label| self.allocator.free(label);
        if (entry.origin_cwd) |origin| self.allocator.free(origin);
        if (entry.tags.len > 0) self.freeTags(entry.tags);
    }

    /// sessions-storage-missed-202: resolve `cwd` to its git worktree's
    /// shared main-repo root via `.git`'s `commondir` pointer, so a worktree
    /// checkout and its main checkout share one project bucket instead of
    /// being sharded by literal path. Returns null for a non-repo cwd, a
    /// main checkout (no `commondir` redirect), or any resolution failure --
    /// callers fall back to the literal `cwd`, which is exactly the
    /// pre-this-gap behavior. Caller owns a non-null result.
    fn resolveWorktreeRoot(self: *Store, cwd: []const u8) ?[]u8 {
        const git_dir = git_fs.resolveGitDir(self.allocator, cwd) orelse return null;
        defer self.allocator.free(git_dir);
        const common_dir = git_fs.getCommonDir(self.allocator, git_dir) orelse return null;
        defer self.allocator.free(common_dir);
        // commondir points at the shared `.git`; its parent is the shared
        // repo's working-tree root.
        const root = std.fs.path.dirname(common_dir) orelse return null;
        return self.allocator.dupe(u8, root) catch null;
    }

    /// Scan every `<zcode_home>/projects/<slug>/` bucket for `filename`
    /// (sessions-storage-04 cross-directory resume: the id may belong to a
    /// DIFFERENT project than the one `active_cwd` resolves to). Best-effort:
    /// any error reading `projects/` itself, or a given bucket, is treated
    /// as "not found there" rather than propagated. Caller owns a non-null
    /// result.
    ///
    /// The scan resolves the id only when EXACTLY ONE bucket holds a
    /// transcript with messages for it. sessions, "Resume by session ID or
    /// name": "The cross-project search resolves the ID only when exactly one
    /// other project holds a transcript with messages for it, so a
    /// hand-copied duplicate makes Claude Code report not-found rather than
    /// resume an arbitrary copy." Returning the first hit instead is how one
    /// checkout's history silently crosses into another: two buckets holding
    /// the same id hold two DIFFERENT conversations, and picking whichever
    /// the directory iterator yielded first answers the prompt from a
    /// conversation the caller never named. Ambiguity therefore returns null,
    /// which leaves the resolver on its "this id is not here" path and the
    /// resume refused.
    ///
    /// "With messages" is the qualifier that decides what counts as a holder:
    /// an empty or metadata-only `<id>.jsonl` -- a bucket that happens to
    /// carry the name without the conversation -- is not one, so it neither
    /// resolves on its own nor masks the single bucket that does hold the
    /// conversation.
    fn findInAnyProject(self: *Store, filename: []const u8) ?[]u8 {
        const projects_root = std.fs.path.join(self.allocator, &.{ self.zcode_home, "projects" }) catch return null;
        defer self.allocator.free(projects_root);

        var dir = std.Io.Dir.cwd().openDir(rt.io, projects_root, .{ .iterate = true }) catch return null;
        defer dir.close(rt.io);

        var holder: ?[]u8 = null;
        var holders: usize = 0;

        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const candidate = std.fs.path.join(self.allocator, &.{ projects_root, entry.name, filename }) catch continue;
            if (!fileExists(candidate) or !self.transcriptHoldsMessages(candidate)) {
                self.allocator.free(candidate);
                continue;
            }
            holders += 1;
            if (holder == null) {
                holder = candidate;
            } else {
                self.allocator.free(candidate);
            }
        }

        if (holders == 1) return holder;
        if (holder) |p| self.allocator.free(p);
        return null;
    }

    /// Does the transcript at `path` hold at least one replayable
    /// conversation row?
    ///
    /// This is the "with messages" test `findInAnyProject` counts holders
    /// with, and it recognises a row exactly as `load` replays one -- the
    /// legacy `{"type":"turn","role":…,"content":…}` shape, and the
    /// sessions-storage-01 `{"type":"user"|"assistant"|"system","message":
    /// {"content":…}}` shape flattened through `flattenMessageContent`, so a
    /// file of nothing but thinking blocks or `compact_boundary` markers is
    /// not a holder either. Lines are decoded through `decodeRecordLine`, so
    /// an encrypted transcript reads the same way `load` reads one.
    ///
    /// It reads a bounded PREFIX, never the file: the first replayable row is
    /// the whole answer and in a real transcript it is line 1, while the
    /// callers that reach this sit on a hot path. See `holder_scan_cap`.
    ///
    /// Best-effort by design, and it fails toward "not a holder": a row that
    /// cannot be decoded or parsed is skipped rather than counted, so an
    /// unreadable file never resolves an id. That direction is the safe one
    /// -- it ends in the resume being refused, not in a wrong conversation
    /// being answered from. A holder row that sits beyond `holder_scan_cap`
    /// is the same kind of miss, for the same reason.
    fn transcriptHoldsMessages(self: *Store, path: []const u8) bool {
        const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return false;
        defer file.close(rt.io);
        const file_len = file.length(rt.io) catch return false;
        if (file_len == 0) return false;

        // The budget for this file: all of it, or the cap, whichever is less.
        const budget: usize = @intCast(@min(file_len, @as(u64, holder_scan_cap)));
        const budget_is_whole_file = file_len <= @as(u64, holder_scan_cap);

        // Grow the window rather than opening with the whole budget: line 1
        // is a conversation row in every transcript a real run wrote, so the
        // common case reads one small chunk and stops there.
        var window: usize = @min(@as(usize, 64 * 1024), budget);
        while (true) {
            const buf = self.allocator.alloc(u8, window) catch return false;
            defer self.allocator.free(buf);

            const read_len = file.readPositionalAll(rt.io, buf, 0) catch return false;
            if (read_len == 0) return false;
            const prefix = buf[0..read_len];

            // The tail of a window that stops short of the file's end is half
            // a record, so only whole lines are scanned. When the window IS
            // the whole file, a last line with no trailing newline counts.
            const reached_eof = budget_is_whole_file and read_len >= budget;
            const scan = if (reached_eof)
                prefix
            else
                prefix[0 .. std.mem.lastIndexOfScalar(u8, prefix, '\n') orelse 0];

            if (self.prefixHoldsMessage(scan)) return true;
            if (read_len < window or window >= budget) return false;
            window = @min(window * 4, budget);
        }
    }

    /// How much of a candidate transcript `transcriptHoldsMessages` may read.
    ///
    /// The scan only ever needs the FIRST replayable row, which in a real
    /// transcript is line 1, so reading the whole file is waste paid on a hot
    /// path: `findInAnyProject` runs from `ownedSessionPath`, which both
    /// `sessionPath` (every `appendTurn` / `appendSnapshot` / `load` /
    /// `countTurns`) and `sidecarPath` (`readLabel` / `readMode` /
    /// `readTags` / `setOriginIfAbsent` / ...) reach -- so a session resumed
    /// cross-project, the exact case this scan exists for, re-resolves the
    /// same id several times per turn. A whole-file read would re-slurp, and
    /// transiently re-allocate, a multi-megabyte transcript on each of them.
    /// Before the search looked inside candidates at all this probe was an
    /// `access()`; bounding the read keeps it about that cheap, the way
    /// `firstUserTurnContent` bounds its prefix scan and `lastRecordField`
    /// its tail read.
    ///
    /// It is a SCAN budget, deliberately unrelated to `max_session_bytes`: a
    /// transcript past the store's size cap must still RESOLVE -- its
    /// sidecars are addressed through the same path, and whether the
    /// conversation then loads is `load`'s business -- so the scan truncates
    /// its window instead of failing on a big file.
    const holder_scan_cap: usize = 1024 * 1024;

    /// The row test `transcriptHoldsMessages` applies to each whole line of
    /// the prefix it read.
    fn prefixHoldsMessage(self: *Store, bytes: []const u8) bool {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;

            const decoded = self.decodeRecordLine(line) catch continue;
            defer self.allocator.free(decoded);

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, decoded, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const kind = getString(obj, "type") orelse continue;

            if (std.mem.eql(u8, kind, "turn")) {
                if (getString(obj, "role") == null) continue;
                const content = getString(obj, "content") orelse continue;
                if (content.len == 0) continue;
                return true;
            }

            if (!(std.mem.eql(u8, kind, "user") or
                std.mem.eql(u8, kind, "assistant") or
                std.mem.eql(u8, kind, "system"))) continue;
            // A `subtype`-bearing row is a structural marker
            // (`compact_boundary`), not a turn.
            if (getString(obj, "subtype") != null) continue;

            const message = obj.get("message") orelse continue;
            if (message != .object) continue;
            const content = message.object.get("content") orelse continue;
            const flat = (flattenMessageContent(self.allocator, content) catch continue) orelse continue;
            self.allocator.free(flat);
            return true;
        }
        return false;
    }

    /// Remove the turn record whose `uuid` matches `turn_uuid` from the
    /// session JSONL, rewriting the file atomically (temp + rename) so a
    /// crash mid-rewrite cannot leave a torn file (sessions-08). Only
    /// `"type":"turn"` records are candidates; snapshot / metadata
    /// records and any non-turn lines are always preserved. Returns the
    /// number of turn records removed (0 when no turn carried that uuid).
    ///
    /// This is the orphan-cleanup primitive a code-restoring rewind
    /// (sessions-01) uses to drop the now-orphaned turns from the
    /// append-only log so the next resume does not replay them.
    ///
    /// Encrypted records are decoded to inspect their uuid, then the
    /// surviving records are re-encoded (and re-encrypted under the same
    /// key) through the normal append path -- the file stays in the same
    /// on-disk format it started in.
    ///
    /// Concurrency: like the sidecar writers, this assumes a single
    /// writer per session. Two zcode processes rewriting one session
    /// file concurrently is already unsupported.
    pub fn removeTurnByUuid(self: *Store, session_id: []const u8, turn_uuid: []const u8) !usize {
        if (turn_uuid.len == 0) return 0;

        const path = try self.sessionPath(session_id);
        defer self.allocator.free(path);

        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer self.allocator.free(bytes);

        // Re-encode the survivors into a fresh buffer, line by line. We
        // keep the decoded plaintext of each non-removed record and feed
        // it back through the same escape + (optional) encrypt path the
        // append uses, so the rewritten file is byte-for-byte a valid
        // store file in the same format.
        var rewritten = std_io.StringBuilder.init(self.allocator);
        defer rewritten.deinit();

        var removed: usize = 0;
        // Survivors are renumbered from 0 as they are re-sealed, so dropping
        // a record from the middle does not read back as a gap.
        var seq: u64 = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;

            const decoded = self.decodeRecordLine(line) catch {
                // Corrupt line: preserve it verbatim rather than dropping
                // data we cannot interpret. It round-trips unchanged.
                try self.appendRecordPlaintext(&rewritten, line, true, session_id, 0);
                continue;
            };
            defer self.allocator.free(decoded);

            // Decide whether this decoded record is the turn to drop.
            if (self.recordMatchesTurnUuid(decoded, turn_uuid)) {
                removed += 1;
                continue;
            }

            try self.appendRecordPlaintext(&rewritten, decoded, false, session_id, seq);
            seq += 1;
        }

        if (removed == 0) return 0;

        try writeJsonlAtomic(self.allocator, path, rewritten.items());
        return removed;
    }

    /// True when `decoded` is a `"type":"turn"` record whose `uuid`
    /// field equals `turn_uuid`. Parse failures / non-objects / non-turn
    /// records are never a match (so they survive the rewrite).
    fn recordMatchesTurnUuid(self: *Store, decoded: []const u8, turn_uuid: []const u8) bool {
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, decoded, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const obj = parsed.value.object;
        const kind = getString(obj, "type") orelse return false;
        // sessions-storage-01: a `"user"`/`"assistant"`/`"system"` record is
        // a turn UNLESS it carries `subtype` (the `compact_boundary` marker,
        // sessions-storage-missed-199, which is never a removal candidate).
        const is_turn = std.mem.eql(u8, kind, "turn") or
            ((std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "system")) and
                getString(obj, "subtype") == null);
        if (!is_turn) return false;
        const rec_uuid = getString(obj, "uuid") orelse return false;
        return std.mem.eql(u8, rec_uuid, turn_uuid);
    }

    /// Append one already-decoded record (`plaintext`) plus a trailing
    /// newline to `out`, applying the same NDJSON escape + optional
    /// encryption the live append path uses. When `verbatim` is true the
    /// line is a record we could not decode (corrupt); we copy it as-is
    /// without re-escaping or re-encrypting so its bytes survive intact.
    fn appendRecordPlaintext(self: *Store, out: *std_io.StringBuilder, plaintext: []const u8, verbatim: bool, session_id: []const u8, seq: u64) !void {
        if (verbatim) {
            try out.writer().writeAll(plaintext);
            try out.writer().writeAll("\n");
            return;
        }

        const safe = try parse_helpers.ndjsonSafeEscape(self.allocator, plaintext);
        defer self.allocator.free(safe);

        if (self.keyring) |kr| {
            const encrypted = try at_rest.sealRecord(self.allocator, kr, safe, session_id, seq);
            defer self.allocator.free(encrypted);
            try out.writer().writeAll(encrypted);
            try out.writer().writeAll("\n");
            return;
        }

        try out.writer().writeAll(safe);
        try out.writer().writeAll("\n");
    }

    pub const ConsistencyReport = struct {
        /// Whether the loaded turn count diverges from the latest
        /// snapshot's recorded count beyond tolerance.
        has_drift: bool = false,
        /// Number of turns the loaded history actually contains.
        loaded_count: usize = 0,
        /// The snapshot's recorded turn count, or 0 when no snapshot
        /// carried one (in which case the check is skipped, has_drift
        /// stays false).
        expected_count: usize = 0,
    };

    /// Compare the count of loaded turns against the turn count recorded
    /// in the session's latest snapshot (sessions-08). Drift means a
    /// rewind (or a torn write) left the on-disk history out of sync with
    /// the snapshot's recorded position. This is non-fatal: the reference
    /// only logs drift, so callers `std.log.warn` and continue. When the
    /// snapshot recorded no count (legacy / replay snapshot, count == 0),
    /// the check is skipped and no drift is reported.
    pub fn checkResumeConsistency(loaded: *const LoadedSession) ConsistencyReport {
        const expected = loaded.snapshot.message_count_at_snapshot;
        if (expected == 0) {
            return .{ .has_drift = false, .loaded_count = loaded.history.len, .expected_count = 0 };
        }
        return .{
            .has_drift = loaded.history.len != expected,
            .loaded_count = loaded.history.len,
            .expected_count = expected,
        };
    }
};

/// Write `bytes` to `target` via a sibling .tmp + rename so a SIGINT
/// or `kill -9` between createFile and writeAll can't leave a
/// truncated sidecar for a reader to interpret mid-update. The
/// tmp path lives next to target so the rename is inode-cheap and
/// crosses no filesystem boundary.
fn writeSidecarAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    // A unique temp name: two processes (re)writing one sidecar -- now also
    // when a plaintext one is re-sealed on read -- must not share a temp
    // file, or one could rename the other's half-written bytes into place.
    return at_rest.writeFileAtomicPrivate(allocator, target, bytes);
}

/// Atomically replace the session JSONL at `target` with `bytes`
/// (sessions-08 removeTurnByUuid rewrite). Same temp + rename discipline
/// and 0o600 mode as the sidecar writer; kept distinct so its intent
/// (rewriting the conversation log, not a sidecar) reads clearly at the
/// call site.
fn writeJsonlAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.rewrite.tmp", .{target});
    defer allocator.free(tmp_path);
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {}; // best-effort durability
    }
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

/// Read a single-value sidecar at `path`, trim surrounding whitespace, and
/// return null when the file is missing or trims to empty. Mirrors the
/// trim-and-shrink dance in readLabel/readAiTitle so the branch and
/// first-prompt readers share one implementation. Caller owns the slice.
fn readTrimmedSidecar(allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(bytes);
        return null;
    }
    if (trimmed.len == bytes.len) return bytes;
    const copy = try allocator.dupe(u8, trimmed);
    allocator.free(bytes);
    return copy;
}

/// Heal a torn tail before appending (sessions-memory-07).
///
/// A record is now written as one `write()` including its newline, so the
/// record/newline pair can no longer be split by another writer or by a crash
/// between two syscalls. What remains possible is a crash PART WAY THROUGH one
/// write: that leaves a truncated record with no trailing newline, and the
/// next append would concatenate onto it, producing a single unparseable line
/// that `load()` drops -- taking the following good record down with it, and
/// leaving `lastRecordField`'s tail walk (which assumes the file ends with
/// '\n') reading a merged line to compute the `parentUuid` chain from.
///
/// So: if the file does not end with a newline, write one first. The torn
/// record then stands alone as the only line `load()` discards.
///
/// Best-effort by design -- a stat or read failure means we append exactly as
/// before, which is no worse than the behaviour this replaces.
fn healTornTail(path: []const u8, file: std.Io.File) void {
    const stat = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return;
    if (stat.size == 0) return;
    const reader = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return;
    defer reader.close(rt.io);
    var last: [1]u8 = undefined;
    var bufs = [_][]u8{last[0..]};
    const n = reader.readPositional(rt.io, &bufs, stat.size - 1) catch return;
    if (n != 1 or last[0] == '\n') return;
    file.writeStreamingAll(rt.io, "\n") catch {};
}

/// Open `path` for appending. On POSIX we use O_APPEND so a write from another
/// zcode process on the same session file cannot land in the middle of ours:
/// the offset is taken and the bytes placed in one atomic step, so two
/// appenders cannot interleave at RECORD granularity now that a record and its
/// newline are a single write (`appendRecordLine`). (The PIPE_BUF bound this
/// comment used to cite applies to pipes, not regular files.) On Windows we
/// fall back to createFile + seekFromEnd; it is still best-effort there.
fn openAppendFile(path: []const u8) !std.Io.File {
    if (@import("builtin").os.tag == .windows) {
        const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .read = true, .truncate = false });
        errdefer file.close(rt.io);
        // 0.16: no seek; subsequent writes go positional
        return file;
    }

    const flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
    };
    const fd = try std_io.openFlagsAlloc(rt.gpa, path, flags, 0o600);
    return std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// Reject session IDs that could escape the sessions directory. Only permit
/// alphanumerics, `-`, `_`, `.`, and `:` (used by some bundle IDs). Leading
/// `.` is also rejected to avoid hidden files and `..` traversal.
pub fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > 256) return error.InvalidSessionId;
    if (session_id[0] == '.') return error.InvalidSessionId;
    for (session_id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_' or ch == '.' or ch == ':';
        if (!ok) return error.InvalidSessionId;
    }
}

/// True when `path` exists and is accessible. Used by the session-path
/// resolver (sessions-storage-02/04) to probe candidate locations without
/// opening/reading them.
fn fileExists(path: []const u8) bool {
    return if (std.Io.Dir.cwd().access(rt.io, path, .{})) |_| true else |_| false;
}

/// Flatten a transcript row's `message.content` into the single string a
/// `types.HistoryTurn` carries. Caller owns a non-null result.
///
/// A transcript row holds the API message verbatim, so `content` is either a
/// plain string -- what `appendTurn` writes -- or the API's content-block
/// array. The array shape is what a `--resume <transcript-path>` file carries,
/// and dropping it was what made such a session load with no history at all.
///
/// What each block becomes follows what a resumed session is documented to
/// restore -- "Conversation history: the messages, tool calls, and results":
///
///   * `text` -> its text.
///   * `tool_use` -> `[tool_use: <name>] <input json>`, the call itself.
///   * `tool_result` -> its own content, flattened the same way (a result's
///     content is a string or a nested block array).
///   * `thinking` / `redacted_thinking` -> dropped. Extended-thinking text is
///     not replayable as conversation (`HistoryTurn.thinking` is explicitly a
///     render-only artifact that reload reconstructs as null), and a
///     signature-bearing block cannot be reconstructed from flattened text.
///   * anything else (an image, a document) -> dropped: there is no faithful
///     text for it, and inventing one would put words in the model's mouth.
///
/// Returns null when `content` is neither a string nor an array, which is the
/// row shape `load` skips and `transcript.inspect` refuses outright.
pub fn flattenMessageContent(allocator: std.mem.Allocator, content: std.json.Value) !?[]u8 {
    switch (content) {
        .string => |s| return try allocator.dupe(u8, s),
        .array => |blocks| {
            var out = std_io.StringBuilder.init(allocator);
            defer out.deinit();
            for (blocks.items) |block| {
                if (block != .object) continue;
                const obj = block.object;
                const kind = getString(obj, "type") orelse continue;
                if (std.mem.eql(u8, kind, "text")) {
                    const text = getString(obj, "text") orelse continue;
                    try appendBlockText(&out, text);
                } else if (std.mem.eql(u8, kind, "tool_use")) {
                    const name = getString(obj, "name") orelse "";
                    const input = obj.get("input") orelse std.json.Value{ .null = {} };
                    var rendered = std_io.StringBuilder.init(allocator);
                    defer rendered.deinit();
                    try rendered.writer().print("[tool_use: {s}] {f}", .{ name, std.json.fmt(input, .{}) });
                    try appendBlockText(&out, rendered.items());
                } else if (std.mem.eql(u8, kind, "tool_result")) {
                    const inner = obj.get("content") orelse continue;
                    const nested = (try flattenMessageContent(allocator, inner)) orelse continue;
                    defer allocator.free(nested);
                    try appendBlockText(&out, nested);
                }
            }
            // An array that yields nothing replayable -- all thinking, an
            // image on its own -- is NOT a turn. Reporting it as an empty one
            // would put a content-free message in the next request, which a
            // provider rejects outright; `load` skips it exactly as it skips
            // any other unusable row.
            if (out.items().len == 0) return null;
            return try allocator.dupe(u8, out.items());
        },
        else => return null,
    }
}

/// Join one flattened block onto the turn's text with a blank line between
/// blocks, the way the assistant's own streamed output separates them. Empty
/// blocks add nothing (and so never leave a trailing separator).
fn appendBlockText(out: *std_io.StringBuilder, text: []const u8) !void {
    if (text.len == 0) return;
    if (out.items().len > 0) try out.writer().writeAll("\n\n");
    try out.writer().writeAll(text);
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Take an exclusive advisory lock on an open transcript for the duration of
/// one append. Best-effort: a filesystem without flock still appends, with
/// the (pre-existing) chance that two writers pick the same position, which
/// the reader accepts.
fn lockForAppend(file: std.Io.File) void {
    file.lock(rt.io, .exclusive) catch {};
}

/// The `seq` a bound envelope line carries in clear, read from its first
/// bytes without parsing the ciphertext. Null for any other line.
fn envelopeSeq(line: []const u8) ?u64 {
    const head = line[0..@min(line.len, 512)];
    if (!std.mem.startsWith(u8, head, "{\"type\":\"" ++ encrypted_record_type ++ "\",\"v\":2,")) return null;
    const marker = "\"seq\":";
    const at = std.mem.indexOf(u8, head, marker) orelse return null;
    var i = at + marker.len;
    var n: u64 = 0;
    var digits: usize = 0;
    while (i < head.len and head[i] >= '0' and head[i] <= '9') : (i += 1) {
        n = std.math.mul(u64, n, 10) catch return null;
        n = std.math.add(u64, n, head[i] - '0') catch return null;
        digits += 1;
    }
    if (digits == 0) return null;
    return n;
}

/// The position of the last bound record in `path`, scanning backwards from
/// the end. Only line STARTS are inspected, so a 64 KiB step normally finds
/// it at once; a transcript of only legacy records is walked once, on its
/// first append after the upgrade.
fn lastBoundSeq(allocator: std.mem.Allocator, path: []const u8) ?u64 {
    const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return null;
    defer file.close(rt.io);
    const len = file.length(rt.io) catch return null;
    if (len == 0) return null;
    const step: u64 = 64 * 1024;
    const buf = allocator.alloc(u8, @intCast(@min(step, len))) catch return null;
    defer allocator.free(buf);
    var head: [512]u8 = undefined;

    var end: u64 = len;
    while (end > 0) {
        const start = end -| step;
        const chunk = buf[0..@intCast(end - start)];
        const n = file.readPositionalAll(rt.io, chunk, start) catch return null;
        const got = chunk[0..n];
        // Every '\n' in the chunk starts a line; so does offset 0 of the file.
        var idx: usize = got.len;
        while (idx > 0) {
            idx -= 1;
            const is_start = got[idx] == '\n' or (start == 0 and idx == 0);
            if (!is_start) continue;
            const line_off: u64 = start + idx + @intFromBool(got[idx] == '\n');
            if (line_off >= len) continue;
            const hn = file.readPositionalAll(rt.io, &head, line_off) catch return null;
            if (envelopeSeq(head[0..hn])) |s| return s;
        }
        end = start;
    }
    return null;
}

fn getInteger(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}

fn parseRole(role: []const u8) types.HistoryRole {
    if (std.mem.eql(u8, role, "assistant")) return .assistant;
    if (std.mem.eql(u8, role, "system")) return .system;
    if (std.mem.eql(u8, role, "tool")) return .tool;
    return .user;
}

/// sessions-storage-01: top-level `type` for a turn record in the
/// Claude-Code-shaped schema. There is no dedicated "tool" record type in
/// the reference -- a tool result is a `user`-typed message carrying a
/// sibling `toolUseResult` field (appendTurn attaches it separately).
fn ccRecordTypeForRole(role: types.HistoryRole) []const u8 {
    return switch (role) {
        .user, .tool => "user",
        .assistant => "assistant",
        .system => "system",
    };
}

/// Format `epoch_seconds` as `YYYY-MM-DDTHH:MM:SS.000Z` (sessions-storage-01:
/// the reference timestamps every transcript record this way, not as a raw
/// epoch integer). Negative input clamps to the epoch. Caller owns the
/// result. Paired with `parseIso8601ToEpoch` below for the read path --
/// together they round-trip exactly this fixed shape; neither is a general
/// ISO-8601 parser/formatter.
fn formatIso8601(allocator: std.mem.Allocator, epoch_seconds: i64) ![]u8 {
    const secs: u64 = if (epoch_seconds < 0) 0 else @intCast(epoch_seconds);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.000Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    });
}

/// Inverse of `formatIso8601`: parse exactly the
/// `YYYY-MM-DDTHH:MM:SS(.sss)?Z` shape our own writer produces back into
/// epoch seconds, so a reloaded turn/snapshot keeps its true original
/// timestamp instead of showing "now". Returns null for any other shape
/// (hand-edited file, a future format change, pre-1970 date) so the caller
/// can fall back to a sane default rather than fail the whole load.
fn parseIso8601ToEpoch(s: []const u8) ?i64 {
    if (s.len < 19) return null;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return null;

    const year = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u4, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u8, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u8, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1) return null;
    if (year < std.time.epoch.epoch_year) return null; // pre-1970 not needed here

    var days: i64 = 0;
    var y: std.time.epoch.Year = std.time.epoch.epoch_year;
    while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(y);

    var m: u4 = 1;
    while (m < month) : (m += 1) {
        days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    }
    days += @as(i64, day) - 1;

    return days * @as(i64, std.time.epoch.secs_per_day) +
        @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second);
}

fn copyJsonArrayStrings(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, out: *std.array_list.Managed([]u8)) !void {
    const v = obj.get(key) orelse return;
    if (v != .array) return;
    for (v.array.items) |item| {
        if (item != .string) continue;
        const duped = try allocator.dupe(u8, item.string);
        out.append(duped) catch |err| {
            allocator.free(duped);
            return err;
        };
    }
}

fn arrayListToConstSlice(allocator: std.mem.Allocator, input: []const []u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, input.len);
    for (input, 0..) |item, idx| {
        out[idx] = item;
    }
    return out;
}

fn clearArrayListStrings(allocator: std.mem.Allocator, arr: *std.array_list.Managed([]u8)) void {
    for (arr.items) |item| allocator.free(item);
    arr.clearRetainingCapacity();
}

fn freeArrayListStrings(allocator: std.mem.Allocator, arr: *std.array_list.Managed([]u8)) void {
    clearArrayListStrings(allocator, arr);
    arr.deinit();
}

const freeStringList = @import("../core/parse_helpers.zig").freeStringSlice;

fn lessRecentFirst(_: void, a: SessionEntry, b: SessionEntry) bool {
    return a.updated_ts > b.updated_ts;
}

pub fn emptySnapshot() types.SessionSnapshot {
    return .{
        .facts = &.{},
        .decisions = &.{},
        .open_tasks = &.{},
        .file_focus = &.{},
        .recent_tool_outcomes = &.{},
        .handoff_summary = "",
        .pinned_facts = &.{},
        .completed_tasks = &.{},
        .activated_conditional_skills = &.{},
    };
}

const testing = std.testing;

test "parse role" {
    try testing.expect(parseRole("assistant") == .assistant);
    try testing.expect(parseRole("user") == .user);
}

test "parseSessionKey rejects all-zero keys" {
    // 64 hex zeros -> 32 bytes of zero.
    const all_zero_hex = comptime_str.repeat("0", 64);
    try testing.expectError(error.InvalidSessionKey, at_rest.parseKey(all_zero_hex));
    // Explicit hex: prefix.
    try testing.expectError(error.InvalidSessionKey, at_rest.parseKey("hex:" ++ all_zero_hex));
    // base64 of 32 zero bytes = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".
    try testing.expectError(error.InvalidSessionKey, at_rest.parseKey("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
}

test "parse session key from hex and base64" {
    const key_hex =
        "0011223344556677" ++
        "8899aabbccddeeff" ++
        "0011223344556677" ++
        "8899aabbccddeeff";
    const from_hex = try at_rest.parseKey(key_hex);
    try testing.expectEqual(@as(u8, 0x00), from_hex[0]);
    try testing.expectEqual(@as(u8, 0xff), from_hex[15]);

    const key_b64 =
        "ABEiM0RVZneImaq7" ++
        "zN3u/wARIjNEVWZ3" ++
        "iJmqu8zd7v8=";
    const from_b64 = try at_rest.parseKey(key_b64);
    try testing.expectEqual(@as(u8, 0x00), from_b64[0]);
    try testing.expectEqual(@as(u8, 0xff), from_b64[31]);
}

test "encrypted record roundtrip" {
    const allocator = testing.allocator;
    const key = try at_rest.parseKey(
        "0011223344556677" ++
            "8899aabbccddeeff" ++
            "0011223344556677" ++
            "8899aabbccddeeff",
    );
    var kr = at_rest.Keyring.initForTest(allocator, key);
    defer kr.deinit();

    const plain = "{\"type\":\"turn\",\"role\":\"user\",\"content\":\"hi\"}";
    const encrypted = try at_rest.sealRecord(allocator, &kr, plain, "sess-rt", 0);
    defer allocator.free(encrypted);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, encrypted, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    const obj = parsed.value.object;
    try testing.expect(std.mem.eql(u8, getString(obj, "type") orelse "", encrypted_record_type));

    const opened = try at_rest.openRecord(allocator, &kr, obj);
    defer allocator.free(opened.plaintext);
    try testing.expectEqualStrings(plain, opened.plaintext);
}

test "createSessionId produces unique, well-formed ids" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const a = try store.createSessionId();
    defer testing.allocator.free(a);
    const b = try store.createSessionId();
    defer testing.allocator.free(b);

    // Two ids created back-to-back should differ.
    try testing.expect(!std.mem.eql(u8, a, b));

    // sessions-storage-03: ids are canonical UUIDv4 (8-4-4-4-12), matching
    // Claude Code's own session-id shape, not the legacy
    // "<epoch>-<32-hex-nonce>" format.
    try testing.expectEqual(@as(usize, 36), a.len);
    try testing.expectEqual(@as(u8, '-'), a[8]);
    try testing.expectEqual(@as(u8, '-'), a[13]);
    try testing.expectEqual(@as(u8, '-'), a[18]);
    try testing.expectEqual(@as(u8, '-'), a[23]);
    try testing.expectEqual(@as(u8, '4'), a[14]); // version nibble
    for (a, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) continue;
        try testing.expect(std.ascii.isHex(c));
    }
}

test "pinNextSessionId overrides exactly the next createSessionId call" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.pinNextSessionId("11111111-1111-4111-8111-111111111111");
    const pinned = try store.createSessionId();
    defer testing.allocator.free(pinned);
    try testing.expectEqualStrings("11111111-1111-4111-8111-111111111111", pinned);

    // Only the ONE call after pinning is overridden; the next mint is a
    // fresh UUID again.
    const fresh = try store.createSessionId();
    defer testing.allocator.free(fresh);
    try testing.expect(!std.mem.eql(u8, fresh, pinned));
}

test "appendTurn persists an explicit uuid that load reads back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const known = "11112222-3333-4444-5555-666677778888";
    try store.appendTurn("sess-uuid", .user, "hello there", known);

    var loaded = try store.load("sess-uuid");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("hello there", loaded.history[0].content);
    try testing.expectEqualStrings(known, loaded.history[0].uuid);
}

test "appendTurn with empty uuid mints a non-empty uuid on disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-mint", .assistant, "auto id", "");

    var loaded = try store.load("sess-mint");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    // A fresh canonical uuid was minted (36 chars, dashed) even though the
    // caller passed "".
    try testing.expectEqual(@as(usize, 36), loaded.history[0].uuid.len);
}

test "load tolerates a legacy turn record with no uuid field" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // A record written before the uuid field existed: no "uuid" key.
    const legacy = "{\"type\":\"turn\",\"role\":\"user\",\"content\":\"legacy\",\"timestamp\":42}\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "legacy.jsonl", .data = legacy });

    var loaded = try store.load("legacy");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("legacy", loaded.history[0].content);
    // Missing uuid defaults to "" and does not crash on free.
    try testing.expectEqualStrings("", loaded.history[0].uuid);
}

test "appendSnapshot persists origin_cwd and load reads it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const snapshot = emptySnapshot();
    try store.appendSnapshot("sess-origin", &snapshot, "summary", "/Users/dev/project");

    var loaded = try store.load("sess-origin");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqualStrings("/Users/dev/project", loaded.origin_cwd);
}

test "load defaults origin_cwd to empty for a legacy snapshot record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // A snapshot record written before the origin_cwd breadcrumb existed.
    const legacy = "{\"type\":\"snapshot\",\"conversation_summary\":\"old\",\"timestamp\":7}\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "legacy-snap.jsonl", .data = legacy });

    var loaded = try store.load("legacy-snap");
    defer loaded.deinit(testing.allocator);

    // Missing origin_cwd defaults to "" and does not crash on free.
    try testing.expectEqualStrings("", loaded.origin_cwd);
}

test "appendSnapshot with empty origin_cwd round-trips as empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const snapshot = emptySnapshot();
    // Replay/CLI sites pass "" -- the breadcrumb stays empty.
    try store.appendSnapshot("sess-empty-origin", &snapshot, "summary", "");

    var loaded = try store.load("sess-empty-origin");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqualStrings("", loaded.origin_cwd);
}

test "removeTurnByUuid drops the matching middle turn and keeps the rest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const a = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
    const b = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
    const c = "cccccccc-cccc-cccc-cccc-cccccccccccc";
    try store.appendTurn("sess-rm", .user, "first", a);
    try store.appendTurn("sess-rm", .assistant, "second", b);
    try store.appendTurn("sess-rm", .user, "third", c);

    const removed = try store.removeTurnByUuid("sess-rm", b);
    try testing.expectEqual(@as(usize, 1), removed);

    var loaded = try store.load("sess-rm");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqualStrings("first", loaded.history[0].content);
    try testing.expectEqualStrings(a, loaded.history[0].uuid);
    try testing.expectEqualStrings("third", loaded.history[1].content);
    try testing.expectEqualStrings(c, loaded.history[1].uuid);
}

test "removeTurnByUuid returns 0 when no turn carries the uuid" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const a = "11111111-1111-1111-1111-111111111111";
    try store.appendTurn("sess-rm-miss", .user, "only", a);

    const removed = try store.removeTurnByUuid("sess-rm-miss", "ffffffff-ffff-ffff-ffff-ffffffffffff");
    try testing.expectEqual(@as(usize, 0), removed);

    var loaded = try store.load("sess-rm-miss");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("only", loaded.history[0].content);
}

test "removeTurnByUuid preserves snapshot records and round-trips encrypted survivors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    // encryption_enabled = true exercises the decode/re-encrypt path so
    // the rewrite must decrypt each line, drop the match, re-encrypt the
    // survivors, and leave the snapshot record intact. The keychain may
    // be unavailable in CI, so any init failure skips rather than fails.
    var store = Store.init(testing.allocator, sessions_dir, true) catch return error.SkipZigTest;
    defer store.deinit();
    if (!store.hasKey()) return error.SkipZigTest;

    const a = "0000aaaa-0000-0000-0000-00000000aaaa";
    const b = "0000bbbb-0000-0000-0000-00000000bbbb";
    try store.appendTurn("sess-rm-enc", .user, "keep me", a);
    try store.appendTurn("sess-rm-enc", .assistant, "drop me", b);

    const snapshot = emptySnapshot();
    try store.appendSnapshot("sess-rm-enc", &snapshot, "the summary", "");

    const removed = try store.removeTurnByUuid("sess-rm-enc", b);
    try testing.expectEqual(@as(usize, 1), removed);

    var loaded = try store.load("sess-rm-enc");
    defer loaded.deinit(testing.allocator);

    // Only the surviving turn remains, decrypted correctly...
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("keep me", loaded.history[0].content);
    try testing.expectEqualStrings(a, loaded.history[0].uuid);
    // ...and the snapshot record survived the rewrite.
    try testing.expectEqualStrings("the summary", loaded.conversation_summary);
}

test "skills-04 appendSnapshot persists activated_conditional_skills and load reads it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    var snapshot = emptySnapshot();
    const activated = [_][]const u8{ "deploy", "lint:fix" };
    snapshot.activated_conditional_skills = &activated;
    try store.appendSnapshot("sess-activated", &snapshot, "summary", "");

    var loaded = try store.load("sess-activated");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), loaded.snapshot.activated_conditional_skills.len);
    try testing.expectEqualStrings("deploy", loaded.snapshot.activated_conditional_skills[0]);
    try testing.expectEqualStrings("lint:fix", loaded.snapshot.activated_conditional_skills[1]);
}

test "skills-04 load defaults activated_conditional_skills to empty for a legacy snapshot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const legacy = "{\"type\":\"snapshot\",\"conversation_summary\":\"old\",\"timestamp\":7}\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "legacy-act.jsonl", .data = legacy });

    var loaded = try store.load("legacy-act");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 0), loaded.snapshot.activated_conditional_skills.len);
}

test "appendSnapshot persists message_count_at_snapshot and load reads it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    var snapshot = emptySnapshot();
    snapshot.message_count_at_snapshot = 7;
    try store.appendSnapshot("sess-count", &snapshot, "summary", "");

    var loaded = try store.load("sess-count");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 7), loaded.snapshot.message_count_at_snapshot);
}

test "checkResumeConsistency reports no drift when counts match" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-ck", .user, "one", "ck111111-0000-0000-0000-000000000001");
    try store.appendTurn("sess-ck", .assistant, "two", "ck222222-0000-0000-0000-000000000002");
    var snapshot = emptySnapshot();
    snapshot.message_count_at_snapshot = 2; // matches the two turns above
    try store.appendSnapshot("sess-ck", &snapshot, "summary", "");

    var loaded = try store.load("sess-ck");
    defer loaded.deinit(testing.allocator);

    const report = Store.checkResumeConsistency(&loaded);
    try testing.expect(!report.has_drift);
    try testing.expectEqual(@as(usize, 2), report.loaded_count);
    try testing.expectEqual(@as(usize, 2), report.expected_count);
}

test "checkResumeConsistency reports drift when the loaded count diverges" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-drift", .user, "one", "dr111111-0000-0000-0000-000000000001");
    try store.appendTurn("sess-drift", .assistant, "two", "dr222222-0000-0000-0000-000000000002");
    var snapshot = emptySnapshot();
    // Snapshot recorded 3 turns, but only 2 are on disk -> drift.
    snapshot.message_count_at_snapshot = 3;
    try store.appendSnapshot("sess-drift", &snapshot, "summary", "");

    var loaded = try store.load("sess-drift");
    defer loaded.deinit(testing.allocator);

    const report = Store.checkResumeConsistency(&loaded);
    try testing.expect(report.has_drift);
    try testing.expectEqual(@as(usize, 2), report.loaded_count);
    try testing.expectEqual(@as(usize, 3), report.expected_count);
}

test "checkResumeConsistency skips the check when the snapshot recorded no count" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);
    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-legacy-ck", .user, "one", "lg111111-0000-0000-0000-000000000001");
    const snapshot = emptySnapshot(); // message_count_at_snapshot defaults to 0
    try store.appendSnapshot("sess-legacy-ck", &snapshot, "summary", "");

    var loaded = try store.load("sess-legacy-ck");
    defer loaded.deinit(testing.allocator);

    const report = Store.checkResumeConsistency(&loaded);
    // expected_count == 0 means "no reference recorded" -> never drift.
    try testing.expect(!report.has_drift);
    try testing.expectEqual(@as(usize, 0), report.expected_count);
}

test "cleanupOldSessions deletes files past the retention cutoff" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Create three session files: two recent, one ancient.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "fresh-1.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "fresh-2.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ancient.jsonl", .data = "{}\n" });

    // Backdate ancient.jsonl to 60 days ago by setting its mtime
    // via futimens-equivalent. Zig's std.fs doesn't expose utimensat
    // directly, so we use the underlying File.updateTimes method.
    {
        const ancient = try tmp.dir.openFile(rt.io, "ancient.jsonl", .{ .mode = .read_write });
        defer ancient.close(rt.io);
        const sixty_days_ago_ns: i128 = clock.nowNanos() - 60 * std.time.ns_per_s * 24 * 60 * 60;
        ancient.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } }, .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } } }) catch {};
    }

    // Ask the store to clean up anything older than 30 days.
    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 1), result.deleted);
    try testing.expectEqual(@as(usize, 0), result.errors);

    // Fresh files survive.
    try tmp.dir.access(rt.io, "fresh-1.jsonl", .{});
    try tmp.dir.access(rt.io, "fresh-2.jsonl", .{});
    // Ancient is gone.
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "ancient.jsonl", .{}));
}

test "cleanupOldSessions is a no-op when retention_days = 0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "anything.jsonl", .data = "{}\n" });

    const result = try store.cleanupOldSessions(0);
    try testing.expectEqual(@as(usize, 0), result.deleted);
    try tmp.dir.access(rt.io, "anything.jsonl", .{});
}

test "setLabel / readLabel roundtrip persists to sidecar file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // No label exists yet.
    try testing.expectEqual(@as(?[]u8, null), try store.readLabel("my-session"));

    // Set and read it back.
    try store.setLabel("my-session", "Fix login button");
    const label = try store.readLabel("my-session");
    try testing.expect(label != null);
    defer testing.allocator.free(label.?);
    try testing.expectEqualStrings("Fix login button", label.?);

    // The sidecar file exists on disk.
    try tmp.dir.access(rt.io, "my-session.label", .{});
}

test "setLabel empty string deletes the sidecar" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.setLabel("foo", "something");
    try store.setLabel("foo", "");
    try testing.expectEqual(@as(?[]u8, null), try store.readLabel("foo"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "foo.label", .{}));
}

test "setColor / readColor roundtrip persists to sidecar and empty clears it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // No color exists yet (default).
    try testing.expectEqual(@as(?[]u8, null), try store.readColor("my-session"));

    // Set and read it back.
    try store.setColor("my-session", "blue");
    const color = try store.readColor("my-session");
    try testing.expect(color != null);
    defer testing.allocator.free(color.?);
    try testing.expectEqualStrings("blue", color.?);
    try tmp.dir.access(rt.io, "my-session.color", .{});

    // Empty clears the sidecar (reset to default).
    try store.setColor("my-session", "");
    try testing.expectEqual(@as(?[]u8, null), try store.readColor("my-session"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "my-session.color", .{}));
}

test "readLabel trims trailing whitespace" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Editor left a trailing newline.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "bar.label", .data = "Refactor auth middleware\n" });
    const label = try store.readLabel("bar");
    try testing.expect(label != null);
    defer testing.allocator.free(label.?);
    try testing.expectEqualStrings("Refactor auth middleware", label.?);
}

test "list populates label when sidecar present" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "labelled.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "labelled.label", .data = "Debug CI flake" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "unlabelled.jsonl", .data = "{}\n" });

    const entries = try store.list();
    defer store.freeSessionEntries(entries);

    var found_labelled = false;
    var found_unlabelled = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, "labelled")) {
            found_labelled = true;
            try testing.expect(entry.label != null);
            try testing.expectEqualStrings("Debug CI flake", entry.label.?);
        } else if (std.mem.eql(u8, entry.id, "unlabelled")) {
            found_unlabelled = true;
            try testing.expectEqual(@as(?[]u8, null), entry.label);
        }
    }
    try testing.expect(found_labelled);
    try testing.expect(found_unlabelled);
}

test "setAiTitle / readAiTitle roundtrip persists to sidecar file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // No AI title exists yet.
    try testing.expectEqual(@as(?[]u8, null), try store.readAiTitle("s1"));

    try store.setAiTitle("s1", "Fix login flow");
    const ai = try store.readAiTitle("s1");
    try testing.expect(ai != null);
    defer testing.allocator.free(ai.?);
    try testing.expectEqualStrings("Fix login flow", ai.?);

    // The sidecar file exists on disk under the .aititle suffix.
    try tmp.dir.access(rt.io, "s1.aititle", .{});
}

test "setAiTitle empty string deletes the sidecar" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.setAiTitle("s2", "Something");
    try store.setAiTitle("s2", "");
    try testing.expectEqual(@as(?[]u8, null), try store.readAiTitle("s2"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "s2.aititle", .{}));
}

test "setAiTitle strips embedded newlines so the title stays single-line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.setAiTitle("s3", "first line\nsecond line");
    const ai = try store.readAiTitle("s3");
    try testing.expect(ai != null);
    defer testing.allocator.free(ai.?);
    try testing.expect(std.mem.indexOfScalar(u8, ai.?, '\n') == null);
    try testing.expectEqualStrings("first line second line", ai.?);
}

test "currentTitle precedence: label wins, then ai-title, then id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Neither label nor ai-title: falls back to the raw id (freshly allocated).
    {
        const t = try store.currentTitle("sess-id");
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("sess-id", t);
    }

    // Only an ai-title: returns the ai-title.
    try store.setAiTitle("sess-id", "Auto Generated Title");
    {
        const t = try store.currentTitle("sess-id");
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("Auto Generated Title", t);
    }

    // A user label overrides the ai-title even when both exist.
    try store.setLabel("sess-id", "User Renamed");
    {
        const t = try store.currentTitle("sess-id");
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("User Renamed", t);
    }
}

test "setBranch / readBranch roundtrip persists to sidecar file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try testing.expectEqual(@as(?[]u8, null), try store.readBranch("s1"));

    try store.setBranch("s1", "feature/login-fix");
    const branch = try store.readBranch("s1");
    try testing.expect(branch != null);
    defer testing.allocator.free(branch.?);
    try testing.expectEqualStrings("feature/login-fix", branch.?);

    try tmp.dir.access(rt.io, "s1.branch", .{});
}

test "setBranch empty string deletes the sidecar" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.setBranch("s2", "main");
    try store.setBranch("s2", "");
    try testing.expectEqual(@as(?[]u8, null), try store.readBranch("s2"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "s2.branch", .{}));
}

test "setFirstPromptIfAbsent / readFirstPrompt roundtrip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try testing.expectEqual(@as(?[]u8, null), try store.readFirstPrompt("fp"));

    const wrote = try store.setFirstPromptIfAbsent("fp", "  Fix the login button  ");
    try testing.expect(wrote);
    const fp = try store.readFirstPrompt("fp");
    try testing.expect(fp != null);
    defer testing.allocator.free(fp.?);
    try testing.expectEqualStrings("Fix the login button", fp.?);

    try tmp.dir.access(rt.io, "fp.firstprompt", .{});
}

test "setFirstPromptIfAbsent writes only once (second user turn does not overwrite)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const first = try store.setFirstPromptIfAbsent("once", "original prompt");
    try testing.expect(first);

    // A later user turn must NOT clobber the recorded first prompt.
    const second = try store.setFirstPromptIfAbsent("once", "a different later prompt");
    try testing.expect(!second);

    const fp = try store.readFirstPrompt("once");
    try testing.expect(fp != null);
    defer testing.allocator.free(fp.?);
    try testing.expectEqualStrings("original prompt", fp.?);
}

test "setFirstPromptIfAbsent ignores an empty prompt" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const wrote = try store.setFirstPromptIfAbsent("empty", "   \n\t  ");
    try testing.expect(!wrote);
    try testing.expectEqual(@as(?[]u8, null), try store.readFirstPrompt("empty"));
}

test "first-prompt sidecar collapses embedded newlines so the preview stays single-line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    _ = try store.setFirstPromptIfAbsent("multi", "line one\nline two");
    const fp = try store.readFirstPrompt("multi");
    try testing.expect(fp != null);
    defer testing.allocator.free(fp.?);
    try testing.expectEqualStrings("line one line two", fp.?);
}

test "addPrLink / readPrLinks roundtrip and dedup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Empty to start.
    {
        const links = try store.readPrLinks("pr");
        defer store.freeTags(links);
        try testing.expectEqual(@as(usize, 0), links.len);
    }

    try testing.expect(try store.addPrLink("pr", "https://github.com/o/r/pull/1"));
    try testing.expect(try store.addPrLink("pr", "https://github.com/o/r/pull/2"));
    // Duplicate is rejected.
    try testing.expect(!(try store.addPrLink("pr", "https://github.com/o/r/pull/1")));
    // Empty is rejected.
    try testing.expect(!(try store.addPrLink("pr", "   ")));

    const links = try store.readPrLinks("pr");
    defer store.freeTags(links);
    try testing.expectEqual(@as(usize, 2), links.len);
    try testing.expectEqualStrings("https://github.com/o/r/pull/1", links[0]);
    try testing.expectEqualStrings("https://github.com/o/r/pull/2", links[1]);

    try tmp.dir.access(rt.io, "pr.prlinks", .{});
}

test "cleanupOldSessions skips non-jsonl files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // A leftover swap file or backup that happens to be old must
    // not get swept up -- only the jsonl session files are eligible.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "x" });
    {
        const stale = try tmp.dir.openFile(rt.io, "notes.txt", .{ .mode = .read_write });
        defer stale.close(rt.io);
        const long_ago_ns: i128 = clock.nowNanos() - 365 * std.time.ns_per_s * 24 * 60 * 60;
        stale.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(long_ago_ns) } }, .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(long_ago_ns) } } }) catch {};
    }

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 0), result.deleted);
    try tmp.dir.access(rt.io, "notes.txt", .{});
}

test "cleanupOldSessions prunes the per-project buckets, not just the legacy dir" {
    // The sweep used to read ONLY `<zcode_home>/sessions`, but `sessionPath`
    // puts a live session in `<zcode_home>/projects/<slug>/` whenever
    // `active_cwd` is set -- and production always sets it. So on any install
    // created after per-project sharding landed, retention reported
    // `deleted=0` forever while pruning nothing at all.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions");
    try tmp.dir.createDirPath(rt.io, "home/projects/some-project");
    try tmp.dir.createDirPath(rt.io, "home/checkpoints/bucketed");

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // One expired session in the project bucket, with the sidecars and the
    // checkpoint bundle a real session accumulates, plus one fresh neighbour.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/bucketed.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/bucketed.label", .data = "Refactor auth\n" });
    // .firstprompt is verbatim user text, written in plaintext even under
    // per-record encryption: the whole reason sidecars must not outlive the
    // transcript.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/bucketed.firstprompt", .data = "deploy the prod database\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/checkpoints/bucketed/1700000000-wip.json", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/fresh.jsonl", .data = "{}\n" });

    {
        const ancient = try tmp.dir.openFile(rt.io, "home/projects/some-project/bucketed.jsonl", .{ .mode = .read_write });
        defer ancient.close(rt.io);
        const sixty_days_ago_ns: i128 = clock.nowNanos() - 60 * std.time.ns_per_s * 24 * 60 * 60;
        ancient.setTimestamps(rt.io, .{ .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } }, .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } } }) catch {};
    }

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 1), result.deleted);
    try testing.expectEqual(@as(usize, 0), result.errors);
    // The legacy flat dir AND the one project bucket were both visited.
    try testing.expectEqual(@as(usize, 2), result.dirs_scanned);

    // The transcript is gone...
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/projects/some-project/bucketed.jsonl", .{}));
    // ...and so is every sidecar, including the cleartext prompt text...
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/projects/some-project/bucketed.label", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/projects/some-project/bucketed.firstprompt", .{}));
    // ...and the checkpoint bundle, which embeds the whole conversation.
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/checkpoints/bucketed/1700000000-wip.json", .{}));
    // The fresh neighbour in the same bucket is untouched.
    try tmp.dir.access(rt.io, "home/projects/some-project/fresh.jsonl", .{});
}

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// `registryDirFor` honors `ZCODE_SESSIONS_DIR` (the registry's writers do),
/// so a sibling test that left it pointing at its own tmp dir would send the
/// sweep looking for liveness in the wrong place. Pin it to "unset" so these
/// tests read `<sessions_dir>/registry`, which is where they wrote it.
fn clearSessionsDirOverride() void {
    @import("../core/env.zig").clearOverrides();
    _ = unsetenv("ZCODE_SESSIONS_DIR");
}

/// cli-repl-sessions-01 helpers: the sweep's eligibility test is a transcript
/// mtime, so a live session is one whose transcript is OLD. Backdating is how
/// a test says "its last prompt was sixty days ago" without sleeping.
fn backdateSixtyDays(tmp: *std.testing.TmpDir, sub_path: []const u8) !void {
    const sixty_days_ago_ns: i128 = clock.nowNanos() - 60 * std.time.ns_per_s * 24 * 60 * 60;
    const f = try tmp.dir.openFile(rt.io, sub_path, .{ .mode = .read_write });
    defer f.close(rt.io);
    try f.setTimestamps(rt.io, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
    });
}

/// Write a registry entry for `pid` holding `session_id`, the way a live
/// interactive session registers itself (`session_mgmt.runInteractive`).
fn writeRegistryEntry(tmp: *std.testing.TmpDir, pid: i32, session_id: ?[]const u8) !void {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "home/sessions/registry/{d}.json", .{pid});
    var body_buf: [512]u8 = undefined;
    const body = if (session_id) |sid|
        try std.fmt.bufPrint(&body_buf, "{{\"pid\":{d},\"sessionId\":\"{s}\",\"cwd\":\"/repo\",\"kind\":\"interactive\"}}\n", .{ pid, sid })
    else
        try std.fmt.bufPrint(&body_buf, "{{\"pid\":{d},\"cwd\":\"/repo\",\"kind\":\"interactive\"}}\n", .{pid});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = name, .data = body });
}

test "cli-repl-sessions-01: the sweep spares a session a live process still holds" {
    clearSessionsDirOverride();
    // The sweep decided eligibility purely from the transcript's mtime, which
    // is an AGE test, not a liveness test. So an interactive session open in
    // another terminal whose last prompt predated `session_retention_days`
    // had its transcript, its ten sidecars and its WHOLE checkpoint tree
    // deleted by the next `zcode run` -- after which `/rewind` there answers
    // "no checkpoint found to restore code from" and no amount of in-memory
    // REPL history brings the bundles back.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions/registry");
    try tmp.dir.createDirPath(rt.io, "home/projects/some-project");
    try tmp.dir.createDirPath(rt.io, "home/checkpoints/open-in-terminal-a");
    try tmp.dir.createDirPath(rt.io, "home/checkpoints/nobody-holds-this");

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Two equally ancient sessions in the same bucket. The registry says a
    // running process holds the first one and nothing holds the second.
    for ([_][]const u8{ "open-in-terminal-a", "nobody-holds-this" }) |id| {
        var buf: [128]u8 = undefined;
        const jsonl = try std.fmt.bufPrint(&buf, "home/projects/some-project/{s}.jsonl", .{id});
        try tmp.dir.writeFile(rt.io, .{ .sub_path = jsonl, .data = "{}\n" });
        var label_buf: [128]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buf, "home/projects/some-project/{s}.label", .{id});
        try tmp.dir.writeFile(rt.io, .{ .sub_path = label, .data = "a label\n" });
        var bundle_buf: [128]u8 = undefined;
        const bundle = try std.fmt.bufPrint(&bundle_buf, "home/checkpoints/{s}/1700000000-auto.json", .{id});
        try tmp.dir.writeFile(rt.io, .{ .sub_path = bundle, .data = "{}\n" });
        try backdateSixtyDays(&tmp, jsonl);
    }

    // This test process is, by definition, running.
    try writeRegistryEntry(&tmp, session_registry.currentPid(), "open-in-terminal-a");
    // A crashed session's leftover file: its pid is long gone, so it protects
    // nothing and -- crucially -- does not make the sweep inert either.
    try writeRegistryEntry(&tmp, 2147483646, "crashed-long-ago");

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 1), result.deleted);
    try testing.expectEqual(@as(usize, 1), result.spared_live);
    try testing.expectEqual(@as(usize, 0), result.errors);

    // The live session keeps its transcript, its sidecars and its bundles.
    try tmp.dir.access(rt.io, "home/projects/some-project/open-in-terminal-a.jsonl", .{});
    try tmp.dir.access(rt.io, "home/projects/some-project/open-in-terminal-a.label", .{});
    try tmp.dir.access(rt.io, "home/checkpoints/open-in-terminal-a/1700000000-auto.json", .{});

    // The genuinely unused one is still pruned: liveness must not switch
    // retention off wholesale.
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/projects/some-project/nobody-holds-this.jsonl", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "home/checkpoints/nobody-holds-this/1700000000-auto.json", .{}));
}

test "cli-repl-sessions-01: the sweep spares the session this process is about to resume" {
    clearSessionsDirOverride();
    // The sweep runs at startup, BEFORE the command switch, so without this
    // it could delete the transcript the same invocation was launched to
    // `--resume`. `--resume` takes an id prefix, so a prefix has to protect.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions");
    try tmp.dir.createDirPath(rt.io, "home/projects/some-project");

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/resume-me-now.jsonl", .data = "{}\n" });
    try backdateSixtyDays(&tmp, "home/projects/some-project/resume-me-now.jsonl");

    const protected = [_][]const u8{"resume-me"};
    store.retention_protected_ids = &protected;

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 0), result.deleted);
    try testing.expectEqual(@as(usize, 1), result.spared_live);
    try tmp.dir.access(rt.io, "home/projects/some-project/resume-me-now.jsonl", .{});
}

test "cli-repl-sessions-01: the sweep deletes nothing when liveness cannot be established" {
    clearSessionsDirOverride();
    // Fail closed. A live pid whose registry entry will not parse means "we
    // cannot tell which session that process holds" -- and an mtime-only
    // predicate is not a liveness predicate once the sweep destroys
    // checkpoint bundles. Skipping a sweep costs a day of retention; being
    // wrong costs the user their restore points.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions/registry");
    try tmp.dir.createDirPath(rt.io, "home/projects/some-project");

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/ancient.jsonl", .data = "{}\n" });
    try backdateSixtyDays(&tmp, "home/projects/some-project/ancient.jsonl");

    // A running process (this one) with an unreadable entry.
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "home/sessions/registry/{d}.json", .{session_registry.currentPid()});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = name, .data = "this is not json\n" });

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 0), result.deleted);
    try testing.expectEqual(@as(usize, 1), result.spared_live);
    try tmp.dir.access(rt.io, "home/projects/some-project/ancient.jsonl", .{});
}

test "cleanupOldSessions refuses a traversal-shaped id instead of deleting the tree" {
    // sessions-memory-04. The sweep derives the session id from a readdir
    // filename (`<id>.jsonl`) and joins it into
    // `<zcode_home>/checkpoints/<id>`, which it then `deleteTree`s.
    // `std.fs.path.join` does not normalise and `deleteTree` has no `..`
    // guard, so a file named `...jsonl` (id "..") pointed that recursive
    // delete at `<zcode_home>` itself -- every session, every project
    // bucket, every sidecar -- and `..jsonl` (id ".") at the whole
    // checkpoints tree. Neither is reported: `deleteTree` returns success.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions");
    try tmp.dir.createDirPath(rt.io, "home/projects/some-project");
    try tmp.dir.createDirPath(rt.io, "home/checkpoints/keepme");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/checkpoints/keepme/1700000000-wip.json", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/projects/some-project/keepme.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/sessions/legacy.jsonl", .data = "{}\n" });

    // The two hostile names, both aged past the cutoff. "...jsonl" -> id
    // ".."; "..jsonl" -> id ".".
    const hostile = [_][]const u8{ "home/sessions/...jsonl", "home/projects/some-project/..jsonl" };
    const sixty_days_ago_ns: i128 = clock.nowNanos() - 60 * std.time.ns_per_s * 24 * 60 * 60;
    for (hostile) |sub_path| {
        try tmp.dir.writeFile(rt.io, .{ .sub_path = sub_path, .data = "{}\n" });
        const f = try tmp.dir.openFile(rt.io, sub_path, .{ .mode = .read_write });
        defer f.close(rt.io);
        f.setTimestamps(rt.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
        }) catch {};
    }

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const result = try store.cleanupOldSessions(30);

    // Nothing was deleted: neither name is a session id, so neither is
    // eligible, and the sweep must say so rather than silently doing
    // something destructive.
    try testing.expectEqual(@as(usize, 0), result.deleted);
    // Both directories were still visited.
    try testing.expectEqual(@as(usize, 2), result.dirs_scanned);

    // The checkpoint bundle of an unrelated, live session survives...
    try tmp.dir.access(rt.io, "home/checkpoints/keepme/1700000000-wip.json", .{});
    // ...as does every live transcript, in both layouts...
    try tmp.dir.access(rt.io, "home/projects/some-project/keepme.jsonl", .{});
    try tmp.dir.access(rt.io, "home/sessions/legacy.jsonl", .{});
    // ...and the odd files themselves are left alone, not swept.
    try tmp.dir.access(rt.io, "home/sessions/...jsonl", .{});
    try tmp.dir.access(rt.io, "home/projects/some-project/..jsonl", .{});
}

test "deleteSessionArtifacts rejects a traversal id on its own" {
    // Defence in depth: the guard lives in the caller AND here, because this
    // is the function that owns the `deleteTree` call.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions");
    try tmp.dir.createDirPath(rt.io, "home/checkpoints/keepme");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "home/checkpoints/keepme/1700000000-wip.json", .data = "{}\n" });

    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    var result: Store.CleanupResult = .{};
    store.deleteSessionArtifacts(sessions_dir, "..", &result);
    try testing.expectEqual(@as(usize, 1), result.errors);
    try tmp.dir.access(rt.io, "home/checkpoints/keepme/1700000000-wip.json", .{});
}

test "cleanupOldSessions reports zero scanned directories when there is nowhere to look" {
    // `dirs_scanned` is what tells a caller (and `zcode doctor`) apart a
    // sweep that found nothing expired from a sweep that never looked at the
    // directory sessions actually live in.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/sessions");
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/sessions");
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const result = try store.cleanupOldSessions(30);
    try testing.expectEqual(@as(usize, 0), result.deleted);
    // The legacy dir exists (Store.init creates it); no project buckets do.
    try testing.expectEqual(@as(usize, 1), result.dirs_scanned);
}

// ── sessions-storage-01: Claude-Code-shaped JSONL schema ───────────────────

test "a record and its newline are one append, and a torn tail does not swallow the next turn" {
    // sessions-memory-07. Two properties, one test:
    //
    // (1) Every record ends with exactly one newline and no record is ever
    //     left without one, because the record and its newline are now a
    //     single `write()` rather than two.
    // (2) A tail torn by a crash mid-write (a partial record with no trailing
    //     newline) costs exactly that one record. It used to merge with the
    //     next append into a single unparseable line, so `load()` dropped
    //     BOTH, and `lastRecordField` computed the parentUuid chain off the
    //     merged line.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    store.dropKeyForTest();

    try store.appendTurn("sess-torn", .user, "first turn", "");
    try store.appendTurn("sess-torn", .assistant, "second turn", "");

    const path = try store.sessionPath("sess-torn");
    defer testing.allocator.free(path);

    {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(bytes);
        // No record was written without its newline, and none got two.
        try testing.expect(std.mem.endsWith(u8, bytes, "\n"));
        try testing.expect(std.mem.indexOf(u8, bytes, "\n\n") == null);
    }

    // Simulate the crash: graft a truncated record with no trailing newline
    // onto the end of the file, the way a partial write would leave it.
    {
        const torn = try std.Io.Dir.cwd().openFile(rt.io, path, .{ .mode = .read_write });
        defer torn.close(rt.io);
        const stat = try torn.stat(rt.io);
        try torn.writePositionalAll(rt.io, "{\"type\":\"user\",\"mes", stat.size);
    }

    try store.appendTurn("sess-torn", .user, "third turn", "");

    var loaded = try store.load("sess-torn");
    defer loaded.deinit(testing.allocator);

    // The torn fragment is the only casualty: the turn written after it is
    // readable, and so are the two that preceded it.
    var saw_first = false;
    var saw_second = false;
    var saw_third = false;
    for (loaded.history) |turn| {
        if (std.mem.eql(u8, turn.content, "first turn")) saw_first = true;
        if (std.mem.eql(u8, turn.content, "second turn")) saw_second = true;
        if (std.mem.eql(u8, turn.content, "third turn")) saw_third = true;
    }
    try testing.expect(saw_first);
    try testing.expect(saw_second);
    try testing.expect(saw_third);
}

test "appendTurn writes the Claude-Code-shaped record with all required keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;
    // Force plaintext regardless of a pre-existing keychain entry on the
    // host running this test -- this test asserts the exact on-disk JSON
    // shape, which encryption would otherwise wrap.
    store.dropKeyForTest();

    try store.appendTurn("sess-cc-schema", .user, "hello", "");
    try store.appendTurn("sess-cc-schema", .assistant, "hi there", "");
    try store.appendTurn("sess-cc-schema", .tool, "tool output here", "");

    const path = try store.sessionPath("sess-cc-schema");
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, bytes, "\n"), '\n');
    var seen: usize = 0;
    // `parsed` (and every string slice it hands back, including "uuid") is
    // freed by `parsed.deinit()` at the end of THIS iteration's block --
    // `prev_uuid` must be copied into a buffer that outlives that free, not
    // kept as a slice into the freed arena (that was a use-after-free: the
    // next iteration read poisoned/reused memory instead of the real uuid).
    var prev_uuid_buf: [36]u8 = undefined;
    var prev_uuid: []const u8 = "";
    while (lines.next()) |line| {
        seen += 1;
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;

        inline for (.{ "type", "uuid", "sessionId", "timestamp", "cwd", "version", "gitBranch", "message", "isSidechain", "userType" }) |key| {
            try testing.expect(obj.contains(key));
        }
        try testing.expect(obj.get("message").? == .object);
        try testing.expect(obj.get("message").?.object.contains("role"));
        try testing.expect(obj.get("message").?.object.contains("content"));
        try testing.expectEqualStrings("sess-cc-schema", obj.get("sessionId").?.string);
        try testing.expectEqualStrings(root, obj.get("cwd").?.string);

        // parentUuid chains: first turn's is JSON null, every later turn's
        // equals the previous turn's uuid.
        if (seen == 1) {
            try testing.expect(obj.get("parentUuid").? == .null);
        } else {
            try testing.expectEqualStrings(prev_uuid, obj.get("parentUuid").?.string);
        }
        const this_uuid = obj.get("uuid").?.string;
        std.mem.copyForwards(u8, prev_uuid_buf[0..this_uuid.len], this_uuid);
        prev_uuid = prev_uuid_buf[0..this_uuid.len];

        if (seen == 3) {
            // The tool-result turn carries toolUseResult.
            try testing.expect(obj.contains("toolUseResult"));
            try testing.expectEqualStrings("tool output here", obj.get("toolUseResult").?.string);
        }
    }
    try testing.expectEqual(@as(usize, 3), seen);
}

test "load transparently reads a legacy pre-migration session file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // Hand-write an OLD-shape file: exactly what appendTurn/appendSnapshot
    // produced before sessions-storage-01 -- no migration/rewrite happens,
    // load() must still parse it.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "sess-legacy-shape.jsonl",
        .data =
        \\{"type":"turn","role":"user","content":"old shape hi","timestamp":1000,"uuid":"aaaaaaaa-0000-0000-0000-000000000001"}
        \\{"type":"turn","role":"assistant","content":"old shape hello","timestamp":1001,"uuid":"aaaaaaaa-0000-0000-0000-000000000002"}
        \\
        ,
    });

    var loaded = try store.load("sess-legacy-shape");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expect(loaded.history[0].role == .user);
    try testing.expectEqualStrings("old shape hi", loaded.history[0].content);
    try testing.expect(loaded.history[1].role == .assistant);
    try testing.expectEqualStrings("old shape hello", loaded.history[1].content);
}

test "appendTurn + load round-trips through the new schema with timestamp fidelity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-cc-roundtrip", .user, "roundtrip me", "");
    var loaded = try store.load("sess-cc-roundtrip");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("roundtrip me", loaded.history[0].content);
    try testing.expect(loaded.history[0].role == .user);
    // clock.nowSeconds() is stubbed to a fixed value under the test runtime,
    // so the reloaded ISO-8601 timestamp must decode to exactly that value,
    // not to whatever "now" is when the assertion runs.
    try testing.expectEqual(clock.nowSeconds(), loaded.history[0].timestamp);
}

test "appendTurn preserves the tool role across a reload (not flattened to user)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-tool-role", .tool, "the tool result", "");
    var loaded = try store.load("sess-tool-role");
    defer loaded.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expect(loaded.history[0].role == .tool);
}

test "countTurns counts new-schema user/assistant records" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    // countTurns scans raw on-disk bytes without decrypting; force
    // plaintext regardless of a pre-existing keychain entry on the host.
    store.dropKeyForTest();

    try store.appendTurn("sess-count-new", .user, "one", "");
    try store.appendTurn("sess-count-new", .assistant, "two", "");
    try store.appendTurn("sess-count-new", .user, "three", "");

    const counts = try store.countTurns("sess-count-new");
    try testing.expectEqual(@as(usize, 3), counts.total);
    try testing.expectEqual(@as(usize, 2), counts.user);
    try testing.expectEqual(@as(usize, 1), counts.assistant);
}

test "countTurns counts the turns of an encrypted session" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    // A fixed key of the test's own, so no keychain is involved.
    try store.useTestKey(@splat(7));

    try store.appendTurn("sess-count-enc", .user, "one", "");
    try store.appendTurn("sess-count-enc", .assistant, "two", "");

    const counts = try store.countTurns("sess-count-enc");
    try testing.expectEqual(@as(usize, 2), counts.total);
    try testing.expectEqual(@as(usize, 1), counts.user);
    try testing.expectEqual(@as(usize, 1), counts.assistant);
}

test "removeTurnByUuid drops a matching new-schema turn record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-rm-new", .user, "keep", "rm11111-0000-0000-0000-000000000001");
    try store.appendTurn("sess-rm-new", .assistant, "drop", "rm22222-0000-0000-0000-000000000002");

    const removed = try store.removeTurnByUuid("sess-rm-new", "rm22222-0000-0000-0000-000000000002");
    try testing.expectEqual(@as(usize, 1), removed);

    var loaded = try store.load("sess-rm-new");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("keep", loaded.history[0].content);
}

test "appendSnapshot marked compact writes a compact_boundary record and isCompactSummary=true" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    // This test asserts the raw on-disk JSON shape of the boundary/summary
    // records; force plaintext regardless of a pre-existing keychain entry
    // on the host running this test.
    store.dropKeyForTest();

    try store.appendTurn("sess-compact", .user, "before compaction", "");
    store.markNextSnapshotAsCompact();
    const snapshot = emptySnapshot();
    try store.appendSnapshot("sess-compact", &snapshot, "summarized", "");

    const path = try store.sessionPath("sess-compact");
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, bytes, "\n"), '\n');
    var records = std.array_list.Managed([]const u8).init(testing.allocator);
    defer records.deinit();
    while (lines.next()) |l| try records.append(l);
    try testing.expectEqual(@as(usize, 3), records.items.len); // turn, boundary, summary

    var boundary = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, records.items[1], .{});
    defer boundary.deinit();
    try testing.expectEqualStrings("system", boundary.value.object.get("type").?.string);
    try testing.expectEqualStrings("compact_boundary", boundary.value.object.get("subtype").?.string);

    var summary = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, records.items[2], .{});
    defer summary.deinit();
    try testing.expectEqualStrings("summary", summary.value.object.get("type").?.string);
    try testing.expect(summary.value.object.get("isCompactSummary").?.bool);

    // The flag is one-shot: a later, un-marked appendSnapshot doesn't repeat it.
    try store.appendSnapshot("sess-compact", &snapshot, "second summary", "");
    const loaded_bytes_2 = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(loaded_bytes_2);
    try testing.expect(std.mem.count(u8, loaded_bytes_2, "compact_boundary") == 1);
}

// ── sessions-storage-02: per-project session directory sharding ───────────

test "appendTurn with active_cwd set lands under zcode_home/projects/<slug>" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;

    try store.appendTurn("sess-sharded", .user, "hi", "");

    const slug = try paths.projectSlug(testing.allocator, root);
    defer testing.allocator.free(slug);
    const expected_dir = try std.fs.path.join(testing.allocator, &.{ root, "projects", slug });
    defer testing.allocator.free(expected_dir);
    const expected_path = try std.fs.path.join(testing.allocator, &.{ expected_dir, "sess-sharded.jsonl" });
    defer testing.allocator.free(expected_path);

    try std.Io.Dir.cwd().access(rt.io, expected_path, .{});

    // Legacy flat sessions_dir must NOT have received this session.
    const legacy_path = try std.fs.path.join(testing.allocator, &.{ sessions_dir, "sess-sharded.jsonl" });
    defer testing.allocator.free(legacy_path);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, legacy_path, .{}));

    // sessionPath resolves to the same sharded location.
    const resolved = try store.sessionPath("sess-sharded");
    defer testing.allocator.free(resolved);
    try testing.expectEqualStrings(expected_path, resolved);
}

test "CLAUDE_CODE_PROJECT_DIR_NAME names the transcript's project directory" {
    // The documented variable "choose[s] the projects/ directory name Claude
    // Code stores that session's transcripts and auto memory under, in place
    // of one derived from the working directory path". The regression: nothing
    // read it, so the derived slug was used unconditionally and a per-job or
    // per-tenant runner had to reconstruct the sanitisation from outside to
    // find its own transcript.
    const env = @import("../core/env.zig");
    defer env.clearOverrides();
    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", "bench-tenant");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;

    try store.appendTurn("sess-named", .user, "hi", "");

    const expected_path = try std.fs.path.join(
        testing.allocator,
        &.{ root, "projects", "bench-tenant", "sess-named.jsonl" },
    );
    defer testing.allocator.free(expected_path);
    try std.Io.Dir.cwd().access(rt.io, expected_path, .{});

    // The derived slug is not ALSO written -- the variable replaces it.
    const slug = try paths.projectSlug(testing.allocator, root);
    defer testing.allocator.free(slug);
    const slug_path = try std.fs.path.join(testing.allocator, &.{ root, "projects", slug, "sess-named.jsonl" });
    defer testing.allocator.free(slug_path);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, slug_path, .{}));

    // And the name is where `sessionPath` resolves, so a resume finds it.
    const resolved = try store.sessionPath("sess-named");
    defer testing.allocator.free(resolved);
    try testing.expectEqualStrings(expected_path, resolved);

    // An unusable value falls back to the derived slug rather than escaping
    // the projects/ tree -- see `paths.projectDirNameOverride`.
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", "../escape");
    const fallback = try store.projectDirForCwd(root);
    defer testing.allocator.free(fallback);
    const expected_fallback = try std.fs.path.join(testing.allocator, &.{ root, "projects", slug });
    defer testing.allocator.free(expected_fallback);
    try testing.expectEqualStrings(expected_fallback, fallback);
}

test "OPS-14: non-ASCII projects no longer share a bucket, and old sessions stay with their own project" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    // проект / данные: every byte of both names maps to '-', so they used to
    // share `projects/<...>-------------` and `--continue` in one resumed the
    // other's conversation.
    const cwd_a = try std.fs.path.join(testing.allocator, &.{ root, "\xd0\xbf\xd1\x80\xd0\xbe\xd0\xb5\xd0\xba\xd1\x82" });
    defer testing.allocator.free(cwd_a);
    const cwd_b = try std.fs.path.join(testing.allocator, &.{ root, "\xd0\xb4\xd0\xb0\xd0\xbd\xd0\xbd\xd1\x8b\xd0\xb5" });
    defer testing.allocator.free(cwd_b);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // What an older build left behind: one shared bucket holding both
    // projects' sessions (and one with no recorded origin).
    const legacy_slug = try paths.legacyProjectSlug(testing.allocator, cwd_a);
    defer testing.allocator.free(legacy_slug);
    const legacy_rel = try std.fs.path.join(testing.allocator, &.{ "projects", legacy_slug });
    defer testing.allocator.free(legacy_rel);
    try tmp.dir.createDirPath(rt.io, legacy_rel);
    const seeds = [_][2][]const u8{ .{ "old-a", cwd_a }, .{ "old-b", cwd_b }, .{ "old-x", "" } };
    for (seeds) |seed| {
        const jsonl = try std.fmt.allocPrint(testing.allocator, "{s}/{s}.jsonl", .{ legacy_rel, seed[0] });
        defer testing.allocator.free(jsonl);
        try tmp.dir.writeFile(rt.io, .{ .sub_path = jsonl, .data = "{}\n" });
        if (seed[1].len == 0) continue;
        const origin = try std.fmt.allocPrint(testing.allocator, "{s}/{s}.origin", .{ legacy_rel, seed[0] });
        defer testing.allocator.free(origin);
        try tmp.dir.writeFile(rt.io, .{ .sub_path = origin, .data = seed[1] });
    }

    store.active_cwd = cwd_a;
    try store.appendTurn("sess-a", .user, "confidential prompt in project A", "");

    const dir_a = try store.projectDirForCwd(cwd_a);
    defer testing.allocator.free(dir_a);
    const dir_b = try store.projectDirForCwd(cwd_b);
    defer testing.allocator.free(dir_b);
    try testing.expect(!std.mem.eql(u8, dir_a, dir_b));

    // From B: only B's own old session. Nothing of A's, old or new.
    store.active_cwd = cwd_b;
    {
        const entries = try store.listForActiveProject();
        defer store.freeSessionEntries(entries);
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqualStrings("old-b", entries[0].id);
    }
    try testing.expectEqualStrings("old-b", (try session_cmds_continueTarget(&store)).?);

    // From A: the new session and A's old one, still found.
    store.active_cwd = cwd_a;
    {
        const entries = try store.listForActiveProject();
        defer store.freeSessionEntries(entries);
        try testing.expectEqual(@as(usize, 2), entries.len);
        var saw_new = false;
        var saw_old = false;
        for (entries) |e| {
            if (std.mem.eql(u8, e.id, "sess-a")) saw_new = true;
            if (std.mem.eql(u8, e.id, "old-a")) saw_old = true;
        }
        try testing.expect(saw_new and saw_old);
    }
}

var continue_target_buf: [64]u8 = undefined;

/// What `--continue` picks: the most recent entry of `listForActiveProject`
/// (`session_cmds.resolveContinueTarget`), without importing the command layer.
fn session_cmds_continueTarget(store: *Store) !?[]const u8 {
    const entries = try store.listForActiveProject();
    defer store.freeSessionEntries(entries);
    if (entries.len == 0) return null;
    const n = @min(entries[0].id.len, continue_target_buf.len);
    @memcpy(continue_target_buf[0..n], entries[0].id[0..n]);
    return continue_target_buf[0..n];
}

test "two different cwds shard into two distinct project directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const cwd_a = try std.fs.path.join(testing.allocator, &.{ root, "proj-a" });
    defer testing.allocator.free(cwd_a);
    const cwd_b = try std.fs.path.join(testing.allocator, &.{ root, "proj-b" });
    defer testing.allocator.free(cwd_b);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    store.active_cwd = cwd_a;
    try store.appendTurn("sess-a", .user, "from a", "");

    store.active_cwd = cwd_b;
    try store.appendTurn("sess-b", .user, "from b", "");

    // Listing from cwd A's perspective shows only sess-a; switching the
    // active cwd to B shows only sess-b (sessions-storage-04 default filter).
    store.active_cwd = cwd_a;
    {
        const entries = try store.listForActiveProject();
        defer store.freeSessionEntries(entries);
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqualStrings("sess-a", entries[0].id);
    }
    store.active_cwd = cwd_b;
    {
        const entries = try store.listForActiveProject();
        defer store.freeSessionEntries(entries);
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqualStrings("sess-b", entries[0].id);
    }

    // --all-projects sees both.
    {
        const entries = try store.listAllProjects();
        defer store.freeSessionEntries(entries);
        try testing.expectEqual(@as(usize, 2), entries.len);
    }
}

test "sessionPath finds a session that lives in a DIFFERENT project's bucket (cross-project resume)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const cwd_a = try std.fs.path.join(testing.allocator, &.{ root, "proj-a" });
    defer testing.allocator.free(cwd_a);
    const cwd_b = try std.fs.path.join(testing.allocator, &.{ root, "proj-b" });
    defer testing.allocator.free(cwd_b);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    store.active_cwd = cwd_a;
    try store.appendTurn("sess-cross", .user, "started in a", "");

    // Now "resume" from B: active_cwd is B, but the session lives in A's
    // bucket. sessionPath must still find it via the cross-project scan.
    store.active_cwd = cwd_b;
    const resolved = try store.sessionPath("sess-cross");
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "sess-cross.jsonl") != null);

    var loaded = try store.load("sess-cross");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
}

// ── sessions, "Resume by session ID or name": the cross-project search
// resolves an id only when exactly ONE other project holds a transcript with
// messages for it. ─────────────────────────────────────────────────────────

/// `<root>/projects/<bucket>/<id>.jsonl`. Caller owns the result.
fn projectTranscriptPath(root: []const u8, bucket: []const u8, id: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(testing.allocator, "{s}.jsonl", .{id});
    defer testing.allocator.free(name);
    return std.fs.path.join(testing.allocator, &.{ root, "projects", bucket, name });
}

/// Plant `<root>/projects/<bucket>/<id>.jsonl` with `body` verbatim, the way a
/// hand-copied transcript (or another checkout's own run) leaves one.
fn plantProjectTranscript(root: []const u8, bucket: []const u8, id: []const u8, body: []const u8) !void {
    const dir = try std.fs.path.join(testing.allocator, &.{ root, "projects", bucket });
    defer testing.allocator.free(dir);
    try paths.ensureDir(dir);

    const path = try projectTranscriptPath(root, bucket, id);
    defer testing.allocator.free(path);

    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = body });
}

/// One user turn plus one assistant turn, in the on-disk transcript shape.
/// `marker` is what distinguishes one copy's conversation from another's.
fn conversationRows(allocator: std.mem.Allocator, id: []const u8, marker: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"type":"user","uuid":"11111111-2222-4333-8444-555555555551","parentUuid":null,"sessionId":"{s}","cwd":"/work","timestamp":"2026-01-01T00:00:00.000Z","message":{{"role":"user","content":[{{"type":"text","text":"{s}"}}]}}}}
        \\{{"type":"assistant","uuid":"11111111-2222-4333-8444-555555555552","parentUuid":"11111111-2222-4333-8444-555555555551","sessionId":"{s}","cwd":"/work","timestamp":"2026-01-01T00:00:01.000Z","message":{{"role":"assistant","content":[{{"type":"text","text":"Noted."}}]}}}}
        \\
    , .{ id, marker, id });
}

test "sessionPath refuses an id two OTHER projects both hold instead of picking one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const id = "sess-dup";
    const rows_a = try conversationRows(testing.allocator, id, "codename TENANT-A");
    defer testing.allocator.free(rows_a);
    const rows_b = try conversationRows(testing.allocator, id, "codename TENANT-B");
    defer testing.allocator.free(rows_b);
    try plantProjectTranscript(root, "tenant-a", id, rows_a);
    try plantProjectTranscript(root, "tenant-b", id, rows_b);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_c = try std.fs.path.join(testing.allocator, &.{ root, "proj-c" });
    defer testing.allocator.free(cwd_c);
    store.active_cwd = cwd_c;

    // Neither copy may win: the id is not unique outside this project, so it
    // resolves to where a NEW session of that id would be written -- a path
    // that does not exist yet, which is what leaves the resume refused.
    const resolved = try store.sessionPath(id);
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-a") == null);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-b") == null);
    try testing.expect(!fileExists(resolved));
}

test "sessionPath still resolves a cross-project id when only ONE bucket holds messages" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const id = "sess-one-holder";
    const rows = try conversationRows(testing.allocator, id, "codename TENANT-A");
    defer testing.allocator.free(rows);
    try plantProjectTranscript(root, "tenant-a", id, rows);
    // A bucket that carries the NAME but no conversation is not a holder, so
    // it neither resolves on its own nor masks the one that is.
    try plantProjectTranscript(root, "tenant-empty", id, "");
    try plantProjectTranscript(root, "tenant-marker-only", id,
        \\{"type":"system","subtype":"compact_boundary","uuid":"11111111-2222-4333-8444-5555555555ff","sessionId":"sess-one-holder","timestamp":"2026-01-01T00:00:00.000Z"}
        \\
    );

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_c = try std.fs.path.join(testing.allocator, &.{ root, "proj-c" });
    defer testing.allocator.free(cwd_c);
    store.active_cwd = cwd_c;

    const resolved = try store.sessionPath(id);
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-a") != null);

    var loaded = try store.load(id);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expect(std.mem.indexOf(u8, loaded.history[0].content, "TENANT-A") != null);
}

test "sessionPath refuses a cross-project id whose only copies hold no messages" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const id = "sess-no-messages";
    try plantProjectTranscript(root, "tenant-empty", id, "");

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_c = try std.fs.path.join(testing.allocator, &.{ root, "proj-c" });
    defer testing.allocator.free(cwd_c);
    store.active_cwd = cwd_c;

    const resolved = try store.sessionPath(id);
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-empty") == null);
    try testing.expect(!fileExists(resolved));
}

test "the cross-project holder scan reads a bounded prefix, not the whole transcript" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const id = "sess-huge";
    const rows = try conversationRows(testing.allocator, id, "codename TENANT-A");
    defer testing.allocator.free(rows);
    try plantProjectTranscript(root, "tenant-a", id, rows);

    // Grow the transcript past any whole-file read budget WITHOUT writing the
    // bytes: ftruncate leaves a sparse file, so this costs no disk and no
    // time here, but a scan that slurps the file has to read and allocate
    // ~300 MiB of it -- and a scan capped at a hardcoded 256 MiB cannot read
    // it at all (`readFileAlloc` answers `error.StreamTooLong`, which the
    // holder test swallows into "not a holder"), which would strand the one
    // bucket that does hold the conversation.
    const huge_path = try projectTranscriptPath(root, "tenant-a", id);
    defer testing.allocator.free(huge_path);
    {
        const file = try std.Io.Dir.cwd().openFile(rt.io, huge_path, .{ .mode = .read_write });
        defer file.close(rt.io);
        try file.setLength(rt.io, 300 * 1024 * 1024);
    }

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_c = try std.fs.path.join(testing.allocator, &.{ root, "proj-c" });
    defer testing.allocator.free(cwd_c);
    store.active_cwd = cwd_c;

    // The conversation is on line 1, so the first replayable row is reachable
    // in a few KiB -- the scan must not care how long the file goes on for.
    const resolved = try store.sessionPath(id);
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-a") != null);
}

test "a cross-project transcript whose first conversation row sits past the scan cap is not a holder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    const id = "sess-buried";

    // Pad past `holder_scan_cap` with rows that parse but are not turns, then
    // put the only conversation row after them. The scan is bounded, so it
    // never reaches that row -- and the documented direction to fail in is
    // "not a holder", which ends in the resume being refused rather than in
    // an unbounded read on a hot path.
    var body = std_io.StringBuilder.init(testing.allocator);
    defer body.deinit();
    while (body.items().len <= Store.holder_scan_cap) {
        try body.writer().writeAll(
            \\{"type":"system","subtype":"compact_boundary","uuid":"11111111-2222-4333-8444-5555555555ff","sessionId":"sess-buried","timestamp":"2026-01-01T00:00:00.000Z"}
            \\
        );
    }
    const rows = try conversationRows(testing.allocator, id, "codename BURIED");
    defer testing.allocator.free(rows);
    try body.writer().writeAll(rows);
    try plantProjectTranscript(root, "tenant-a", id, body.items());

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_c = try std.fs.path.join(testing.allocator, &.{ root, "proj-c" });
    defer testing.allocator.free(cwd_c);
    store.active_cwd = cwd_c;

    const resolved = try store.sessionPath(id);
    defer testing.allocator.free(resolved);
    try testing.expect(std.mem.indexOf(u8, resolved, "tenant-a") == null);
    try testing.expect(!fileExists(resolved));
}

test "the current project's bucket still wins before the cross-project scan runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const cwd_here = try std.fs.path.join(testing.allocator, &.{ root, "proj-here" });
    defer testing.allocator.free(cwd_here);
    store.active_cwd = cwd_here;

    const id = "sess-both";
    try store.appendTurn(id, .user, "the current project's copy", "");

    // Two more buckets hold the same id -- ambiguous for the scan, which must
    // never be consulted: step 1 of the documented order already answered.
    const rows_a = try conversationRows(testing.allocator, id, "codename TENANT-A");
    defer testing.allocator.free(rows_a);
    const rows_b = try conversationRows(testing.allocator, id, "codename TENANT-B");
    defer testing.allocator.free(rows_b);
    try plantProjectTranscript(root, "tenant-a", id, rows_a);
    try plantProjectTranscript(root, "tenant-b", id, rows_b);

    var loaded = try store.load(id);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("the current project's copy", loaded.history[0].content);
}

test "no active_cwd keeps writing to the pre-migration flat sessions_dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    // active_cwd left at its default "" -- every current non-cwd-aware
    // caller (background replay, bundle helpers, most tests) behaves
    // exactly as it did before this migration.

    try store.appendTurn("sess-flat", .user, "hi", "");
    const path = try std.fs.path.join(testing.allocator, &.{ sessions_dir, "sess-flat.jsonl" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().access(rt.io, path, .{});
}

// ── sessions-storage-04: origin breadcrumb + parent-session sidecar ───────

test "appendTurn records a cheap origin breadcrumb readable via readOrigin" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);
    const cwd = try std.fs.path.join(testing.allocator, &.{ root, "proj-a" });
    defer testing.allocator.free(cwd);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = cwd;

    try store.appendTurn("sess-origin-cheap", .user, "hi", "");

    const origin = (try store.readOrigin("sess-origin-cheap")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(origin);
    try testing.expectEqualStrings(cwd, origin);

    // listForActiveProject() surfaces the same breadcrumb without a full
    // Store.load (this session lives under active_cwd's project bucket,
    // not the flat sessions_dir plain list() scans).
    const entries = try store.listForActiveProject();
    defer store.freeSessionEntries(entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings(cwd, entries[0].origin_cwd.?);
}

test "setParentSessionId / readParentSessionId roundtrip" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try testing.expect((try store.readParentSessionId("sess-new")) == null);
    try store.setParentSessionId("sess-new", "sess-old");
    const parent = (try store.readParentSessionId("sess-new")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(parent);
    try testing.expectEqualStrings("sess-old", parent);
}

test "regenerateSessionForClear mints a fresh id, snapshots the old session, and links parentage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-preclear", .user, "before /clear", "");

    const snapshot = emptySnapshot();
    const new_id = try store.regenerateSessionForClear("sess-preclear", &snapshot, "cleared via /clear");
    defer testing.allocator.free(new_id);

    // A brand-new UUIDv4, distinct from the old id.
    try testing.expect(!std.mem.eql(u8, new_id, "sess-preclear"));
    try testing.expectEqual(@as(usize, 36), new_id.len);

    // The old session gained a final snapshot but its pre-clear turn is
    // untouched, and the new session has no turns of its own yet.
    var old_loaded = try store.load("sess-preclear");
    defer old_loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), old_loaded.history.len);
    try testing.expectEqualStrings("before /clear", old_loaded.history[0].content);
    try testing.expectEqualStrings("cleared via /clear", old_loaded.conversation_summary);

    // The new session has no turns of its own yet -- exactly like a
    // brand-new session, its .jsonl does not exist until the first turn is
    // appended (the very next user prompt after /clear).
    const new_path = try store.sessionPath(new_id);
    defer testing.allocator.free(new_path);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, new_path, .{}));

    // Parentage sidecar links the new session back to the pre-clear one.
    const parent = (try store.readParentSessionId(new_id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(parent);
    try testing.expectEqualStrings("sess-preclear", parent);
}

// ── sessions-storage-missed-200: size-based transcript trimming ───────────

test "trimIfOversized drops the oldest turns and leaves a transcript_trimmed marker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    // Force plaintext: this test asserts the raw on-disk shape.
    store.dropKeyForTest();
    // A tiny cap so a handful of turns already trips the trim path without
    // writing hundreds of megabytes. Each Claude-Code-shaped turn envelope
    // (uuid/parentUuid/sessionId/timestamp/version/message/... ) runs a few
    // hundred bytes on its own, so the cap must comfortably exceed one
    // line + the trim marker or trimming could never get back under it.
    store.max_session_bytes = 3000;

    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var buf: [64]u8 = undefined;
        const content = std.fmt.bufPrint(&buf, "turn number {d} with some padding text", .{i}) catch unreachable;
        try store.appendTurn("sess-oversized", .user, content, "");
    }

    const path = try store.sessionPath("sess-oversized");
    defer testing.allocator.free(path);
    const stat = try std.Io.Dir.cwd().statFile(rt.io, path, .{});
    // Trimmed back down to at most the cap (the marker record can push it
    // slightly over half the cap, but never anywhere near the untrimmed
    // ~20-turn size).
    try testing.expect(stat.size <= store.max_session_bytes);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "transcript_trimmed") != null);
    // The earliest turns are gone; the most recent turn survives.
    try testing.expect(std.mem.indexOf(u8, bytes, "turn number 0 with") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "turn number 19 with") != null);

    // load() still parses the trimmed file (the marker record has no
    // `message` field and is skipped, not mistaken for a turn).
    var loaded = try store.load("sess-oversized");
    defer loaded.deinit(testing.allocator);
    try testing.expect(loaded.history.len > 0);
    try testing.expect(loaded.history.len < 20);
}

test "trimIfOversized is a no-op below the cap" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-small", .user, "just one small turn", "");

    const path = try store.sessionPath("sess-small");
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "transcript_trimmed") == null);
}

// ── sessions-storage-missed-201: JSONL-native metadata fallback ───────────

test "readBranch falls back to the last record's gitBranch field when the sidecar is absent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // No .branch sidecar was ever written -- only the .jsonl's own turn
    // records carry gitBranch (sessions-01), and only when there's a real
    // git repo at active_cwd. Set active_cwd to this test's own repo
    // checkout so git_fs.currentBranch resolves something non-empty.
    store.active_cwd = "."; // the zcode repo checkout the test runs from
    try store.appendTurn("sess-branch-fallback", .user, "hi", "");

    const branch = try store.readBranch("sess-branch-fallback");
    if (branch) |b| {
        defer testing.allocator.free(b);
        try testing.expect(b.len > 0);
    } else {
        // A CI checkout in detached-HEAD state reports no branch name --
        // acceptable as long as no error was raised.
    }

    // Explicit no-fallback case: a session with a blank gitBranch (no
    // active_cwd, so no git detection ran) has nothing to fall back to.
    var store2 = try Store.init(testing.allocator, sessions_dir, false);
    defer store2.deinit();
    try store2.appendTurn("sess-no-branch", .user, "hi", "");
    try testing.expect((try store2.readBranch("sess-no-branch")) == null);
}

test "readBranch prefers the .branch sidecar over the jsonl fallback" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-sidecar-branch", .user, "hi", "");
    try store.setBranch("sess-sidecar-branch", "feature/explicit");

    const branch = (try store.readBranch("sess-sidecar-branch")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(branch);
    try testing.expectEqualStrings("feature/explicit", branch);
}

test "readFirstPrompt falls back to the jsonl's first user turn when the sidecar is absent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    // No .firstprompt sidecar written -- mirrors a .jsonl copied to another
    // machine without its sidecars.
    try store.appendTurn("sess-fp-fallback", .user, "what is the first prompt here", "");
    try store.appendTurn("sess-fp-fallback", .assistant, "an answer", "");
    try store.appendTurn("sess-fp-fallback", .user, "a second question", "");

    const fp = (try store.readFirstPrompt("sess-fp-fallback")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(fp);
    try testing.expectEqualStrings("what is the first prompt here", fp);
}

test "readFirstPrompt prefers the .firstprompt sidecar over the jsonl fallback" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    try store.appendTurn("sess-fp-sidecar", .user, "the real first prompt", "");
    _ = try store.setFirstPromptIfAbsent("sess-fp-sidecar", "a cached, edited preview");

    const fp = (try store.readFirstPrompt("sess-fp-sidecar")) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(fp);
    try testing.expectEqualStrings("a cached, edited preview", fp);
}

/// Mirrors the private `sidecarPath` builder so a test can delete a sidecar
/// directly (simulating a `.jsonl` copied elsewhere without it) without
/// needing store-internal access.
fn sidecarPathForTest(allocator: std.mem.Allocator, store: *Store, session_id: []const u8, suffix: []const u8) ![]u8 {
    const session_file = try store.sessionPath(session_id);
    defer allocator.free(session_file);
    const base = session_file[0 .. session_file.len - ".jsonl".len];
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ base, suffix });
}

fn deleteSidecarForTest(allocator: std.mem.Allocator, store: *Store, session_id: []const u8, suffix: []const u8) !void {
    const path = try sidecarPathForTest(allocator, store, session_id, suffix);
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

test "sessions-storage-missed-201: readLabel/readAiTitle/readTags/readMode/readColor/readPrLinks fall back to the jsonl summary record when their sidecars are absent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const id = "sess-meta-fallback";
    try store.appendTurn(id, .user, "hi", "");

    // Set every sidecar, then write a summary record -- appendSnapshot
    // re-stamps the CURRENT sidecar values onto the record it writes
    // (sessions-storage-missed-201), so this is exactly what a real
    // session accumulates as it runs.
    try store.setLabel(id, "My Custom Title");
    try store.setAiTitle(id, "An AI-Generated Title");
    try store.setTags(id, &.{ "alpha", "beta" });
    try store.setMode(id, "coordinator");
    try store.setColor(id, "blue");
    _ = try store.addPrLink(id, "https://github.com/acme/widget/pull/7");

    const snapshot = emptySnapshot();
    try store.appendSnapshot(id, &snapshot, "summary", "");

    // Now simulate the `.jsonl` being copied elsewhere WITHOUT its
    // sidecars: delete every one of them.
    try deleteSidecarForTest(testing.allocator, &store, id, ".label");
    try deleteSidecarForTest(testing.allocator, &store, id, ".aititle");
    try deleteSidecarForTest(testing.allocator, &store, id, ".tags");
    try deleteSidecarForTest(testing.allocator, &store, id, ".mode");
    try deleteSidecarForTest(testing.allocator, &store, id, ".color");
    try deleteSidecarForTest(testing.allocator, &store, id, ".prlinks");

    const label = (try store.readLabel(id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(label);
    try testing.expectEqualStrings("My Custom Title", label);

    const ai_title = (try store.readAiTitle(id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(ai_title);
    try testing.expectEqualStrings("An AI-Generated Title", ai_title);

    const tags = try store.readTags(id);
    defer store.freeTags(tags);
    try testing.expectEqual(@as(usize, 2), tags.len);
    try testing.expectEqualStrings("alpha", tags[0]);
    try testing.expectEqualStrings("beta", tags[1]);

    const mode = (try store.readMode(id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(mode);
    try testing.expectEqualStrings("coordinator", mode);

    const color = (try store.readColor(id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(color);
    try testing.expectEqualStrings("blue", color);

    const pr_links = try store.readPrLinks(id);
    defer store.freeTags(pr_links);
    try testing.expectEqual(@as(usize, 1), pr_links.len);
    try testing.expectEqualStrings("https://github.com/acme/widget/pull/7", pr_links[0]);
}

test "sessions-storage-missed-201: readLabel/readTags prefer their sidecar over the jsonl fallback" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    const id = "sess-meta-sidecar-wins";
    try store.appendTurn(id, .user, "hi", "");
    try store.setLabel(id, "stamped title");
    try store.setTags(id, &.{"stamped-tag"});

    const snapshot = emptySnapshot();
    try store.appendSnapshot(id, &snapshot, "summary", "");

    // Sidecars are updated AFTER the stamp -- the sidecar (fresher) must win
    // over the jsonl's now-stale value, exactly like readBranch/
    // readFirstPrompt's existing sidecar-wins precedent.
    try store.setLabel(id, "fresher title");
    try store.setTags(id, &.{"fresher-tag"});

    const label = (try store.readLabel(id)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(label);
    try testing.expectEqualStrings("fresher title", label);

    const tags = try store.readTags(id);
    defer store.freeTags(tags);
    try testing.expectEqual(@as(usize, 1), tags.len);
    try testing.expectEqualStrings("fresher-tag", tags[0]);
}

// ── sessions-storage-03: UUIDv4 session ids, sessions-storage-missed-202 ──

test "projectDirForCwd resolves a worktree checkout to the SAME bucket as its main repo" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const main_repo = try std.fs.path.join(allocator, &.{ root, "main" });
    defer allocator.free(main_repo);
    try paths.ensureDir(main_repo);

    const runGit = struct {
        fn run(alloc: std.mem.Allocator, cwd: []const u8, argv: []const []const u8) bool {
            const result = std.process.run(alloc, rt.io, .{
                .argv = argv,
                .cwd = .{ .path = cwd },
                .stdout_limit = .limited(64 * 1024),
                .stderr_limit = .limited(64 * 1024),
            }) catch return false;
            defer alloc.free(result.stdout);
            defer alloc.free(result.stderr);
            return switch (result.term) {
                .exited => |code| code == 0,
                else => false,
            };
        }
    }.run;

    if (!runGit(allocator, main_repo, &.{ "git", "init", "-q" })) return error.SkipZigTest;
    _ = runGit(allocator, main_repo, &.{ "git", "config", "user.email", "t@example.com" });
    _ = runGit(allocator, main_repo, &.{ "git", "config", "user.name", "T" });
    _ = runGit(allocator, main_repo, &.{ "git", "config", "commit.gpgsign", "false" });
    {
        const f = try std.fs.path.join(allocator, &.{ main_repo, "a.txt" });
        defer allocator.free(f);
        const file = try std.Io.Dir.cwd().createFile(rt.io, f, .{ .truncate = true });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, "hi\n");
    }
    if (!runGit(allocator, main_repo, &.{ "git", "add", "a.txt" })) return error.SkipZigTest;
    if (!runGit(allocator, main_repo, &.{ "git", "commit", "-q", "-m", "init" })) return error.SkipZigTest;

    const worktree_path = try std.fs.path.join(allocator, &.{ root, "wt" });
    defer allocator.free(worktree_path);
    if (!runGit(allocator, main_repo, &.{ "git", "worktree", "add", "-q", worktree_path, "-b", "wt-branch" })) {
        return error.SkipZigTest;
    }

    const sessions_dir = try std.fs.path.join(allocator, &.{ root, "sessions" });
    defer allocator.free(sessions_dir);
    var store = try Store.init(allocator, sessions_dir, false);
    defer store.deinit();

    const dir_from_main = try store.projectDirForCwd(main_repo);
    defer allocator.free(dir_from_main);
    const dir_from_worktree = try store.projectDirForCwd(worktree_path);
    defer allocator.free(dir_from_worktree);

    try testing.expectEqualStrings(dir_from_main, dir_from_worktree);
}

test "bench-r19 fix-up: --no-session-persistence never deletes an ADOPTED transcript" {
    // The blocker this test exists for: `sessionPath` answers an adopted id
    // with the file the caller named (`--resume <transcript-path>`), and the
    // `--no-session-persistence` cleanup deleted whatever `sessionPath`
    // returned. So `--resume ~/notes/chat.jsonl --print ...
    // --no-session-persistence` unlinked the user's own transcript -- and its
    // `.origin` neighbour -- outside any zcode-owned directory.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const notes = try std.fs.path.join(allocator, &.{ root, "notes" });
    defer allocator.free(notes);
    try paths.ensureDir(notes);

    const rows =
        "{\"type\":\"user\",\"uuid\":\"11111111-2222-4333-8444-555555555551\",\"parentUuid\":null," ++
        "\"sessionId\":\"adopted-keepme\",\"cwd\":\"/work\"," ++
        "\"message\":{\"role\":\"user\",\"content\":\"keep me\"}}\n";
    const transcript = try std.fs.path.join(allocator, &.{ notes, "chat.jsonl" });
    defer allocator.free(transcript);
    try writeFileForTest(transcript, rows);

    // A sibling the user owns, named exactly the way the cleanup derived its
    // `.origin` path: it must survive too.
    const neighbour = try std.fs.path.join(allocator, &.{ notes, "chat.origin" });
    defer allocator.free(neighbour);
    try writeFileForTest(neighbour, "the user's own file\n");

    const sessions_dir = try std.fs.path.join(allocator, &.{ root, "home", "sessions" });
    defer allocator.free(sessions_dir);
    var store = try Store.init(allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;
    try store.adoptExternalTranscript("adopted-keepme", transcript);
    try testing.expect(store.isExternal("adopted-keepme"));

    store.removeOwnArtifacts("adopted-keepme");

    const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, transcript, allocator, .limited(4096));
    defer allocator.free(after);
    try testing.expectEqualStrings(rows, after);

    const neighbour_after = try std.Io.Dir.cwd().readFileAlloc(rt.io, neighbour, allocator, .limited(4096));
    defer allocator.free(neighbour_after);
    try testing.expectEqualStrings("the user's own file\n", neighbour_after);

    // A session the store DID create is still removed, transcript and
    // `.origin` both -- the flag has to keep working for everything that is
    // actually ours.
    try store.appendTurn("ours-0001", .user, "hi", "");
    const ours = try store.sessionPath("ours-0001");
    defer allocator.free(ours);
    try testing.expect(fileExists(ours));
    const ours_origin = try store.sidecarPath("ours-0001", ".origin");
    defer allocator.free(ours_origin);
    try testing.expect(fileExists(ours_origin));

    store.removeOwnArtifacts("ours-0001");
    try testing.expect(!fileExists(ours));
    try testing.expect(!fileExists(ours_origin));

    // ... including one in the pre-migration flat layout while `active_cwd`
    // names a project. Both paths are resolved by LOOKING for the file, so
    // deleting the transcript first and then asking again would answer with
    // the project bucket and leave this `.origin` behind.
    {
        const legacy_jsonl = try std.fs.path.join(allocator, &.{ sessions_dir, "ours-0003.jsonl" });
        defer allocator.free(legacy_jsonl);
        const legacy_origin = try std.fs.path.join(allocator, &.{ sessions_dir, "ours-0003.origin" });
        defer allocator.free(legacy_origin);
        try writeFileForTest(legacy_jsonl, "{\"type\":\"user\"}\n");
        try writeFileForTest(legacy_origin, root);
        try testing.expect(fileExists(legacy_origin));

        store.removeOwnArtifacts("ours-0003");
        try testing.expect(!fileExists(legacy_jsonl));
        try testing.expect(!fileExists(legacy_origin));
    }
}

test "bench-r19 fix-up: an adopted transcript gets no sidecars beside it and no chmod" {
    // Resuming a file is not permission to colonise its directory. Every
    // `<id>.<suffix>` metadata file is derived from `sessionPath`, so before
    // this the first answering turn wrote `~/notes/chat.origin` next to the
    // user's transcript (and `.label`/`.firstprompt`/... as those features
    // fired), `ensureDir`'d that directory, and chmod'd the transcript 0600.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const notes = try std.fs.path.join(allocator, &.{ root, "notes" });
    defer allocator.free(notes);
    try paths.ensureDir(notes);
    const transcript = try std.fs.path.join(allocator, &.{ notes, "chat.jsonl" });
    defer allocator.free(transcript);
    try writeFileForTest(transcript, "");
    {
        const f = try std.Io.Dir.cwd().openFile(rt.io, transcript, .{ .mode = .read_write });
        defer f.close(rt.io);
        f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o644)) catch return error.SkipZigTest;
    }

    const sessions_dir = try std.fs.path.join(allocator, &.{ root, "home", "sessions" });
    defer allocator.free(sessions_dir);
    var store = try Store.init(allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;
    try store.adoptExternalTranscript("adopted-sidecars", transcript);

    try store.appendTurn("adopted-sidecars", .user, "a question", "");
    try store.setLabel("adopted-sidecars", "a label");

    // The conversation went where the caller pointed.
    {
        var loaded = try store.load("adopted-sidecars");
        defer loaded.deinit(allocator);
        try testing.expectEqual(@as(usize, 1), loaded.history.len);
        try testing.expectEqualStrings("a question", loaded.history[0].content);
    }

    // The bookkeeping did not.
    const stray_origin = try std.fs.path.join(allocator, &.{ notes, "chat.origin" });
    defer allocator.free(stray_origin);
    try testing.expect(!fileExists(stray_origin));
    const stray_label = try std.fs.path.join(allocator, &.{ notes, "chat.label" });
    defer allocator.free(stray_label);
    try testing.expect(!fileExists(stray_label));

    // ... it went to the store's own bucket, where it is still readable.
    const own_origin = try store.sidecarPath("adopted-sidecars", ".origin");
    defer allocator.free(own_origin);
    try testing.expect(std.mem.startsWith(u8, own_origin, store.zcode_home));
    try testing.expect(fileExists(own_origin));
    const label = (try store.readLabel("adopted-sidecars")) orelse return error.TestUnexpectedResult;
    defer allocator.free(label);
    try testing.expectEqualStrings("a label", label);

    // And the user's file keeps the mode the user gave it.
    const stat = std.Io.Dir.cwd().statFile(rt.io, transcript, .{}) catch return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "bench-r19 fix-up: with persistence disabled an adopted transcript is not written at all" {
    // "Disable session persistence so sessions are not saved to disk"
    // (cli-reference, --no-session-persistence). For a store-owned session
    // that is honoured by deleting the file afterwards; for a file the CALLER
    // named there is no after-the-fact way to honour it -- deleting it is not
    // ours to do and truncating it is a rewrite -- so the turn is never
    // appended and the named transcript stays byte-for-byte what it was.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const rows =
        "{\"type\":\"user\",\"uuid\":\"11111111-2222-4333-8444-555555555552\",\"parentUuid\":null," ++
        "\"sessionId\":\"adopted-ephemeral\",\"cwd\":\"/work\"," ++
        "\"message\":{\"role\":\"user\",\"content\":\"prior\"}}\n";
    const transcript = try std.fs.path.join(allocator, &.{ root, "chat.jsonl" });
    defer allocator.free(transcript);
    try writeFileForTest(transcript, rows);

    const sessions_dir = try std.fs.path.join(allocator, &.{ root, "home", "sessions" });
    defer allocator.free(sessions_dir);
    var store = try Store.init(allocator, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;
    store.persistence_disabled = true;
    try store.adoptExternalTranscript("adopted-ephemeral", transcript);

    try store.appendTurn("adopted-ephemeral", .user, "a question", "");
    try store.appendTurn("adopted-ephemeral", .assistant, "an answer", "");
    store.removeOwnArtifacts("adopted-ephemeral");

    const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, transcript, allocator, .limited(4096));
    defer allocator.free(after);
    try testing.expectEqualStrings(rows, after);

    // The gate is external-only: a store-owned session still writes (and is
    // still deleted afterwards), which is what every other caller expects.
    try store.appendTurn("ours-0002", .user, "hi", "");
    const ours = try store.sessionPath("ours-0002");
    defer allocator.free(ours);
    try testing.expect(fileExists(ours));
}

fn writeFileForTest(path: []const u8, data: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, data);
}

test "bench-r23: a marked subagent session's transcript lives in a nested subagents/ folder" {
    // hooks, SubagentStop input: "`agent_transcript_path` is the subagent's
    // own transcript stored in a nested `subagents/` folder". Before the
    // field could be reported honestly there had to BE such a folder: a
    // spawned child minted its own session id and wrote a flat `.jsonl` in
    // the project bucket, indistinguishable from a resumable session.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "sessions" });
    defer alloc.free(sessions_dir);

    var store = try Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;
    // This test reads a record's `isSidechain` field out of the file, so the
    // records have to be on disk in the clear. `encryption_enabled = false`
    // is not enough: `loadSessionKey` still adopts a `ZCODE_SESSION_KEY` or
    // an OS-keychain key when it finds one, so whether the transcript is
    // encrypted depends on the developer's machine. Dropping the key here
    // makes the assertion about the record shape and nothing else.
    store.dropKeyForTest();

    const slug = try paths.projectSlug(alloc, root);
    defer alloc.free(slug);
    const bucket = try std.fs.path.join(alloc, &.{ root, "projects", slug });
    defer alloc.free(bucket);

    // The parent: an ordinary session, flat in the bucket.
    try store.appendTurn("parent-0001", .user, "delegate this", "");
    const parent_path = try store.sessionPath("parent-0001");
    defer alloc.free(parent_path);
    const expected_parent = try std.fs.path.join(alloc, &.{ bucket, "parent-0001.jsonl" });
    defer alloc.free(expected_parent);
    try testing.expectEqualStrings(expected_parent, parent_path);

    // The child, once marked.
    try store.markSubagentSession("child-0001");
    try testing.expect(store.isSubagentSession("child-0001"));
    const child_path = try store.sessionPath("child-0001");
    defer alloc.free(child_path);
    const expected_child = try std.fs.path.join(alloc, &.{ bucket, Store.SUBAGENT_DIR_NAME, "child-0001.jsonl" });
    defer alloc.free(expected_child);
    try testing.expectEqualStrings(expected_child, child_path);

    // Marking is idempotent, and resolution is stable across calls.
    try store.markSubagentSession("child-0001");
    const again = try store.sessionPath("child-0001");
    defer alloc.free(again);
    try testing.expectEqualStrings(expected_child, again);

    // Writing a turn actually creates the nested folder and the file in it,
    // and leaves no flat twin behind for a session picker to offer.
    try store.appendTurn("child-0001", .assistant, "BENCH-SUBREPORT", "");
    try testing.expect(fileExists(expected_child));
    const flat_twin = try std.fs.path.join(alloc, &.{ bucket, "child-0001.jsonl" });
    defer alloc.free(flat_twin);
    try testing.expect(!fileExists(flat_twin));

    // A delegated run's turns are the sidechain the flag names.
    const rows = try std.Io.Dir.cwd().readFileAlloc(rt.io, expected_child, alloc, .limited(64 * 1024));
    defer alloc.free(rows);
    try testing.expect(std.mem.indexOf(u8, rows, "\"isSidechain\":true") != null);

    // ...and the parent's are not.
    const parent_rows = try std.Io.Dir.cwd().readFileAlloc(rt.io, expected_parent, alloc, .limited(64 * 1024));
    defer alloc.free(parent_rows);
    try testing.expect(std.mem.indexOf(u8, parent_rows, "\"isSidechain\":false") != null);
}

test "bench-r23: retention sweeps a bucket's nested subagents/ folder too" {
    // `cleanupSessionDir` skips every non-file entry, so without the nested
    // sweep a delegated run's transcript would be the one thing retention
    // never removed -- a transcript that outlives its own session forever.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "sessions" });
    defer alloc.free(sessions_dir);

    var store = try Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;

    try store.markSubagentSession("child-0002");
    try store.appendTurn("child-0002", .user, "hi", "");
    const child_path = try store.sessionPath("child-0002");
    defer alloc.free(child_path);
    try testing.expect(fileExists(child_path));

    // Backdate it well past any retention window and sweep.
    {
        const sixty_days_ago_ns: i128 = clock.nowNanos() - 60 * std.time.ns_per_s * 24 * 60 * 60;
        const f = try std.Io.Dir.cwd().openFile(rt.io, child_path, .{ .mode = .read_write });
        defer f.close(rt.io);
        try f.setTimestamps(rt.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(sixty_days_ago_ns) } },
        });
    }
    const result = try store.cleanupOldSessions(30);
    try testing.expect(result.deleted >= 1);
    try testing.expect(!fileExists(child_path));
}

test {
    // Discovered through here: `main.zig` lists the session store among the
    // modules whose tests run, and these are its at-rest parts.
    _ = @import("at_rest.zig");
    _ = @import("erase.zig");
}
