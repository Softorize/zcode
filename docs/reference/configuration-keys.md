# Accepted configuration keys

Generated from `zcode config schema` by `scripts/generate_docs_reference.sh`.
Do not edit by hand -- `scripts/ci/check_docs_commands.sh` fails CI when this
file and the binary disagree.

This page is the complete list of keys `config.toml` and the in-session `/config set`
accept; unknown keys are reported as a warning and ignored. For what the keys
*mean*, which file to put them in, and the precedence between files, see
[Configuration](configuration.md).

| Key | Type | Allowed values |
| --- | --- | --- |
| `default_provider` | string | any |
| `default_model` | string | any |
| `available_models` | string | any |
| `enforce_available_models` | boolean | any |
| `fallback_provider` | string | any |
| `fallback_model` | string | any |
| `small_fast_model` | string | any |
| `prompt_cache_ttl` | string | `5m`, `1h` |
| `provider_api_key` | string | any |
| `provider_base_url` | string | any |
| `local_base_url` | string | any |
| `fallback_provider_api_key` | string | any |
| `fallback_provider_base_url` | string | any |
| `provider_timeout_ms` | integer | any |
| `provider_retry_count` | integer | any |
| `profile` | string | any |
| `approval_mode` | string | `default`, `tiered-auto`, `manual`, `strict`, `acceptEdits`, `plan`, `bypassPermissions`, `dontAsk`, `auto` |
| `default_mode` | string | `auto` |
| `sandbox` | string | `workspace-write`, `read-only`, `no-network`, `danger-full-access`, `none` |
| `interactive_streaming` | boolean | any |
| `intent_reprompt_enabled` | boolean | any |
| `ui_fullscreen` | boolean | any |
| `ui_alt_screen` | boolean | any |
| `ui_spinner` | boolean | any |
| `ui_thinking_summary` | boolean | any |
| `ui_brief_mode` | boolean | any |
| `ui_vim_mode` | boolean | any |
| `ui_auto_mode_opt_in_seen` | boolean | any |
| `skip_dangerous_mode_permission_prompt` | boolean | any |
| `ui_idle_return_never_ask` | boolean | any |
| `ui_density` | string | `full`, `clean` |
| `ui_leader_key` | string | any |
| `ui_show_top_bar` | boolean | any |
| `ui_mouse_capture` | boolean | any |
| `ui_legacy_banner` | boolean | any |
| `ui_legacy_footer` | boolean | any |
| `ui_legacy_transcript` | boolean | any |
| `ui_show_shortcuts_panel` | boolean | any |
| `ui_prompt_label` | string | any |
| `ui_transcript_max_lines` | integer | any |
| `ui_show_scroll_hint` | boolean | any |
| `ui_bottom_margin_rows` | integer | any |
| `ui_line_spacing` | integer | any |
| `ui_color_enabled` | boolean | any |
| `ui_theme` | string | any |
| `ui_highlight_links` | boolean | any |
| `ui_highlight_paths` | boolean | any |
| `ui_color_lists` | boolean | any |
| `ui_highlight_code_blocks` | boolean | any |
| `ui_status_show_workspace` | boolean | any |
| `ui_status_show_model` | boolean | any |
| `ui_status_show_safety` | boolean | any |
| `ui_status_show_tokens` | boolean | any |
| `ui_status_show_hint` | boolean | any |
| `control_plane_url` | string | any |
| `control_plane_token` | string | any |
| `control_plane_policy_sync` | boolean | any |
| `control_plane_policy_verify_hash` | boolean | any |
| `control_plane_managed_settings_sync` | boolean | any |
| `control_plane_managed_settings_verify_hash` | boolean | any |
| `control_plane_bundle_pubkey` | string | any |
| `control_plane_policy_sync_required` | boolean | any |
| `cloud_telemetry_opt_in` | boolean | any |
| `plugin_marketplace_allowlist` | string | any |
| `plugin_marketplace_blocklist` | string | any |
| `plugin_marketplace_managed_only` | boolean | any |
| `egress_allowlist` | string | any |
| `egress_denylist` | string | any |
| `egress_allow_private_network_plaintext` | boolean | any |
| `egress_allow_unix_sockets` | boolean | any |
| `egress_http_proxy_port` | integer | any |
| `egress_socks_proxy_port` | integer | any |
| `model_context_window` | integer | any |
| `reserved_output_tokens` | integer | any |
| `reserved_reasoning_tokens` | integer | any |
| `instruction_file_cap_bytes` | integer | any |
| `instruction_total_cap_bytes` | integer | any |
| `instruction_imports_enabled` | boolean | any |
| `instruction_import_max_depth` | integer | any |
| `prompt_cache_hints_enabled` | boolean | any |
| `feature_kill_switches` | string | any |
| `preferred_notif_channel` | string | `auto`, `iterm2`, `iterm2_with_bell`, `kitty`, `ghostty`, `terminal_bell`, `notifications_disabled` |
| `output_style` | string | any |
| `append_system_prompt` | string | any |
| `append_subagent_system_prompt` | string | any |
| `max_history_turns` | integer | any |
| `max_tool_rounds` | integer | any |
| `max_budget_usd` | number | any |
| `max_structured_output_retries` | integer | any |
| `tool_output_artifact_threshold_bytes` | integer | any |
| `mcp_tool_bridge_enabled` | boolean | any |
| `browser_bridge_enabled` | boolean | any |
| `browser_bridge_port` | integer | any |
| `api_profile` | string | `read-only`, `readonly`, `editor`, `full` |
| `api_role` | string | `none`, `viewer`, `auditor`, `editor`, `owner` |
| `api_auth_required` | boolean | any |
| `api_bearer_token` | string | any |
| `api_oidc_issuer` | string | any |
| `api_oidc_audience` | string | any |
| `api_oidc_hs256_secret` | string | any |
| `api_oidc_jwks_json` | string | any |
| `api_oidc_jwks_file` | string | any |
| `api_oidc_jwks_url` | string | any |
| `api_oidc_jwks_cache_ttl_seconds` | integer | any |
| `update_require_signature` | boolean | any |
| `update_pinned_version` | string | any |
| `session_encryption_enabled` | boolean | any |
| `keychain_require_os_backend` | boolean | any |
| `privacy_redact_prompt_bodies` | boolean | any |
| `audit_fail_closed` | boolean | any |
| `session_retention_days` | integer | any |
| `audit_retention_days` | integer | any |
| `tool_limit_cpu_seconds` | integer | any |
| `tool_limit_memory_mb` | integer | any |
| `tool_limit_processes` | integer | any |
| `tool_limit_open_files` | integer | any |
| `preprocessor_enabled` | boolean | any |
| `preprocessor_provider` | string | any |
| `preprocessor_model` | string | any |
| `preprocessor_base_url` | string | any |
| `preprocessor_max_output_tokens` | integer | any |
| `preprocessor_api_key` | string | any |
| `preferred_language` | string | any |
| `language` | string | any |
| `auto_memory_enabled` | boolean | any |
| `auto_memory_directory` | string | any |
| `auto_dream_enabled` | boolean | any |
| `auto_dream_min_hours` | integer | any |
| `auto_dream_min_sessions` | integer | any |
| `spinner_tips_enabled` | boolean | any |
| `spinner_tips_custom` | string | any |
| `spinner_tips_exclude_default` | boolean | any |
| `reasoning_effort` | string | `auto`, `low`, `medium`, `high`, `xhigh`, `max`, `ultracode` |
| `max_effort_level` | string | `low`, `medium`, `high`, `xhigh`, `max` |

134 keys accepted.
