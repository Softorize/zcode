# Providers

zcode speaks to one model provider at a time, named by `default_provider` in
`config.toml` or `--provider` / `-p` on the command line. The adapters are:

| Provider | Wire protocol | API key env | Base URL env |
| --- | --- | --- | --- |
| `anthropic` | Anthropic Messages | `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` | `ANTHROPIC_BASE_URL` |
| `openai` | OpenAI chat completions | `OPENAI_API_KEY` | `OPENAI_BASE_URL` |
| `openai-compatible` | OpenAI chat completions | `OPENAI_COMPAT_API_KEY` (optional) | `OPENAI_COMPAT_BASE_URL` |
| `gemini` | Google generative language | `GEMINI_API_KEY` | `GEMINI_BASE_URL` |
| `deepseek` | OpenAI chat completions | `DEEPSEEK_API_KEY` | `DEEPSEEK_BASE_URL` |
| `groq` | OpenAI chat completions | `GROQ_API_KEY` | `GROQ_BASE_URL` |
| `openrouter` | OpenAI chat completions | `OPENROUTER_API_KEY` | `OPENROUTER_BASE_URL` |
| `azure` / `azure-openai` | Azure OpenAI | `AZURE_OPENAI_API_KEY` | — (`azure_*` config keys) |
| `local` / `ollama` | Ollama `/api/chat` | — | `OLLAMA_BASE_URL` |
| `mock` | none (deterministic, offline) | — | — |

`provider_base_url` in config wins over a base URL from the environment — the
config key is the explicit choice and the variable is its fallback, so exporting
one cannot silently redirect a run that already names its endpoint in
`config.toml`. For `local` / `ollama`, `local_base_url` comes ahead of both.
(`zcode doctor`'s `provider_base_url` check does not yet know that third key —
it reports the first two.)
`zcode --list-env` prints every variable zcode reads, with the current value and
secrets redacted.

---

## `openai-compatible`: a server on your own network

Use this provider for an OpenAI-compatible server you run yourself — vLLM,
llama.cpp's `llama-server`, LM Studio, SGLang, TGI's OpenAI route, or a gateway
in front of them. It speaks the same `/v1/chat/completions` protocol as
`openai`, with three differences that matter for an on-prem deployment.

```bash
export OPENAI_COMPAT_BASE_URL=http://vllm.your-lan.local:8080/v1
zcode --provider openai-compatible --model your-model-id
```

or, persistently:

```toml
# ~/.zcode/config.toml
default_provider = "openai-compatible"
default_model = "your-model-id"
provider_base_url = "http://vllm.your-lan.local:8080/v1"
```

### 1. Plain HTTP is allowed, but only to your own machine or network

Every other provider requires `https://`, because plaintext HTTP puts the
`Authorization` header and the whole prompt body in front of anything on the
path. On a private network with no TLS terminator that requirement is what
forces people into an SSH tunnel or a loopback forwarder, so
`openai-compatible` permits `http://` — and only when the host is genuinely
local:

| Destination | Plain HTTP |
| --- | --- |
| `127.0.0.0/8`, `::1` | allowed |
| RFC1918: `10/8`, `172.16/12`, `192.168/16` | allowed |
| IPv6 unique-local `fc00::/7`, link-local `fe80::/10` | allowed |
| A name (`vllm.local`, `nas.internal`) that **resolves** to one of the above | allowed |
| A public address, or a name that resolves to one | **refused** |
| A name that does not resolve at all | **refused** |
| `169.254.0.0/16`, `100.64.0.0/10`, `0.0.0.0/8`, `fd00:ec2::254` | **refused** |

The decision is made on the **resolved address**, never on the spelling of the
host, which is the only way it can be sound. `http://192.168.1.50@evil.example`
has an authority of `evil.example`; `http://localhost.evil.example` is an
ordinary public name; `http://0x7f.1` and `http://2130706433` are both
`127.0.0.1` to libc. Each of those is resolved and then classified, so the
first two are refused and the last two are treated as the loopback addresses
they are. `.local` names go through the system resolver, so mDNS works the same
way it does for `curl` and `ping`.

