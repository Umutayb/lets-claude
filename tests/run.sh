#!/usr/bin/env bash
# lets-claude tests: every path that needs no real model server, against
# tests/mock-server.py, with a throwaway HOME. Runs the script with the bash
# given as $BASH_UNDER_TEST (default: /bin/bash, macOS's 3.2 where present).
#   tests/run.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SH="${BASH_UNDER_TEST:-/bin/bash}"
T="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/lets-claude-test.XXXXXX")" && pwd -P)"
STATE="${T}/state"; mkdir -p "${STATE}" "${T}/home" "${T}/fakebin"
fail=0; n=0

# a stand-in `claude`: --help lists two options, a launch prints its arguments
cat > "${T}/fakebin/claude" <<'EOF'
#!/bin/sh
[ "$1" = --help ] && { echo "  -p, --print   print"; echo "  --resume      resume"; exit 0; }
echo "claude $*"
EOF
chmod +x "${T}/fakebin/claude"
BASEPATH="${T}/fakebin:$(dirname "$(command -v python3)"):/usr/bin:/bin"

python3 "${ROOT}/tests/mock-server.py" "${STATE}" > "${T}/port" 2>/dev/null &
SRV=$!
trap 'kill ${SRV} 2>/dev/null; rm -rf "${T}"' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "${T}/port" ] && break; sleep 0.2; done
PORT="$(cat "${T}/port")"
URL="http://127.0.0.1:${PORT}"

# lc [args]: the script in a clean environment; LETS_CLAUDE_* and
# CLAUDE_CODE_MAX_OUTPUT_TOKENS set by the caller pass through
lc() {
    local v pass=()
    for v in LETS_CLAUDE_ENDPOINTS LETS_CLAUDE_TOKEN LETS_CLAUDE_MODEL CLAUDE_CODE_MAX_OUTPUT_TOKENS; do
        [ -z "${!v:-}" ] || pass+=("${v}=${!v}")
    done
    env -i HOME="${T}/home" PATH="${PATH_UNDER_TEST:-${BASEPATH}}" SHELL=/bin/zsh TMPDIR="${T}" \
        LETS_CLAUDE_UPDATE_GITHUB_API="${URL}" LETS_CLAUDE_UPDATE_GITHUB_RAW="${URL}" \
        ${pass[@]+"${pass[@]}"} "${SH}" "${LC_SCRIPT:-${ROOT}/lets-claude}" "$@" 2>&1
}
check() {  # check <name> <output> <expected substring>...
    local name="$1" out="$2" want; shift 2; n=$((n + 1))
    for want in "$@"; do
        case "${out}" in *"${want}"*) ;; *) echo "FAIL  ${name}: missing '${want}'"; printf '%s\n' "${out}" | sed 's/^/        /'; fail=1; return ;; esac
    done
    echo "ok    ${name}"
}
check_not() {  # check_not <name> <output> <unwanted substring>
    n=$((n + 1))
    case "$2" in *"$3"*) echo "FAIL  $1: has '$3'"; printf '%s\n' "$2" | sed 's/^/        /'; fail=1 ;; *) echo "ok    $1" ;; esac
}
models() { printf '%s' "$1" > "${STATE}/models.json"; }

# --- help, version, no config
check "help"       "$(lc --help)" "lets-claude setup" "--dry-run" "Env overrides"
check "version"    "$(lc --version)" "lets-claude dev"
check "no config"  "$(lc --dry-run)" "no configuration found"

# --- endpoint normalization: no scheme, a trailing /v1
models '{"data":[{"id":"m1","max_model_len":131072}]}'
check "normalize"  "$(LETS_CLAUDE_ENDPOINTS="127.0.0.1:${PORT}/v1" lc --dry-run)" "ANTHROPIC_BASE_URL=${URL}"$'\n'

# --- the window partition
check "partition 128k" "$(lc --url "${URL}" --dry-run)" \
    "CLAUDE_CODE_MAX_CONTEXT_TOKENS=98304" "CLAUDE_CODE_MAX_OUTPUT_TOKENS=32768" "claude --model m1"
models '{"data":[{"id":"small","max_model_len":32768}]}'
check "partition 32k (cap a quarter)" "$(lc --url "${URL}" --dry-run)" \
    "CLAUDE_CODE_MAX_CONTEXT_TOKENS=24576" "CLAUDE_CODE_MAX_OUTPUT_TOKENS=8192"
check "output cap pinned" "$(lc --url "${URL}" --output-cap 4096 --dry-run)" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=28672"
check "output cap from env" "$(CLAUDE_CODE_MAX_OUTPUT_TOKENS="16384" lc --url "${URL}" --dry-run)" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=16384"
check "output cap too big" "$(lc --url "${URL}" --output-cap 32768 --dry-run)" "leaves no room for input"
check "context not a number" "$(lc --url "${URL}" --context lots --dry-run)" "CONTEXT must be a number"
check "context override" "$(lc --url "${URL}" --context 65536 --dry-run)" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=49152"

