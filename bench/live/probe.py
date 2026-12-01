"""Endpoint capability probes for the live tier.

Three questions, answered with metadata-only requests before any task runs:

1. ``health()``       -- is the endpoint up?  ``GET /health``.
2. ``models()``       -- does it serve the model id we were asked for?
                         ``GET /v1/models``.
3. ``anthropic_api()``-- does it ALSO serve the Anthropic Messages API
                         (``POST /v1/messages``)?  That is what decides whether
                         the reference leg can run on the same model.

The first two are pure metadata, which is all the endpoint owner's privacy
rules allow as a health check.  The third has to send a prompt, so it sends the
smallest possible one of our own making ("Say OK."), reads only the response
*shape*, and stores nothing.
"""

import json
import urllib.error
import urllib.request

from adapters import origin

# The endpoint is shared and can be slow to start a long prompt, so every
# timeout here is generous rather than tight.
HEALTH_TIMEOUT = 10
MODELS_TIMEOUT = 15
MESSAGES_TIMEOUT = 120


def _get(url, timeout):
    request = urllib.request.Request(url, method="GET")
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.status, response.read()


def health(base_url):
    """``(ok, detail)`` for ``GET <origin>/health``."""
    url = origin(base_url) + "/health"
    try:
        status, _ = _get(url, HEALTH_TIMEOUT)
    except urllib.error.HTTPError as exc:
        return False, "health: HTTP %d" % exc.code
    except (urllib.error.URLError, OSError) as exc:
        return False, "health: unreachable (%s)" % exc
    if status != 200:
        return False, "health: HTTP %d" % status
    return True, "health: 200"


def models(base_url, model):
    """``(ok, detail, ids)`` for ``GET <origin>/v1/models``."""
    url = origin(base_url) + "/v1/models"
    try:
        status, body = _get(url, MODELS_TIMEOUT)
    except urllib.error.HTTPError as exc:
        return False, "models: HTTP %d" % exc.code, []
    except (urllib.error.URLError, OSError) as exc:
        return False, "models: unreachable (%s)" % exc, []
    try:
        ids = [entry.get("id") for entry in json.loads(body).get("data", [])]
    except (ValueError, AttributeError):
        return False, "models: HTTP %d, unparseable body" % status, []
    if model not in ids:
        return False, "models: %r not served (served: %s)" % (model, ", ".join(
            str(one) for one in ids)), ids
    return True, "models: %r served" % model, ids


def anthropic_api(base_url, model):
    """Does the endpoint serve ``POST /v1/messages``?  ``(ok, detail)``.

    A vLLM server usually speaks only the OpenAI-compatible API, in which case
    the reference CLI -- which is an Anthropic SDK client -- cannot reach this
    model at all and its leg is skipped with a clear reason.  Some builds do
    serve both, and then both harnesses can be compared on the same model.

    The probe sends a 4-token prompt of our own and inspects only the shape of
    the reply (``type == "message"`` with a ``content`` array).  Nothing from
    the response is stored.
    """
    url = origin(base_url) + "/v1/messages"
    payload = json.dumps(
        {
            "model": model,
            "max_tokens": 16,
            "messages": [{"role": "user", "content": "Say OK."}],
        }
    ).encode()
    request = urllib.request.Request(
        url,
        data=payload,
        headers={
            "Content-Type": "application/json",
            "anthropic-version": "2023-06-01",
            "x-api-key": "none",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=MESSAGES_TIMEOUT) as response:
            body = response.read()
            status = response.status
    except urllib.error.HTTPError as exc:
        return False, "POST /v1/messages: HTTP %d" % exc.code
    except (urllib.error.URLError, OSError) as exc:
        return False, "POST /v1/messages: unreachable (%s)" % exc
    if status != 200:
        return False, "POST /v1/messages: HTTP %d" % status
    try:
        parsed = json.loads(body)
    except ValueError:
        return False, "POST /v1/messages: 200 but unparseable body"
    if parsed.get("type") != "message" or not isinstance(
        parsed.get("content"), list
    ):
        return False, "POST /v1/messages: 200 but not an Anthropic message envelope"
    return True, "POST /v1/messages: 200, Anthropic message envelope"


def all_probes(base_url, model, want_reference):
    """Run the probes the requested legs need.  Returns a dict."""
    out = {}
    out["health_ok"], out["health_detail"] = health(base_url)
    out["models_ok"], out["models_detail"], _ = models(base_url, model)
    if want_reference and out["health_ok"]:
        out["anthropic_ok"], out["anthropic_detail"] = anthropic_api(base_url, model)
    else:
        out["anthropic_ok"] = None
        out["anthropic_detail"] = "not probed"
    return out
