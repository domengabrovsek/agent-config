#!/bin/bash
# Block log: one JSON line for each tool call a hook blocks, so the gates that
# fire can be counted.
#
# A line holds the time, the hook, and the folder name of the repo's main
# checkout. It never holds the command or the message, which can carry a
# secret. Location: AGENT_HOOK_LOG, else ~/.cache/agent/hook-blocks.jsonl. A
# log that cannot be written is skipped, so logging never changes a verdict.

# hook_log_block <hook>: appends the line. The repo comes from CWD, which
# hook_read sets, else from the hook's own working directory.
hook_log_block() {
  local log="${AGENT_HOOK_LOG:-$HOME/.cache/agent/hook-blocks.jsonl}" common repo=""
  common=$(git -C "${CWD:-$PWD}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && repo=$(basename "${common%/.git}")
  {
    mkdir -p "$(dirname "$log")"
    jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg hook "$1" --arg repo "$repo" \
      '{ts: $ts, hook: $hook, repo: $repo}' >> "$log"
  } 2>/dev/null
  return 0
}
