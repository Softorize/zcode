#!/usr/bin/env bash
# bot_common.sh - shared by the AI bot scripts in scripts/github/. Source it.
#
# The bot workflows are split in two jobs. The MODEL job checks out with
# persist-credentials: false, holds a read-only token it never hands on, and
# runs zcode through `zcode_model` below. The POST job holds the write token,
# runs no model, and posts what the model job wrote. This file is the model
# job's half of that contract.
#
# Why: the model reads attacker-written text (issue bodies, comments, PR
# diffs). Before the split, the checkout persisted the job's
# issues/pull-requests write token into .git/config, the model's read-only
# Read tool could quote that file into its reply, and the reply was posted
# publicly. A token the model cannot reach cannot be leaked.

# Read-only tools only: no shell, no file writes, no web fetches (which could
# carry data out), and the read-only sandbox profile on top.
# shellcheck disable=SC2054 # the comma list is ONE --tools value
ZCODE_BOT_FLAGS=(--tools Read,Grep,Glob,GitDiff,GitLog --sandbox read-only)

# zcode_model <zcode argv...>: run zcode with PATH, HOME, the provider key and
# zcode's own provider/model/agent/keychain-backend settings -- and nothing
# else. In
# particular no GH_TOKEN/GITHUB_TOKEN and none of the ACTIONS_* runtime or
# OIDC request tokens a step can inherit.
zcode_model() {
  local keep=(PATH="$PATH" HOME="$HOME" TERM=dumb LANG=C.UTF-8)
  local v
  for v in OPENAI_API_KEY ANTHROPIC_API_KEY ZCODE_PROVIDER ZCODE_MODEL ZCODE_AGENT ZCODE_KEYCHAIN_BACKEND; do
    if [[ -n "${!v:-}" ]]; then
      keep+=("$v=${!v}")
    fi
  done
  env -i "${keep[@]}" "$@"
}

# zcode_bot_cmd <bin>: print nothing, fill the BOT_CMD array with the zcode
# invocation prefix (binary, provider/model/agent overrides, read-only flags).
zcode_bot_cmd() {
  BOT_CMD=("$1")
  if [[ -n "${ZCODE_PROVIDER:-}" ]]; then
    BOT_CMD+=(--provider "${ZCODE_PROVIDER}")
  fi
  if [[ -n "${ZCODE_MODEL:-}" ]]; then
    BOT_CMD+=(--model "${ZCODE_MODEL}")
  fi
  if [[ -n "${ZCODE_AGENT:-}" ]]; then
    BOT_CMD+=(--agent "${ZCODE_AGENT}")
  fi
  BOT_CMD+=("${ZCODE_BOT_FLAGS[@]}")
}

# require_model_output <text>: a reply that is a model error is a failure,
# never something to post. zcode exits non-zero on a failed model call; this
# also catches the text form.
require_model_output() {
  case "$1" in
    "" | "Model error:"*)
      echo "zcode produced no usable output: ${1:-<empty>}" >&2
      return 1
      ;;
  esac
}

# truncate_for_github <file>: GitHub rejects comment and issue bodies over
# 65536 characters.
truncate_for_github() {
  local f="$1"
  if [[ "$(wc -c <"$f")" -gt 60000 ]]; then
    head -c 60000 "$f" >"$f.tmp"
    printf '\n\n_(truncated)_\n' >>"$f.tmp"
    mv "$f.tmp" "$f"
  fi
}
