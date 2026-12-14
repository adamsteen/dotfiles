#!/usr/bin/env bash
# tmux-save.sh — Snapshot current tmux layout and generate a restore script
# that recreates all sessions/windows, resuming claude by session UUID.
set -euo pipefail

RESTORE_DIR="$HOME/.config/tmux-restore"
SYMLINK="$HOME/.local/bin/tmux-restore.sh"
MAX_NAME_LEN=20

# Check tmux is running
if ! tmux info &>/dev/null; then
  echo "Error: tmux is not running." >&2
  exit 1
fi

# Collect pane data (tab-delimited so paths/names with spaces survive)
mapfile -t panes < <(tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index}	#{pane_current_command}	#{pane_current_path}	#{window_id}	#{window_name}	#{@restore-cmd}')

if [[ ${#panes[@]} -eq 0 ]]; then
  echo "Error: no tmux panes found." >&2
  exit 1
fi

is_claude() {
  local cmd="$1"
  [[ "$cmd" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || [[ "$cmd" == "claude" ]]
}

# Parse panes into per-window data
# Keys use session:window as identifier
declare -A win_dir          # window -> directory (from first pane)
declare -A win_id           # window -> tmux window id
declare -A win_name         # window -> tmux window name
declare -A win_cmds         # window -> space-separated pane commands
declare -A win_has_claude   # window -> 1 if any pane runs claude
declare -A win_has_shell    # window -> 1 if any pane is a shell
declare -A win_split_dir    # window -> directory of the first non-claude pane
declare -A win_split_cmd    # window -> @restore-cmd of the first non-claude pane
declare -a win_order        # ordered list of session:window keys
declare -A seen_sessions    # track session order
declare -a session_order    # ordered list of session names

for line in "${panes[@]}"; do
  IFS=$'\t' read -r pane_id cmd path win_id_field win_name_field restore_cmd <<< "$line"
  win="${pane_id%.*}"       # session:window
  session="${win%%:*}"      # session name

  # Track session order
  if [[ -z "${seen_sessions[$session]+x}" ]]; then
    session_order+=("$session")
    seen_sessions["$session"]=1
  fi

  # Track window order
  if [[ -z "${win_dir[$win]+x}" && -z "${win_has_shell[$win]+x}" ]]; then
    win_order+=("$win")
  fi

  # First pane sets directory, window id and name for the window
  if [[ -z "${win_dir[$win]+x}" ]]; then
    win_dir["$win"]="$path"
    win_id["$win"]="$win_id_field"
    win_name["$win"]="$win_name_field"
  fi

  # Accumulate pane commands to detect tmux auto-named windows
  win_cmds["$win"]="${win_cmds[$win]:-} $cmd"

  if is_claude "$cmd"; then
    win_has_claude["$win"]=1
  else
    if [[ -z "${win_has_shell[$win]+x}" ]]; then
      win_split_dir["$win"]="$path"
      win_split_cmd["$win"]="$restore_cmd"
    fi
    win_has_shell["$win"]=1
  fi
done

# Load window-id -> session-id map produced by the claude tmux-sync hook
declare -A wid_to_sid
map_file="$HOME/.config/tmux-restore/session-map"
if [[ -f "$map_file" ]]; then
  while IFS=$'\t' read -r wid sid; do
    [[ -n "$wid" ]] && wid_to_sid["$wid"]="$sid"
  done < "$map_file"
fi

# Truncate to MAX_NAME_LEN, appending "..." when the name is longer
truncate_name() {
  local name="$1"
  if [[ ${#name} -gt $MAX_NAME_LEN ]]; then
    echo "${name:0:$((MAX_NAME_LEN - 3))}..."
  else
    echo "$name"
  fi
}

# Generate window name from directory path
gen_name() {
  local dir="$1"
  local name
  name=$(basename "$dir")
  if [[ "$name" == "worktrees" || "$name" == ".worktrees" ]]; then
    name=$(basename "$(dirname "$dir")")-wt
  fi
  truncate_name "$name"
}

# True when the window name is just tmux's auto-name (a pane's command)
is_auto_name() {
  local wn="$1" win="$2" c
  for c in ${win_cmds[$win]:-}; do
    [[ "$wn" == "$c" ]] && return 0
  done
  return 1
}

# Prefer an explicit tmux window name; fall back to directory-derived name
label_for() {
  local win="$1" dir="$2" wn="${win_name[$win]:-}"
  if [[ -n "$wn" && ! "$wn" =~ ^[0-9]+$ && "$wn" != "$(basename "$dir")" ]] && ! is_auto_name "$wn" "$win"; then
    # Strip shell metacharacters; the label is interpolated into the restore script.
    truncate_name "${wn//[^A-Za-z0-9._-]/}"
  else
    gen_name "$dir"
  fi
}

# Print a send-keys line that reruns a pane's @restore-cmd (set with: tmux set -p @restore-cmd '<cmd>')
emit_restore_cmd() {
  local target="$1" rcmd="$2"
  [[ -n "$rcmd" ]] || return 0
  printf 'tmux set -p -t "%s" @restore-cmd %q\n' "$target" "$rcmd"
  printf 'tmux send-keys -t "%s" %q Enter\n' "$target" "$rcmd"
}

# Live background claude sessions as "<cwd>\t<sessionId>"; empty when claude is missing or fails
mapfile -t bg_sessions < <(claude agents --json 2>/dev/null \
  | jq -r '.[] | select(.kind == "background") | [.cwd, .sessionId] | @tsv' 2>/dev/null || true)

# Build per-session window lists
declare -A session_wins  # session -> space-separated window keys
for win in "${win_order[@]}"; do
  session="${win%%:*}"
  if [[ -n "${session_wins[$session]+x}" ]]; then
    session_wins["$session"]="${session_wins[$session]} $win"
  else
    session_wins["$session"]="$win"
  fi
done

# Generate restore script
mkdir -p "$RESTORE_DIR"
timestamp=$(date +%Y-%m-%d-%H%M%S)
restore_file="$RESTORE_DIR/tmux-restore-$timestamp.sh"

{
  cat <<'HEADER'
#!/usr/bin/env bash
# Auto-generated tmux restore script
# Re-creates tmux sessions, resuming claude by session UUID where mapped
set -euo pipefail

HEADER

  for session in "${session_order[@]}"; do
    echo "# === Session: $session ==="
    # Rebuild the first session; recreate any other session only when it is missing
    if [[ "$session" == "${session_order[0]}" ]]; then
      echo "tmux has-session -t \"$session\" 2>/dev/null && tmux kill-session -t \"$session\""
    else
      echo "if ! tmux has-session -t \"$session\" 2>/dev/null; then"
    fi
    echo ""

    read -ra wins <<< "${session_wins[$session]}"
    first=1
    win_num=1

    for win in "${wins[@]}"; do
      dir="${win_dir[$win]}"
      name=$(label_for "$win" "$dir")
      has_claude="${win_has_claude[$win]:-0}"
      has_shell="${win_has_shell[$win]:-0}"
      sid="${wid_to_sid[${win_id[$win]}]:-}"

      if [[ $first -eq 1 ]]; then
        echo "# Window $win_num: $name"
        echo "tmux new-session -d -s \"$session\" -n \"$name\" -c \"\$HOME\""
        # Renumber to start at 1
        echo "tmux move-window -s \"$session:0\" -t \"$session:1\" 2>/dev/null || true"
        # Separate keystrokes so a shell-init banner can't swallow the launch command
        echo "tmux send-keys -t \"$session:1\" \"cd '$dir'\" Enter"

        if [[ "$has_claude" == "1" ]]; then
          if [[ -n "$sid" ]]; then
            echo "tmux send-keys -t \"$session:1\" \"claude --resume $sid\" Enter"
          else
            echo "tmux send-keys -t \"$session:1\" \"claude --continue\" Enter"
          fi
        fi
        if [[ "$has_shell" == "1" ]]; then
          split_dir="${win_split_dir[$win]:-$dir}"
          printf 'tmux split-window -h -t "%s" -c %q\n' "$session:1" "$split_dir"
          emit_restore_cmd "$session:1.2" "${win_split_cmd[$win]:-}"
          echo "tmux select-pane -t \"$session:1.1\""
        fi
        first=0
      else
        echo ""
        echo "# Window $win_num: $name"
        echo "tmux new-window -t \"$session:$win_num\" -n \"$name\" -c \"$dir\""

        if [[ "$has_claude" == "1" ]]; then
          if [[ -n "$sid" ]]; then
            echo "tmux send-keys -t \"$session:$win_num\" \"cd '$dir' && claude --resume $sid\" Enter"
          else
            echo "tmux send-keys -t \"$session:$win_num\" \"cd '$dir' && claude --continue\" Enter"
          fi
        fi
        if [[ "$has_shell" == "1" ]]; then
          split_dir="${win_split_dir[$win]:-$dir}"
          printf 'tmux split-window -h -t "%s" -c %q\n' "$session:$win_num" "$split_dir"
          emit_restore_cmd "$session:$win_num.2" "${win_split_cmd[$win]:-}"
          echo "tmux select-pane -t \"$session:$win_num.1\""
        fi
      fi

      ((win_num++))
    done

    echo ""
    echo "tmux select-window -t \"$session:1\""
    [[ "$session" == "${session_order[0]}" ]] || echo "fi"
    echo ""
  done

  if [[ ${#bg_sessions[@]} -gt 0 ]]; then
    echo "# === Background claude sessions ==="
    for bg in "${bg_sessions[@]}"; do
      IFS=$'\t' read -r bg_cwd bg_sid <<< "$bg"
      printf '(cd %q && claude --bg --resume %q) || true\n' "$bg_cwd" "$bg_sid"
    done
    echo ""
  fi

  # Attach to first session
  echo "# Attach to first session"
  echo "tmux attach-session -t \"${session_order[0]}\""
} > "$restore_file"

chmod +x "$restore_file"

# Update symlink
ln -sf "$restore_file" "$SYMLINK"

echo "Saved: $restore_file"
echo "Symlinked: $SYMLINK"
echo ""

# Summary grouped by session
for session in "${session_order[@]}"; do
  echo "Session $session:"
  read -ra wins <<< "${session_wins[$session]}"
  win_num=1
  for win in "${wins[@]}"; do
    dir="${win_dir[$win]}"
    name=$(label_for "$win" "$dir")
    indicators=""
    [[ "${win_has_claude[$win]:-0}" == "1" ]] && indicators+=" [claude]"
    [[ "${win_has_shell[$win]:-0}" == "1" ]] && indicators+=" [split]"
    [[ -z "$indicators" ]] && indicators=" [shell]"
    printf "  %d. %-20s %s%s\n" "$win_num" "$name" "$dir" "$indicators"
    ((win_num++))
  done
  echo ""
done