The name rows above are specific to the provider transport, because resolving a
name is only worth anything if the connection is then held to the answer. Where
zcode cannot pin — `http_request`, the MCP WebSocket transports, the updater —
plain HTTP still needs an IP literal or `localhost`, since those callers hand
the URL to `curl` or `std.http.Client` and a second lookup could land somewhere
else entirely.

The last row is refused on purpose even though those ranges are not routable:
`169.254.169.254` (AWS IMDS), `169.254.170.2` (ECS task roles),
`100.100.100.200` (Alibaba Cloud) and `fd00:ec2::254` (AWS over IPv6) are the
cloud instance metadata services, and a provider base URL is never one of them.
IPv4 link-local as a whole stays refused for that reason; a host on a real
network gets its address from DHCP and lands in RFC1918.

When a host answers with both a private and a public address — which an
ordinary home or office IPv6 network does routinely — zcode uses the private
one and **pins the connection to it** (`curl --resolve`), so the request cannot
quietly take the public route the permission was never granted for. For the
same reason a plain-HTTP LAN request **does not follow redirects** at all: a
3xx would send the next request, `Authorization` header included, to a host
nothing classified. The chat-completions endpoints this grant exists for do not
redirect. Every other provider request follows a redirect only within the same
origin (scheme, host and port) -- a local MCP server's `/mcp` -> `/mcp/` still
works -- and fails with `RedirectRefused` for any other, so the API key and the
prompt are never re-sent to a host the base URL did not name.

A plain-HTTP request also **ignores your proxy variables**. `http_proxy`,
`https_proxy` and `ALL_PROXY` are normally set on an on-prem enterprise
machine, and with any of them `curl` stops resolving the host at all: it
connects to the proxy and asks it for the absolute URI, so the `--resolve` pin
is never consulted and the `Authorization` header and prompt body cross
whatever network the proxy sits on. zcode writes `noproxy = "*"` for these
requests, which is right either way — a LAN or loopback endpoint is reachable
directly by definition. **`https://` requests are untouched and still go
through your proxy**, since they are confidential and authenticated end to end
whoever forwards them. If your on-prem server is only reachable *through* a
proxy, then it is not on a network you were granted plaintext for: put TLS in
front of it and use an `https://` URL.

HTTPS is unaffected and still works everywhere, for this provider and all the
others. If your endpoint crosses anything you do not control, put TLS in front
of it rather than reaching for this provider.

> The `openai` provider does **not** get this grant. Pointing
> `OPENAI_BASE_URL` at an `http://` URL still fails, so turning the grant on is
> always a deliberate choice of provider.
>
> `local` / `ollama` carries the same grant, for a LAN Ollama host. There is
> also a global `egress_allow_private_network_plaintext = true` config key that
> extends it to every provider; prefer naming `openai-compatible` instead,
> since the key is far broader than the problem.

**For fleet administrators.** The grant is a property of the adapter, so
setting `egress_allow_private_network_plaintext = false` in managed config
does not revoke it — the key only *adds* the grant to providers that do not
have it, and the same has always been true of `local` / `ollama`. What does
constrain these providers is `egress_allowlist`: it is evaluated for every
provider request whatever the scheme, so listing only the hosts a fleet may
reach refuses an on-prem endpoint that is not among them.
`egress_denylist` refuses a named host outright, ahead of the allowlist.

### 2. No API key is required

vLLM, llama.cpp and LM Studio ignore the `Authorization` header unless started
with `--api-key`, so this provider does not require one: with
`OPENAI_COMPAT_API_KEY` unset it sends the placeholder `none`, which is what
the OpenAI SDK users of these servers pass. Set `OPENAI_COMPAT_API_KEY` (or
`zcode keychain set openai-compatible <key>`) when your server or gateway does
check it, and that value is used instead.

