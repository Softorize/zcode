# GDPR Data Processing Addendum (zcode)

> **Applies to:** zcode releases after 0.12.117 (the first with
> `zcode session delete`). Check `zcode version` against this line before
> relying on the commands below; 0.12.117 and earlier lack the erasure
> commands and store some of the files listed here in plaintext.

zcode is a desktop/CLI tool executed on the user's machine. It does
not, by default, process personal data on behalf of a controller
other than the user themselves. Enterprise deployments that ship
zcode to end users may, however, need to document its data handling
as part of a broader DPA.

This file is a template. Negotiate the final contractual terms with
your legal team; the technical facts below are accurate for the zcode
versions named in the header. `docs/compliance/DATA_FLOW.md` lists every
file zcode writes, with its protection.

## 1. Definitions

"Controller", "Processor", "Data Subject", "Personal Data",
"Processing", "Sub-processor", and "Supervisory Authority" carry the
meanings assigned in Article 4 of the EU General Data Protection
Regulation (Regulation 2016/679) and in equivalent UK GDPR.

## 2. Categories of data

zcode processes the following categories of data **on the user's own
machine**:

- **Prompts and responses** entered by the user into the model, and the
  output of the tools the model runs (file contents, command output).
- **Session metadata**: session IDs, timestamps, working-directory paths,
  git branch names, tool call names, tool outcomes, token counts and cost.
- **Audit-log entries**: event types, timestamps, the OS user name and host
  name of every entry, and the lengths and SHA-256 digests of prompt,
  response, tool-argument and tool-output text. The text itself is logged only
  with `privacy_redact_prompt_bodies = false` (the default is `true`), with
  secrets that match known patterns redacted (see `docs/security/AUDIT_LOG.md`).
- **Environment data**: OS name and version, terminal capabilities,
  zcode version, git commit of zcode binary.

zcode records the OS user name, host name and working-directory paths in
its local audit log, and sends the working directory to the configured model
provider with every request. It does **not** collect email addresses, IP
addresses, geolocation or behavioural telemetry, and sends nothing to a
control plane unless the operator configures `control_plane_url` and turns
on `cloud_telemetry_opt_in`, `control_plane_policy_sync` or
`control_plane_managed_settings_sync`.

## 3. Where data is stored

- **On-device**: the zcode home, `~/.zcode/` (owner-only, 0700). Session
  transcripts, the prompt history, title and first-prompt sidecars and
  checkpoints are encrypted at rest by default (AES-256-GCM,
  `session_encryption_enabled = true`). Not encrypted: the audit log;
  share bundles (deliberate copies for sharing); large tool output and
  spilled shell output, which the model reads back through its file tools;
  the session-memory notes the model edits. Those are 0600 files in
  0700 directories and are erased with their session (section 5).
  Plaintext left by older releases is sealed by the first run of a release
  named in the header, except transcript records written while no key
  existed, which are never rewritten in place.
- **Keys**: the session key and provider API keys are kept in the OS
  keychain (macOS login keychain, or the Secret Service on Linux). Where
  no OS keychain is usable, they fall back to an encrypted file store whose
  key sits beside it under `~/.zcode/`, which protects them only as well
  as the file permissions do; zcode warns when this happens, `zcode doctor
  enterprise` reports it, and `keychain_require_os_backend = true`
  (lockable by managed config) forbids it.
- **Remote**: only when `control_plane_url` is configured. The
  endpoint, retention, and DPIA for that surface are the
  deploying organization's responsibility.
- **Third-party model providers**: prompts sent to the configured
  LLM provider traverse their TLS endpoints. The provider is a
  sub-processor under this framing; the deploying organization is
  responsible for selecting providers compliant with their
  residency requirements.

## 4. Retention

- Sessions: `session_retention_days` default 0 (kept indefinitely);
  configurable up to 3650 days. When set, the startup sweep removes each
  expired session with every file belonging to it, and prompt-history
  lines, cost-log lines, spilled tool output and share bundles older than
  the same window.
- Audit log: `audit_retention_days`, default 90, rotated daily.
- Keychain secrets: no automatic expiry. `zcode session rotate-key --yes`
  makes a new session key current for everything written afterwards and
  keeps the previous keys, so existing sessions stay readable; rotation is
  key hygiene, not erasure.

## 5. Data subject rights

Because zcode data lives on the user's device and (optionally)
their configured control plane:

- **Access**: `zcode session list --all-projects`, then
  `zcode session export <id>` (or `zcode session export <id> md`), and
  `zcode audit verify` for the audit log.
- **Portability**: `zcode session export <id>` prints the session as a
  single JSON object (`session_id`, `conversation_summary`, `history`,
  `snapshot`). The export is plaintext. If any record of the session cannot
  be decrypted or has been tampered with, export fails with exit code 1 and
  says which; `--allow-partial` exports the readable records only.
- **Rectification**: zcode has no in-place editing of past conversation
  records. With encryption on they are also bound to their session and
  position, so a record that was altered, copied in from another session,
  reordered or removed from the middle makes the session refuse to load
  (records cut from the very start or end are not detectable this way). Delete the session (below) and, if needed, re-create the
  corrected content.
- **Erasure**:
  - one session: `zcode session delete <id> --yes`. It removes the
    transcript and all sidecars, checkpoints, tool output and spilled
    shell output, session-memory notes, the cost record, share bundles
    made from the session, and the prompt-history lines typed in that
    session's project that match one of its prompts or fall within the
    span of its turns;
  - everything for a project: `zcode project purge <path> --yes`
    (all of the above for every session of the project, all of the
    project's prompt-history lines, and the project's own `.zcode/`);
  - by age: `zcode session delete --older-than <days> --yes`;
  - everything: `zcode session delete --all --yes`.

  A session open in another zcode process is refused rather than
  half-deleted. **The audit log is not edited** by any of these: it is
  HMAC-chained, so removing entries would break verification. By default it
  holds no prompt or response text. Where an operator set
  `privacy_redact_prompt_bodies = false`, or an older release (0.12.117 and
  earlier logged bodies by default) wrote the entries, the text stays until it
  expires (`audit_retention_days`); deleting a whole day's
  `~/.zcode/logs/audit-<day>.jsonl` erases it at the cost of that day's audit
  evidence. Each erasure command records a `data_erasure` event. Copies a user exported or
  shared outside `~/.zcode/` are theirs to delete.
- **Objection / restriction**: disable `cloud_telemetry_opt_in`,
  `control_plane_policy_sync` and `control_plane_managed_settings_sync`.

## 6. Security of processing

See `docs/compliance/DATA_FLOW.md`, `docs/security/VERIFY_RELEASE.md`,
`docs/security/AUDIT_LOG.md`, and `docs/security/SANDBOXING.md` for the
technical and organizational measures applied at storage, supply chain,
audit, and isolation layers.

## 7. Sub-processors

Sub-processors vary per deployment because the LLM provider and
control-plane endpoint are operator-selected. Maintain your own
list of engaged sub-processors. Beyond those, zcode itself sends data to:

- **DuckDuckGo** (`api.duckduckgo.com`): the query text of every built-in
  WebSearch tool call.
- **Any web host the model fetches** with the WebFetch tool, subject to
  `egress_allowlist` / `egress_denylist`.

zcode's own project vendors (not in the data path of a running zcode):
GitHub for code hosting, Sigstore for signing, Apple for notarization.

## 8. Breach notification

Report suspected breaches via the channel in `SECURITY.md`.
