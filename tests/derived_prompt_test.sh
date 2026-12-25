#!/usr/bin/env bash
# apply_derived() in lib/apply.sh: its question and result texts fit any derived model.
set -u
root=$(cd "$(dirname "$0")/.." && pwd) || exit 1
T=$(mktemp -d "${TMPDIR:-/tmp}/derived_prompt.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT

# shellcheck source=/dev/null
source "$root/lib/apply.sh"

# only what is outside apply_derived is faked; defined after sourcing so they replace the real helpers
confirm() { printf '%s\n' "$1" >> "$T/question"; return "$CONFIRM_RC"; }
ollama() { return 0; }
curl() { return 0; }
env_get() { echo "$3"; }
ollama_url() { echo "http://127.0.0.1:11434"; }
res_add() { printf '%s\n' "$*" >> "$T/results"; }
ok() { :; }
bad() { :; }

AET_ROOT=$T
AET_LOG=$T/log
AET_MODELFILES=$T
AET_MODELS_TODO=$T/todo
echo 'PARAMETER num_ctx 4096' > "$T/demo.Modelfile"
echo 'DERIVED|demo|base' > "$AET_MODELS_TODO"

fail=0
check() { # check NAME COMMAND...
    local name=$1; shift
    "$@" || { echo "FAIL $name"; fail=1; }
}
has() { grep -q -- "$1" "$2"; }
lacks() { ! grep -qE 'Hermes|23 GB' "$1"; }

: > "$T/question"; : > "$T/results"
CONFIRM_RC=1; apply_derived > "$T/out" 2>&1
check declined-asks has 're-create demo from base' "$T/question"
check declined-skips has 'skipped re-create not confirmed' "$T/results"
check declined-question-neutral lacks "$T/question"
check declined-result-neutral lacks "$T/results"

: > "$T/question"; : > "$T/results"
CONFIRM_RC=0; apply_derived > "$T/out" 2>&1
check confirmed-asks has 're-create demo from base' "$T/question"
check confirmed-question-neutral lacks "$T/question"
check confirmed-result-neutral lacks "$T/results"
check failure-names-the-model has 'fix before using demo' "$T/results"

[[ $fail -eq 0 ]] && echo "derived prompt: all checks passed"
exit "$fail"