# --- model choice
models '{"data":[{"id":"a","max_model_len":8192},{"id":"b","max_model_len":65536}]}'
check "pinned model's own window" "$(lc --url "${URL}" --model b --dry-run)" "claude --model b" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=49152"
check "first model by default" "$(lc --url "${URL}" --dry-run)" "claude --model a" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=6144"
check "unlisted pinned model" "$(lc --url "${URL}" --model zz --dry-run)" "does not list zz" "claude --model zz"
models '{"data":[{"id":"base","max_model_len":40000,"root":"/m/Base-7B"},{"id":"ad","parent":"base","root":"/l/ad"}]}'
check "LoRA adapter gets its base's window" "$(lc --url "${URL}" --model ad --dry-run)" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=30000" "model: ad (base)"
check "served name shows its root" "$(lc --url "${URL}" --dry-run)" "model: base (Base-7B)"
models '{"data":[{"id":"g"}]}'
out="$(lc --url "${URL}" --dry-run)"
check "no window reported" "${out}" "does not report the context window"
check_not "no window: no context pin" "${out}" "CLAUDE_CODE_MAX_CONTEXT_TOKENS"
check "gateway context_length" "$(models '{"data":[{"id":"g","context_length":20000}]}'; lc --url "${URL}" --dry-run)" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=15000"
check "passthrough args" "$(lc --url "${URL}" -p hello --resume --dry-run)" "claude --model g -p hello --resume"
check "launch execs claude" "$(lc --url "${URL}" -p hi)" "claude --model g -p hi"

# --- probe errors
echo secret > "${STATE}/token"
check "401 named" "$(LETS_CLAUDE_TOKEN="wrong" lc --url "${URL}" --dry-run)" "HTTP 401: token rejected"
check "right token" "$(LETS_CLAUDE_TOKEN="secret" lc --url "${URL}" --dry-run)" "claude --model g"
rm -f "${STATE}/token"
check "404 named" "$(lc --url "${URL}/nope" --dry-run)" "HTTP 404: no /v1/models here"
check "refused, with hints" "$(LETS_CLAUDE_ENDPOINTS="http://127.0.0.1:9" lc --dry-run)" "connection refused" "hints:"
check "first reachable wins" "$(LETS_CLAUDE_ENDPOINTS="http://127.0.0.1:9 ${URL}" lc --dry-run)" "ANTHROPIC_BASE_URL=${URL}"

# --- setup (answers piped): endpoint, token, install choice, PATH line, probe
models '{"data":[{"id":"m1","max_model_len":131072}]}'
out="$(printf '127.0.0.1:%s\n\n1\ny\ny\n' "${PORT}" | lc setup)"
check "setup" "${out}" "Using: ${URL}" "installed ${T}/home/.local/bin/lets-claude" "PATH line appended" \
    "reachable: ${URL}" "/v1/messages: answers" "All set"
check "setup wrote the config" "$(cat "${T}/home/.config/lets-claude/config")" "ENDPOINTS=\"${URL}\"" 'TOKEN="dummy-key"' 'MODEL=""'
check "setup wrote the PATH line" "$(cat "${T}/home/.zshrc")" 'export PATH="$HOME/.local/bin:$PATH"'
check "config mode 600" "$(stat -f %Lp "${T}/home/.config/lets-claude/config" 2>/dev/null || stat -c %a "${T}/home/.config/lets-claude/config")" "600"
check "launch from config" "$(lc --dry-run)" "ANTHROPIC_BASE_URL=${URL}"
sed -i.bak 's/^OUTPUT_CAP=""/OUTPUT_CAP="8192"/' "${T}/home/.config/lets-claude/config"
printf '%s\n\n\n' "${URL}" | lc setup > /dev/null
check "re-run setup keeps pins" "$(cat "${T}/home/.config/lets-claude/config")" 'OUTPUT_CAP="8192"'
echo 501 > "${STATE}/messages"
check "setup: no /v1/messages" "$(printf '%s\n\n\ny\n' "${URL}" | lc setup)" "/v1/messages: HTTP 501: the server does not serve the Anthropic Messages API here — server says: POST /v1/messages is not supported by the Rust frontend yet. Set VLLM_USE_RUST_FRONTEND=0"
rm -f "${STATE}/messages"
check "setup: missing claude, non-interactive" "$(PATH_UNDER_TEST="$(dirname "$(command -v python3)"):/usr/bin:/bin" lc setup < /dev/null)" \
    "Claude Code (the 'claude' command) is not installed" "claude.ai/install.sh"

