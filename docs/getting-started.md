# Getting started

## 1. Install

There is no published release yet, so the only install path today is building
from source. You need **Zig 0.17.1** (`zig version`); 0.15 and 0.16 cannot
build the tree.

```bash
git clone https://github.com/Softorize/zcode
cd zcode
zig build -Doptimize=ReleaseSafe --prefix ~/.local
~/.local/bin/zcode version
```

If `~/.local/bin` is on your `PATH`, the command is just `zcode`.

> **macOS:** when you later re-install over an existing binary, `rm -f` the
> destination first. Overwriting in place can invalidate the ad-hoc code
> signature and the next run is SIGKILLed with no output at all (exit 137).

A one-line installer (`install.sh`) and `zcode update` / `zcode install` are
already implemented and will work the moment the first tag is published; they
download from GitHub release assets, which do not exist yet.

## 2. Provision a provider key

Keys live in the OS keychain (macOS Keychain, or the Secret Service on Linux),
not in a config file. Where no keychain is usable, zcode falls back to its own
file store under `~/.zcode` and warns; `keychain_require_os_backend = true`
refuses that.


```bash
zcode keychain set anthropic <your-key>
zcode keychain list
```

Supported providers: `openai`, `openai-compatible`, `anthropic`, `gemini`,
`deepseek`, `groq`, `openrouter`, `azure`. Run `zcode keychain` for the full
subcommand list, and see [Providers](reference/providers.md) for each one's
environment variables.

Running your own OpenAI-compatible server on your network needs no key at all:

```bash
export OPENAI_COMPAT_BASE_URL=http://vllm.your-lan.local:8080/v1
zcode --provider openai-compatible --model your-model-id
```

Resolution order at runtime is **environment variable** (e.g.
`ANTHROPIC_API_KEY`) → **keychain entry** → **plaintext config**. A key left in
plaintext config produces a startup warning; move it to the keychain to
silence it.

No key at all? Everything below works against the deterministic mock provider:

```bash
zcode --provider mock --model mock-agent exec --json "check repo status"
```

## 3. First prompt

Interactive session (this is the default with no arguments):

```bash
zcode
```

One-shot:

```bash
zcode run "list the Zig files under src/"
```

Inside a session, `/help` lists the commands, `/help keys` the keyboard
reference, `/status` the resolved provider, model and policy. The full
catalogue is in the [slash-command reference](reference/slash-commands.md).

## 4. Headless and scripted use

```bash
# single JSON object on stdout
zcode exec --json "summarize this repository" | jq .

# headless one-shot, text/json/stream-json
zcode --print --output-format json "what changed on this branch?"

# bounded: cap tool rounds and spend
zcode --print --max-turns 8 --max-budget-usd 0.50 "fix the failing test"

# constrain the shape of the answer
zcode --print --output-format json --json-schema @schema.json "extract the TODOs"
```

`--print` is the headless gate. Note that `-p` is **`--provider`** in zcode,
not `--print`; there is no short alias for `--print`.

Exit codes: `0` success, `1` runtime error, `2` invalid configuration, flags or
arguments (and strict-mode violations), `130` interrupted.

For CI, `--strict` makes a denied or blocked tool action a non-zero exit.

## 5. Shell completion

```bash
zcode completion zsh  > ~/.zfunc/_zcode
zcode completion bash > ~/.local/share/bash-completion/completions/zcode
zcode completion fish > ~/.config/fish/completions/zcode.fish
```

## 6. Check the installation

```bash
zcode doctor                # general installation health
zcode doctor enterprise     # managed-policy checks (add --json)
zcode config show           # the resolved config, secrets redacted
zcode config path           # every file zcode reads, in precedence order
zcode --list-env            # every environment variable zcode reads
```

## Where to next

- Already have a `~/.claude` setup?
  [Coming from Claude Code](guides/coming-from-claude-code.md).
- Tuning what the agent may do:
  [Permissions and sandboxing](guides/permissions-and-sandbox.md).
- Config files and precedence: [Configuration](reference/configuration.md).
- Something broken: [Troubleshooting](troubleshooting.md).
