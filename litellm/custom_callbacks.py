"""LiteLLM proxy hook: enforce the per-alias token cap.

`litellm_params.max_tokens` in config.yaml is only a DEFAULT: a client that sends a larger max_tokens wins (measured 2026-11-22: alias `memory`
configured with 2000 kept generating past 2600 tokens when the client asked for 20000). This hook clamps whatever the client sends to the alias's cap
and applies the cap when the client sends nothing. CAPS must equal the max_tokens values in config.yaml (tests/litellm_caps_test.sh checks that).
Registered in config.yaml: litellm_settings.callbacks: custom_callbacks.proxy_handler_instance (file lives next to config.yaml, mounted as a directory)."""
from litellm.integrations.custom_logger import CustomLogger

CAPS = {"fast": 4096, "memory": 2000, "review": 16000, "code": 8192}


def clamp(data: dict) -> dict:
    cap = CAPS.get(data.get("model"))
    if cap is None:
        return data
    given = False
    for key in ("max_tokens", "max_completion_tokens"):
        v = data.get(key)
        if v is not None:
            given = True
            if isinstance(v, int) and v > cap:
                data[key] = cap
    if not given:
        data["max_tokens"] = cap
    return data


class TokenCapHandler(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        return clamp(data)


proxy_handler_instance = TokenCapHandler()