# --- presets
models '{"data":[{"id":"x","max_model_len":16384},{"id":"y","max_model_len":262144}]}'
out="$(printf '%s\n\ny\n' "${URL}" | lc setup preset gw)"
check "preset setup" "${out}" "saved ${T}/home/.config/lets-claude/presets/gw" "reachable" "/v1/messages: answers" "lets-claude --gw"
check "preset pins the model in use when several are listed" "$(cat "${T}/home/.config/lets-claude/presets/gw")" 'MODEL="x"'
check "presets list" "$(lc presets)" "lets-claude --gw" "model: x"
sed -i.bak 's/^MODEL="x"/MODEL="y"/' "${T}/home/.config/lets-claude/presets/gw"
check "--<preset>" "$(lc --gw --dry-run)" "(preset gw)" "claude --model y" "CLAUDE_CODE_MAX_CONTEXT_TOKENS=229376"
check "--preset <name>" "$(lc --preset gw --dry-run)" "claude --model y"
check "config's pins don't leak into a preset" "$(lc --gw --dry-run)" "CLAUDE_CODE_MAX_OUTPUT_TOKENS=32768"
check "unknown preset" "$(lc --preset nope --dry-run)" "no preset named 'nope' (saved: gw)"
check "reserved preset name" "$(printf '' | lc setup preset model)" "--model is already a lets-claude option"
check "claude option as preset name" "$(printf '' | lc setup preset print)" "--print is a Claude Code option"
check "unknown --flag passes through" "$(lc --resume --dry-run)" "claude --model x --resume"

# --- install and update
out="$(lc install --dir "${T}/bin2")"
check "install --dir" "${out}" "installed ${T}/bin2/lets-claude (dev)" "not on your PATH yet"
check "install again" "$(lc install --dir "${T}/bin2")" "already installed"
check "install over the copy on PATH" "$(PATH_UNDER_TEST="${T}/bin2:${BASEPATH}" LC_SCRIPT="${ROOT}/lets-claude" lc install)" "already installed: ${T}/bin2/lets-claude"
cp "${ROOT}/lets-claude" "${STATE}/script"
out="$(PATH_UNDER_TEST="${T}/bin2:${BASEPATH}" lc update)"
check "update installs main, stamped" "${out}" "updated ${T}/bin2/lets-claude: dev -> main-abc1234"
check "updated copy says its version" "$(PATH_UNDER_TEST="${T}/bin2:${BASEPATH}" LC_SCRIPT="${T}/bin2/lets-claude" lc --version)" "lets-claude main-abc1234"
check "update again" "$(PATH_UNDER_TEST="${T}/bin2:${BASEPATH}" lc update)" "already up to date (main-abc1234)"
echo "not a script" > "${STATE}/script"
check "update refuses a broken download" "$(LC_SCRIPT="${T}/bin2/lets-claude" PATH_UNDER_TEST="${BASEPATH}" lc update 2>&1; sed -i.bak 's/^LETS_CLAUDE_VERSION=.*/LETS_CLAUDE_VERSION="old"/' "${T}/bin2/lets-claude"; LC_SCRIPT="${T}/bin2/lets-claude" PATH_UNDER_TEST="${BASEPATH}" lc update)" "not a valid script"
check "update refuses a git checkout" "$(mkdir -p "${T}/co/.git"; cp "${ROOT}/lets-claude" "${T}/co/"; LC_SCRIPT="${T}/co/lets-claude" lc update)" "is a git checkout"

# --- install.sh, piped as from curl (fresh HOME each)
cp "${ROOT}/lets-claude" "${STATE}/script"
inst() {  # inst <tty file> [args]: install.sh piped into bash, as `curl ... | bash`
    local tty="$1"; shift
    rm -rf "${T}/home2"; mkdir -p "${T}/home2"
    env -i HOME="${T}/home2" PATH="${BASEPATH}" SHELL=/bin/zsh TMPDIR="${T}" LETS_CLAUDE_TTY="${tty}" \
        LETS_CLAUDE_UPDATE_GITHUB_API="${URL}" LETS_CLAUDE_UPDATE_GITHUB_RAW="${URL}" \
        "${SH}" -s -- "$@" < "${ROOT}/install.sh" 2>&1
}
out="$(inst /nonexistent)"
check "install.sh without a terminal" "${out}" "downloading lets-claude (main-abc1234)" \
    "installed ${T}/home2/.local/bin/lets-claude (main-abc1234)" "run:  lets-claude setup"
check "install.sh: installed copy is stamped" "$("${SH}" "${T}/home2/.local/bin/lets-claude" --version)" "lets-claude main-abc1234"
printf '%s\n\n1\ny\ny\n' "${URL}" > "${T}/answers"
out="$(inst "${T}/answers")"
check "install.sh runs setup at the terminal" "${out}" "lets-claude setup — point Claude Code" \
    "installed ${T}/home2/.local/bin/lets-claude (main-abc1234)" "/v1/messages: answers" "All set"
check "install.sh: setup wrote the config" "$(cat "${T}/home2/.config/lets-claude/config")" "ENDPOINTS=\"${URL}\""
check "install.sh --no-setup" "$(inst "${T}/answers" --no-setup)" "installed ${T}/home2/.local/bin/lets-claude"
check_not "install.sh --no-setup asks nothing" "$(inst "${T}/answers" --no-setup)" "point Claude Code"
check_not "install.sh leaves no temp copy" "$(ls "${T}")" "lets-claude-install."
echo "not a script" > "${STATE}/script"
check "install.sh refuses a broken download" "$(inst /nonexistent)" "not a valid lets-claude script"

echo ""
if [ "${fail}" = 0 ]; then echo "all ${n} checks passed (${SH}: $("${SH}" -c 'echo ${BASH_VERSION}'))"; else echo "FAILED (${n} checks)"; fi
exit "${fail}"
