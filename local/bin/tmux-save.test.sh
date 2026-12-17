#!/usr/bin/env bash
# Fixture test for tmux-save.sh with stub tmux and claude: bash local/bin/tmux-save.test.sh
set -uo pipefail
save="$(cd "$(dirname "$0")" && pwd)/tmux-save.sh"
stubs=$(mktemp -d)
trap 'rm -rf "$stubs"' EXIT
export HOME="$stubs/home"
mkdir -p "$HOME/.local/bin"

# Rows: target, command, path, window name, @restore-cmd, @claude-session (US-separated).
cat >"$stubs/tmux" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == list-panes ]] && printf '%b' "$STUB_PANES"
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"$stubs/claude"
chmod +x "$stubs/tmux" "$stubs/claude"
export PATH="$stubs:$PATH"

u=$'\x1f'
STUB_PANES="0:1.1${u}claude${u}/w/a${u}alpha${u}${u}11111111-aaaa\n"
STUB_PANES+="0:1.2${u}zsh${u}/w/a${u}alpha${u}make watch${u}\n"
STUB_PANES+="0:2.1${u}2.1.350${u}/w/b${u}beta${u}${u}\n"
STUB_PANES+="0:3.1${u}claude${u}/w/c${u}gamma${u}${u}x;rm -rf ~\n"
export STUB_PANES

bash "$save" >/dev/null 2>&1 || { echo "FAIL tmux-save.sh exited non-zero"; exit 1; }
out=$(cat "$HOME/.local/bin/tmux-restore.sh")

fail=0
check() { # check <label> <grep -F pattern> [absent]
  if grep -qF -- "$2" <<<"$out"; then [[ "${3:-}" != absent ]]; else [[ "${3:-}" == absent ]]; fi
  if [[ $? -eq 0 ]]; then echo "ok   $1"; else echo "FAIL $1: '$2'"; fail=1; fi
}

check 'a tagged claude pane resumes its session' 'claude --resume 11111111-aaaa'
check 'an empty restore-cmd does not shift the session id' '@restore-cmd make\ watch'
check 'an untagged claude pane continues' "cd '/w/b' && claude --continue"
check 'a non-UUID session id is dropped' 'rm -rf' absent
check 'a non-UUID session id falls back to continue' "cd '/w/c' && claude --continue"
exit "$fail"
