#!/usr/bin/env bash
#
# lets-claude installer:
#
#   curl -fsSL https://raw.githubusercontent.com/Umutayb/lets-claude/main/install.sh | bash
#
# Downloads lets-claude at the latest commit on main, checks it parses,
# stamps its version, then runs `lets-claude setup` (questions answered at
# your terminal, not from the pipe). Without a terminal (CI, a Dockerfile)
# it only installs the command; run `lets-claude setup` afterwards.
# `| bash -s -- --no-setup` skips the onboarding too.

set -euo pipefail
REPO="Umutayb/lets-claude"
API="${LETS_CLAUDE_UPDATE_GITHUB_API:-https://api.github.com}"
RAW="${LETS_CLAUDE_UPDATE_GITHUB_RAW:-https://raw.githubusercontent.com}"
TTY="${LETS_CLAUDE_TTY:-/dev/tty}"   # where setup's answers come from
say()  { echo "[lets-claude install] $1"; }
fail() { echo "[lets-claude install] ERROR: $1" >&2; exit 1; }

setup=true
for a in "$@"; do case "${a}" in --no-setup) setup=false ;; *) fail "unknown option: ${a} (only --no-setup)" ;; esac; done

for c in curl python3; do command -v "${c}" >/dev/null || fail "${c} is needed — install it and run this again."; done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/lets-claude-install.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

# the commit main is at, so the file and its version stamp agree; without
# the API (rate limit, proxy) main's file as it is, stamped "main"
sha="$(curl -sfL --max-time 30 -H "Accept: application/vnd.github+json" "${API}/repos/${REPO}/commits/main" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["sha"])' 2>/dev/null)" || sha=""
if [ -n "${sha}" ]; then ref="${sha}"; version="main-$(printf '%.7s' "${sha}")"; else ref="main"; version="main"; fi
say "downloading lets-claude (${version}) ..."
curl -sfL --max-time 120 -o "${tmp}/lets-claude" "${RAW}/${REPO}/${ref}/lets-claude" \
    || fail "download failed: ${RAW}/${REPO}/${ref}/lets-claude"
head -n 1 "${tmp}/lets-claude" | grep -q '^#!.*bash' && bash -n "${tmp}/lets-claude" 2>/dev/null \
    || fail "the downloaded file is not a valid lets-claude script — nothing installed."
sed -i.bak "s/^LETS_CLAUDE_VERSION=.*/LETS_CLAUDE_VERSION=\"${version}\"/" "${tmp}/lets-claude"
chmod +x "${tmp}/lets-claude"

# setup asks where to install, installs, and checks the server; it needs a
# terminal for its questions (this script's stdin is the pipe from curl)
if [ "${setup}" = true ] && { : < "${TTY}"; } 2>/dev/null; then
    rc=0; bash "${tmp}/lets-claude" setup < "${TTY}" || rc=$?
    exit "${rc}"
fi
bash "${tmp}/lets-claude" install
[ "${setup}" = false ] || say "no terminal to ask setup's questions — run:  lets-claude setup"
