#!/bin/bash
# Block log: one JSON line for each tool call a hook blocks, so the gates that
# fire can be counted.
#
# A line holds the time, the hook, and the folder name of the repo's main
# checkout. It never holds the command or the message, which can carry a
# secret. Location: AGENT_HOOK_LOG, else ~/.cache/agent/hook-blocks.jsonl. A
# log that cannot be written is skipped, so logging never changes a verdict.

# hook_repo_root <dir>: prints the path of the main checkout above <dir>, or
# nothing. It reads .git itself and runs no git, because a crafted repo can
# make git wait forever, and a hook that outlives its timeout passes.
hook_repo_root() {
  local d="$1" line
  while [ -n "$d" ] && [ "$d" != / ] && [ "$d" != . ]; do
    if [ -d "$d/.git" ]; then
      printf '%s\n' "$d"
      return 0
    fi
    if [ -f "$d/.git" ]; then
      IFS= read -r line < "$d/.git"
      case "$line" in
        "gitdir: "*/.git/worktrees/*)
          line=${line#gitdir: }
          line=${line%%/.git/worktrees/*}
          # Git can write the path relative to the worktree.
          case "$line" in
            /*) ;;
            *) line="$d/$line" ;;
          esac
          printf '%s\n' "$line"
          ;;
        *) printf '%s\n' "$d" ;;
      esac
      return 0
    fi
    d=$(dirname "$d")
  done
}

# hook_repo_name <dir>: prints the folder name of that main checkout, or
# nothing.
hook_repo_name() {
  local root
  root=$(hook_repo_root "$1")
  [ -z "$root" ] || basename "$root"
}

# hook_log_block <hook>: appends the line, once per hook run. The repo comes
# from CWD, which hook_read sets, else from the hook's own working directory.
hook_log_block() {
  [ -z "${HOOK_BLOCK_LOGGED:-}" ] || return 0
  HOOK_BLOCK_LOGGED=1
  local log="${AGENT_HOOK_LOG:-$HOME/.cache/agent/hook-blocks.jsonl}" repo
  repo=$(hook_repo_name "${CWD:-$PWD}" 2>/dev/null)
  # The agent picks the folder name, and the line may be read by a shell.
  repo=${repo//[^A-Za-z0-9._-]/_}
  (
    umask 077
    mkdir -p "$(dirname "$log")" || exit 0
    # A link, or anything but a plain file, could send the line to a file the
    # agent chose.
    [ ! -L "$log" ] || exit 0
    [ ! -e "$log" ] || [ -f "$log" ] || exit 0
    jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg hook "$1" --arg repo "$repo" \
      '{ts: $ts, hook: $hook, repo: $repo}' >> "$log"
  ) 2>/dev/null || true
  return 0
}
