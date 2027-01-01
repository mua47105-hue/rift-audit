#!/usr/bin/env bash
# Re-provision a fresh Linux sandbox for RIFT work. Idempotent: every step checks
# before it acts, so it is safe to run again on a machine that is already set up.
#
# What it installs (nothing else):
#   - GitHub CLI (~/.local/bin/gh), logged in with $RIFT_GH_TOKEN
#   - the 100x skill suite and CLI (skills linked into ~/.agents/skills and ~/.zcode/skills)
#   - the Wazi Code 3.0.0 app (the quota engine), via the template's own install script
#
# The token is read from the environment and is never written into the repository.
# It lives only in ~/.config/gh/hosts.yml, outside the project.
#
# Usage:  RIFT_GH_TOKEN=ghp_... bash scripts/provision_sandbox.sh
# Exit 0 when every step is in place.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.local/bin:$PATH"
LOG="${RIFT_PROVISION_LOG:-/tmp/rift-provision.log}"
: > "$LOG"

step() { printf '\n=== %s (%s) ===\n' "$1" "$(date -Is)" | tee -a "$LOG"; }
run() { "$@" >> "$LOG" 2>&1; local rc=$?; [ $rc -eq 0 ] && echo "ok    $*" || echo "FAIL  $* (exit $rc; see $LOG)"; return $rc; }
note() { echo "$*" | tee -a "$LOG"; }

fail=0

step "PATH"
if echo "$PATH" | tr ':' '\n' | grep -qx "$HOME/.local/bin"; then
  note "PATH already has ~/.local/bin"
else
  export PATH="$HOME/.local/bin:$PATH"
fi
for rc in "$HOME/.bashrc" "$HOME/.profile"; do
  grep -q 'export PATH="$HOME/.local/bin:$PATH"' "$rc" 2>/dev/null || \
    printf '%s\n' '# Added for RIFT: user-local binaries (100x, gh)' 'export PATH="$HOME/.local/bin:$PATH"' >> "$rc"
done

step "GitHub CLI"
if command -v gh >/dev/null 2>&1; then
  note "gh present: $(gh --version | head -1)"
else
  arch="$(uname -m)"; case "$arch" in x86_64) a=amd64;; aarch64) a=arm64;; *) a="$arch";; esac
  tmp="$(mktemp -d)"
  if run curl -fsSL --max-time 120 -o "$tmp/gh.tar.gz" \
       "https://github.com/cli/cli/releases/download/v2.63.2/gh_2.63.2_linux_${a}.tar.gz" \
     && run tar -xzf "$tmp/gh.tar.gz" -C "$tmp" \
     && run mkdir -p "$HOME/.local/bin" \
     && run install -m 0755 "$tmp/gh_2.63.2_linux_${a}/bin/gh" "$HOME/.local/bin/gh"; then
    note "gh installed: $(gh --version | head -1)"
  else
    note "gh install failed"; fail=1
  fi
  rm -rf "$tmp"
fi

step "GitHub login"
if [ -n "${RIFT_GH_TOKEN:-}" ]; then
  if printf '%s\n' "$RIFT_GH_TOKEN" | run gh auth login --with-token; then
    run gh auth setup-git && note "logged in as $(gh api user --jq .login 2>/dev/null)"
  else
    note "gh login failed"; fail=1
  fi
elif gh auth status >/dev/null 2>&1; then
  note "already logged in as $(gh api user --jq .login 2>/dev/null)"
else
  note "no RIFT_GH_TOKEN in the environment and no saved login; GitHub steps will fail"; fail=1
fi

step "100x skill suite"
if command -v 100x >/dev/null 2>&1 && 100x version >/dev/null 2>&1; then
  note "100x present: $(100x version 2>&1 | head -1)"
else
  src="$ROOT/../sources/100x-engineer-skill"
  [ -d "$src/.git" ] || run git clone --quiet https://github.com/DeadInternetStudios/100x-engineer-skill.git "$src" || true
  if ( cd "$src" && run node bin/100x.mjs install --also zcode ); then
    note "100x installed: $(100x version 2>&1 | head -1)"
  else
    note "100x install failed"; fail=1
  fi
  # Some filesystems force mode 777, which makes the installer skip its post-commit cleanup
  # and leave staging folders plus an install.pending journal behind. Finish that cleanup:
  # a staging folder that holds only a marker has nothing left to restore.
  for d in "$HOME"/.100x/.100x.install-* "$HOME"/.agents/skills/.100x.install-* "$HOME"/.zcode/skills/.100x.install-*; do
    [ -d "$d" ] || continue
    [ "$(ls -A "$d" | tr '\n' ' ')" = "target " ] && rm -rf "$d"
  done
  [ -f "$HOME/.100x/install.pending" ] && tail -1 "$HOME/.100x/install.pending" | grep -q '"commit"' && rm -f "$HOME/.100x/install.pending"
fi
# gauntlet-loop and rea are plain skill folders; link them where this harness reads skills.
for d in "$HOME/.agents/skills" "$HOME/.zcode/skills"; do
  mkdir -p "$d"
  ln -sfn "$ROOT/../sources/gauntlet-loop/.claude/skills/gauntlet-loop" "$d/gauntlet-loop"
  for k in reverse-engineer-anything rea-analysis-optimization rea-artifact-format rea-bug-fix rea-changelog-update rea-ci-tests-audit rea-tool-design; do
    ln -sfn "$ROOT/../sources/rea/.agents/skills/$k" "$d/$k"
  done
done
note "skills linked: gauntlet-loop, reverse-engineer-anything"

step "Wazi Code app (quota engine)"
if [ -x "$HOME/.local/bin/opencode" ] && "$HOME/.local/bin/opencode" --version 2>/dev/null | grep -q 'v3.0.0'; then
  note "Wazi engine present: $("$HOME/.local/bin/opencode" --version 2>/dev/null)"
else
  start=$(date +%s)
  if ( cd "$ROOT" && run bash .github/scripts/install_wazi_cli.sh ); then
    note "Wazi app installed in $(( $(date +%s) - start )) s: $("$HOME/.local/bin/opencode" --version 2>/dev/null)"
  else
    note "Wazi install failed"; fail=1
  fi
fi

step "Result"
if [ $fail -eq 0 ]; then note "PROVISION OK"; else note "PROVISION INCOMPLETE ($fail step(s) failed)"; fi
exit $fail
