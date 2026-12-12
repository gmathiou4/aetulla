#!/usr/bin/env bash
# Idempotent Ollama model pull. Required models block install completion;
# optional models are offered but skippable.
set -euo pipefail

# chat + memory model (thinking is turned off by the kit) and the embedder
REQUIRED_MODELS=("${LLM_MODEL:-qwen3:8b}" "${EMBED_MODEL:-nomic-embed-text}")

model_present() {
    # `ollama list` shows untagged pulls with an implicit ":latest" suffix
    # (e.g. "nomic-embed-text" pulled with no tag shows as
    # "nomic-embed-text:latest") — check both forms, fixed-string exact match.
    local model="$1"
    local names
    names=$(ollama list 2>/dev/null | awk '{print $1}')
    grep -qFx "$model" <<<"$names" || grep -qFx "${model}:latest" <<<"$names"
}

pull_if_missing() {
    local model="$1"
    if model_present "$model"; then
        echo "✓ ${model} already present, skipping"
    else
        echo "→ pulling ${model} ..."
        ollama pull "$model"
    fi
}

echo "=== Required models ==="
for m in "${REQUIRED_MODELS[@]}"; do
    pull_if_missing "$m"
done

echo ""
echo "=== Verifying required models present ==="
missing=0
for m in "${REQUIRED_MODELS[@]}"; do
    if ! model_present "$m"; then
        echo "✗ MISSING: ${m}"
        missing=1
    fi
done
if [[ "$missing" -eq 1 ]]; then
    echo "ERROR: required models missing after pull attempt." >&2
    exit 1
fi
echo "✓ all required models present"
