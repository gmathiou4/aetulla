# Contains two lines of the mem0ai library (https://github.com/mem0ai/mem0), which this script
# replaces when the mem0 image is built. Licensed under the Apache License, Version 2.0:
# see LICENSE and NOTICE.
#
# Modified by Aetulla (2026):
# - A model that is already local is not pulled again.
# - Direct Ollama chat calls send think:false.
"""Applied at image build (Dockerfile.mem0) to mem0's Ollama provider. Fails the build if upstream no longer matches.

1. _ensure_model_exists (llm + embedder) compared model.get("name"), which ollama-py >= 0.4 does not set, so EVERY
   client start pulled every model: memory could not start offline, and a local-only (derived) model never started.
2. generate_response sent no `think`, so a thinking model spent its tokens on thinking and returned unparsable JSON.
   ollama-py 0.4.8's Client.chat has no `think` argument, so the same /api/chat request is sent with it added.

Usage: python3 patch_mem0_ollama.py [MEM0_PACKAGE_DIR]
"""
import pathlib
import sys

OLD_CHECK = 'if not any(model.get("name") == self.config.model for model in local_models):'
NEW_CHECK = ('if not any((model.get("model") or model.get("name")) in (self.config.model, f"{self.config.model}:latest")\n'
             '                   for model in local_models):')
OLD_CHAT = "response = self.client.chat(**params)"
NEW_CHAT = ('import ollama\n\n'
            '        response = self.client._request(ollama.ChatResponse, "POST", "/api/chat",\n'
            '                                        json={**params, "think": False, "stream": False})')


def sub(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"patch_mem0_ollama: {path.name}: expected exactly one match for {old!r}, found {text.count(old)}")
    path.write_text(text.replace(old, new))


def main(argv):
    if argv:
        root = pathlib.Path(argv[0])
    else:
        import mem0
        import ollama

        if not hasattr(ollama.Client, "_request"):
            sys.exit("patch_mem0_ollama: ollama.Client._request is gone")
        root = pathlib.Path(mem0.__file__).parent
    for rel in ("llms/ollama.py", "embeddings/ollama.py"):
        sub(root / rel, OLD_CHECK, NEW_CHECK)
    sub(root / "llms/ollama.py", OLD_CHAT, NEW_CHAT)
    print("patch_mem0_ollama: applied")


if __name__ == "__main__":
    main(sys.argv[1:])
