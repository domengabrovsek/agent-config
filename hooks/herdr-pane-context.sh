#!/bin/bash
# SessionStart, CwdChanged, and Stop hook: report the pane's repo, branch, and
# worktree to herdr as $repo, $branch, $wt, and $model sidebar tokens, plus one of
# $c0..$c13 as a color marker that the herdr config styles. Outside a git repo,
# $repo is the folder name.
# It then sets $gap and $heading on the first agent of each repo in a space, and
# $title on agents with no $focus label, so the sidebar can group agents by repo.
# $pad lines up the agents below a heading.
# Stop is included because a branch switch inside a session fires no event.
# A fresh session start also sorts the agent panel by repo, because herdr
# drops the agent view on server restart.
# Always exits 0; never blocks.

set -u

[ "${HERDR_ENV:-}" = "1" ] || exit 0
[ -n "${HERDR_PANE_ID:-}" ] || exit 0
command -v herdr >/dev/null 2>&1 || exit 0

input=$(cat 2>/dev/null || true)
dir=""
event_source=""
model=""
if command -v jq >/dev/null 2>&1; then
  dir=$(printf '%s' "$input" | jq -r '.new_cwd // .cwd // empty' 2>/dev/null || true)
  event_source=$(printf '%s' "$input" | jq -r 'select(.hook_event_name == "SessionStart") | .source // empty' 2>/dev/null || true)
  # Only SessionStart carries the model. "claude-opus-5-5[1m]" becomes "Opus 5.5".
  model=$(printf '%s' "$input" | jq -r '.model | if type == "object" then .id // .display_name else . end // empty
    | sub("^claude-"; "") | sub("\\[.*\\]$"; "") | split("-") | map(select(test("^[0-9]{8}$") | not))
    | (.[0][:1] | ascii_upcase) + .[0][1:] + (if length > 1 then " " + (.[1:] | join(".")) else "" end)' 2>/dev/null || true)
fi
[ -n "$dir" ] && [ -d "$dir" ] || dir="$PWD"

source_id="agent-config:pane-context"

if [ "$event_source" = "startup" ] && [ -S "${HERDR_SOCKET_PATH:-}" ] && command -v python3 >/dev/null 2>&1; then
  python3 - "$HERDR_SOCKET_PATH" <<'PY_VIEW' >/dev/null 2>&1 || true
import json, socket, sys
request = {"id": "agent-config:repo-view", "method": "agent.view.set", "params": {
    "source": "agent-config:repo-groups", "label": "by repo", "sort": [
        {"field": "workspace_order", "order": "asc"},
        {"field": {"token": "repo"}, "order": "asc"},
        {"field": "tab_order", "order": "asc"},
        {"field": "pane_order", "order": "asc"}]}}
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
    client.settimeout(0.5)
    client.connect(sys.argv[1])
    client.sendall((json.dumps(request) + "\n").encode())
    try:
        client.recv(4096)
    except socket.timeout:
        pass
PY_VIEW
fi

if [ -n "$model" ]; then
  herdr pane report-metadata "$HERDR_PANE_ID" --source "$source_id" --token "model=$model" >/dev/null 2>&1 || true
fi

# herdr has no group headings, so the first agent of each repo carries one. Any
# agent can open or close, so each run recomputes all panes and reports changes.
# This pane counts even before herdr detects its agent.
# herdr indents every row of an entry but the first by two columns. An agent under
# its own heading is on a later row, so the others get a pad two columns wider.
# herdr trims ordinary blanks from token values, so these are a braille blank and
# a zero-width space.
sync_headings() {
  local pane pad heading title args
  local blank=$'\xe2\xa0\x80' zero_width=$'\xe2\x80\x8b'
  herdr pane list 2>/dev/null | jq -r --arg self "$HERDR_PANE_ID" --arg wide "$blank$blank" --arg narrow "$zero_width" '
    [.result.panes[] | select(.agent or .pane_id == $self)]
    | reduce .[] as $p ({seen: {}, rows: []};
        ($p.tokens // {}) as $t
        | ([$p.workspace_id, $t.repo] | tojson) as $key
        | (if $t.repo and (.seen[$key] | not) then $t.repo else "" end) as $heading
        | (if $t.focus or $p.terminal_title_stripped == "Claude Code" then ""
           else $p.terminal_title_stripped // "" end) as $title
        | (if $heading == "" then $wide else $narrow end) as $pad
        | .seen[$key] = true
        | if $heading == ($t.heading // "") and $pad == $t.pad and $title == ($t.title // "") then .
          else .rows += [[$p.pane_id, $pad, $heading, $title] | join([31] | implode)] end)
    | .rows[]' 2>/dev/null |
    while IFS=$'\x1f' read -r pane pad heading title; do
      args=(--token "pad=$pad")
      if [ -n "$heading" ]; then
        args+=(--token "gap=$blank" --token "heading=$heading")
      else
        args+=(--clear-token gap --clear-token heading)
      fi
      if [ -n "$title" ]; then args+=(--token "title=$title"); else args+=(--clear-token title); fi
      herdr pane report-metadata "$pane" --source "$source_id" "${args[@]}" </dev/null >/dev/null 2>&1 || true
    done
}

colors=14
color_args=()
for i in $(seq 0 $((colors - 1))); do color_args+=(--clear-token "c$i"); done

if ! git_dir=$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null); then
  herdr pane report-metadata "$HERDR_PANE_ID" --source "$source_id" \
    --token "repo=$(basename "$dir")" --clear-token branch --clear-token wt >/dev/null 2>&1 || true
  herdr pane report-metadata "$HERDR_PANE_ID" --source "$source_id" \
    --clear-token icon "${color_args[@]}" >/dev/null 2>&1 || true
  sync_headings
  exit 0
fi

common_dir=$(cd "$dir" && cd "$(git rev-parse --git-common-dir)" && pwd -P)
# The first worktree entry is the main checkout, also for submodules and bare repos.
main_wt=$(git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
repo=$(basename "${main_wt:-$(dirname "$common_dir")}" .git)
branch=$(git -C "$dir" branch --show-current 2>/dev/null)
[ -n "$branch" ] || branch=$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo "?")

# Each new repo takes the lowest color unused in its space, so the first 14
# repos of a space never share one. Spaces are keyed by label, which survives restarts.
space=$(herdr workspace get "${HERDR_PANE_ID%%:*}" 2>/dev/null | jq -r '.result.workspace.label // empty' 2>/dev/null)
space=${space// /_}
repo_key=${repo// /_}
color_file="${XDG_STATE_HOME:-$HOME/.local/state}/herdr/repo-colors"
mkdir -p "$(dirname "$color_file")"
touch "$color_file"
# Panes run this hook in parallel, so the lookup and append hold a lock. The
# critical section is a few milliseconds, so a lock still there after three
# seconds belongs to a hook that died: break it once and take it. A one-second
# window breaks a live lock on a loaded CI runner, and two repos then get the
# same colour.
# The lock is a noclobber file because bash creates it with O_EXCL. uutils mkdir,
# the default on Ubuntu 25.10 and later, lets parallel callers all succeed.
lock="$color_file.lock"
locked=0
take_lock() { (set -C; : >"$lock") 2>/dev/null; }
for _ in $(seq 60); do
  take_lock && { locked=1; break; }
  sleep 0.05
done
if [ "$locked" = 0 ]; then
  rm -f "$lock"
  # Another pane may break the same lock at the same moment, so wait again
  # instead of continuing without it.
  for _ in $(seq 20); do
    take_lock && { locked=1; break; }
    sleep 0.05
  done
fi
[ "$locked" = 1 ] && trap 'rm -f "$lock"' EXIT
color=$(awk -v s="${space:-_}" -v r="$repo_key" '$1 == s && $2 == r { print $3; exit }' "$color_file")
if [ -z "$color" ]; then
  color=$(awk -v s="${space:-_}" -v n="$colors" '$1 == s { used[$3] = 1; count++ } END { for (i = 0; i < n; i++) if (!(i in used)) { print i; exit } print count % n }' "$color_file")
  printf '%s %s %s\n' "${space:-_}" "$repo_key" "$color" >>"$color_file"
fi
if [ "$locked" = 1 ]; then
  rm -f "$lock"
  trap - EXIT
fi
# Color i owns the flag and value at 2i and 2i+1. A corrupt entry clears them all.
if [[ "$color" =~ ^(0|[1-9][0-9]*)$ ]] && [ "$color" -lt "$colors" ] 2>/dev/null; then
  color_args[2*color]=--token color_args[2*color+1]="c$color=●"
fi

if [ "$(cd "$git_dir" && pwd -P)" = "$common_dir" ]; then
  wt_args=(--clear-token wt)
else
  wt_args=(--token "wt=⎇ $(basename "$(git -C "$dir" rev-parse --show-toplevel)")")
fi

# herdr takes at most 16 tokens per report, so the colors go in a second one.
herdr pane report-metadata "$HERDR_PANE_ID" --source "$source_id" \
  --token "repo=$repo" --token "branch=$branch" "${wt_args[@]}" >/dev/null 2>&1 || true
herdr pane report-metadata "$HERDR_PANE_ID" --source "$source_id" \
  --clear-token icon "${color_args[@]}" >/dev/null 2>&1 || true
sync_headings
exit 0