### 3. The base URL works with or without `/v1`

Every published example of these servers writes the base URL **with** the
version segment — `http://host:8080/v1` is what vLLM prints and what the OpenAI
SDK expects — while zcode appends `/v1/chat/completions` itself. Both spellings
are accepted and mean the same endpoint:

```
http://host:8080/v1   ->  http://host:8080/v1/chat/completions
http://host:8080      ->  http://host:8080/v1/chat/completions
https://gw/openai/v1  ->  https://gw/openai/v1/chat/completions
```

A trailing slash, and surrounding whitespace from a shell export, are also
tolerated. A gateway path prefix is preserved; only a final `/v1` segment is
removed.

### The model id and the context window

Neither `openai-compatible` nor `openai` pointed at a custom base URL ships a
built-in model list — the model is whatever you loaded, and inventing `gpt-4.1`
would offer something that cannot exist on your server. The id comes from
`--model` / `default_model` and is sent verbatim.

Discovery reads `GET /v1/models`, unauthenticated, and takes every id the
server lists from `data[].id`. The ids are **not** filtered by name: a
heuristic that knows OpenAI's own catalog cannot place a name you gave your
own weights, so `zephyr-9.9-flash` is as valid as `gpt-4.1`. Unknown fields
anywhere in the body are ignored, so a server that adds one does not cost you
your model list. The name filter applies to `api.openai.com` only, where it
prunes the embedding, audio, image and moderation models out of a long
catalog.

One listing contributes at most 64 models, as it does for every provider. When
a listing is longer than that — a proxy passing OpenAI's own catalog through,
a gateway fronting hundreds of models — the entries that look like chat models
take the slots first, whichever endpoint answered, so the cap drops embedding,
audio, image and moderation padding before it drops something you could run.
Beyond 64 chat-shaped entries the listing is truncated in server order.

Each entry's context window is read from the first of these it carries, which
is ordered so the window the server is **actually serving** beats the model's
nominal one:

| field | server |
| --- | --- |
| `max_model_len` | vLLM — the `--max-model-len` it started with |
| `loaded_context_length` | LM Studio — the window the loaded copy has |
| `context_length` | OpenRouter, llama.cpp-shaped servers |
| `context_window` | gateways that spell it this way |
| `max_context_length` | LM Studio — the model's nominal window |
| `top_provider.context_length` | OpenRouter's per-route block |
| `meta.n_ctx` | llama.cpp — the context it was launched with |
| `meta.n_ctx_train` | llama.cpp — what the weights were trained at |

A value that is not a positive whole number of tokens — a string, a negative, a
zero, a fraction — is not read, and nor is one larger than any server serves
(the bound is 64Mi tokens, three orders of magnitude above the longest real
window). An endpoint is not trusted to set the session's budget without limit:
the number it reports is multiplied out when the prompt is built.

An entry carrying none of them keeps the 128,000-token adapter fallback, which
is marked as a guess and never displaces a configured window. Ollama's
OpenAI-compatible `/v1/models` is in that group: it publishes the id and
nothing about the context, so there is no served window to read and the
configured number stands. (The `local` / `ollama` provider reads Ollama's own
`/api/tags`, which carries no context length either.)

The discovered window is what the session runs on: it drives the
auto-compaction threshold, the context meter and `modelUsage.contextWindow`,
in an interactive session and in a `--print` run alike. A session on an
endpoint reporting `max_model_len: 262144` therefore gets 262,144 rather than
the 200,000-token default, and one served with `--max-model-len 32768` gets
32,768 rather than over-committing the request.

The one window that is refused is a discovered one too small to hold what the
config already reserves (`reserved_output_tokens + reserved_reasoning_tokens`,
18,432 by default). Applying it would leave the turn loop with no input budget
at all, so the previous window is kept and the refusal is logged. Lower the
`reserved_*` keys to run against an endpoint that really does serve that
little.

Set the window yourself only when discovery cannot see the real limit — a
gateway or proxy that enforces a ceiling it does not advertise:

