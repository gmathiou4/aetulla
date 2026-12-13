"""Aetulla: only local, non-browser-cross-site callers may use the OpenMemory API (Y-161).

The API has no authentication, so two headers are checked on every HTTP and websocket request:
- Host: its name must be one of the local names. This stops DNS rebinding (a web page whose own
  domain is re-pointed at 127.0.0.1).
- Origin: browsers add it to every cross-site write. Our callers send none. A request that carries one
  must come from this API's own address (the /docs page) or be listed.
MEM0_ALLOWED_HOSTS (names, comma-separated) and MEM0_ALLOWED_ORIGINS (full origins) extend the lists.
Plain ASGI, so streaming responses (MCP over SSE) are not buffered.
"""
import os
from urllib.parse import urlsplit

LOCAL_HOSTS = ("localhost", "127.0.0.1", "::1", "mem0", "host.docker.internal")


def _listed(name):
    return {item.strip().lower().rstrip("/") for item in os.environ.get(name, "").split(",") if item.strip()}


def _hostname(netloc):
    try:
        return urlsplit("//" + netloc).hostname or ""
    except ValueError:
        return ""


class LocalOnly:
    def __init__(self, app):
        self.app = app
        self.hosts = set(LOCAL_HOSTS) | _listed("MEM0_ALLOWED_HOSTS")
        self.origins = _listed("MEM0_ALLOWED_ORIGINS")

    def refusal(self, headers):
        """-> None if the request may pass, else what was wrong."""
        values = {b"host": [], b"origin": []}
        for name, value in headers:
            if name.lower() in values:
                values[name.lower()].append(value.decode("latin-1").strip().lower())
        hosts, origins = values[b"host"], values[b"origin"]
        if len(hosts) != 1 or _hostname(hosts[0]) not in self.hosts:
            return "Host not allowed"
        if any(o != f"http://{hosts[0]}" and o not in self.origins for o in origins):
            return "Origin not allowed"
        return None

    async def __call__(self, scope, receive, send):
        if scope["type"] in ("http", "websocket"):
            why = self.refusal(scope["headers"])
            if why:
                if scope["type"] == "websocket":
                    await send({"type": "websocket.close", "code": 1008})
                    return
                body = ('{"detail":"%s"}' % why).encode()
                await send({"type": "http.response.start", "status": 403,
                            "headers": [(b"content-type", b"application/json"),
                                        (b"content-length", str(len(body)).encode())]})
                await send({"type": "http.response.body", "body": body})
                return
        await self.app(scope, receive, send)