```toml
model_context_window = 32000
```

Written in a config file, that number **outranks** what the server reports, in
both directions. The 200,000-token default does not: an installation that
never names the key keeps using whatever the endpoint says.
`CLAUDE_CODE_MAX_CONTEXT_TOKENS` is the environment form and outranks both.

A discovery failure is reported **once per session**, naming the reason, and
only when it genuinely failed — the endpoint was unreachable, or answered
something that is not an OpenAI model list (a proxy error page, an auth
error). A listing that parsed but named no usable model is not a failure and
says nothing; the run continues on the configured model and window.
Set `ZCODE_DISABLE_CONTEXT_WINDOW_DISCOVERY=1` to skip the startup
`/v1/models` probe entirely.

### Reasoning models

A reply whose `content` is empty but which carries `reasoning_content` — GLM,
DeepSeek-R1, Qwen3-thinking — is not an empty answer: the reasoning text is
used as the answer on the non-streaming path, and on the streaming path it is
recorded as the turn's reasoning so the agent loop reports "model produced
internal reasoning but no visible answer" instead of burning its
empty-response retries. Reasoning deltas are deliberately kept out of the
visible transcript while real content is arriving.

If replies look short or empty, raise `max_output_tokens`: a reasoning model
can spend an entire small budget before producing any content.

### Timeouts

The request timeout floor for this provider is 10 minutes, matching `local`. A
self-hosted model loads weights on its first request and generates on hardware
nobody sized for latency, and a 60-second ceiling turns every cold start into a
transport error.

---

## Diagnosing a refused base URL

`Provider URL refused by egress policy` (`error.UrlPolicyDenied`) comes from the
egress chokepoint, before any connection is made. Run:

```bash
zcode doctor
```

The `provider_base_url` check names the URL a run would actually use, which
source it came from (`provider_base_url` in config, or the provider's base-URL
environment variable as its fallback — in that precedence), and what
its host resolves to — so it can tell you that your `.local` name resolves to a
public address, or does not resolve at all, or that the URL is fine and the
*provider* is the one without the grant:

```
PASS provider_base_url: OPENAI_COMPAT_BASE_URL is plain HTTP and permitted
     because 'vllm.your-lan.local' is a private network address:
     http://vllm.your-lan.local:8080/v1
```

```
FAIL provider_base_url: provider_base_url is plain HTTP to '192.168.1.50'
     (a private network address), which provider 'openai' does not permit --
     use the `openai-compatible` provider for an on-prem OpenAI server:
     http://192.168.1.50:8080/v1
```

Other causes of the same error: an `egress_allowlist` that does not list the
host, an `egress_denylist` that does, or a host inside a blocked range. The
doctor line distinguishes all of them.

## Verifying it against your own server

`scripts/ci/live_openai_compatible_smoke.sh` is the opt-in end-to-end check.
It skips when no endpoint is configured, so it is safe to run anywhere:

```sh
zig build
ZCODE_LIVE_COMPAT_BASE_URL=http://vllm.your-lan.local:8080/v1 \
ZCODE_LIVE_COMPAT_MODEL=your-model-id \
ZCODE_LIVE_COMPAT_REQUIRED=1 \
  bash scripts/ci/live_openai_compatible_smoke.sh
```

It asserts that `zcode doctor` permits the base URL, that both URL spellings
discover the model and its real context window, and that the `openai` provider
still refuses the same plain-HTTP URL. It sends no prompt — every request it
makes is metadata (`GET /v1/models`) — so it is cheap against a shared server.
The endpoint comes from the environment and is never written into the
repository.

## Where this is implemented

- `src/core/private_net.zig` — the address classification and the resolver.
  Every tricky host form has a test here.
- `src/core/egress.zig` — the policy decision and the connection pin.
- `src/providers/openai.zig` — the `Flavor` that separates `openai` from
  `openai-compatible`.
- `src/core/enterprise_doctor.zig` — the `provider_base_url` check.
