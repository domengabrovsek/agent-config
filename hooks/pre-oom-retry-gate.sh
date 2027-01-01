#!/bin/bash
# Memory retry gate: refuse to rerun a check this host killed for memory.
#
# post-oom-kill-record.sh and pre-push-gate.sh record each verify, typecheck,
# build, lint, or test command the kernel killed. While such a record is
# fresh, six hours, this gate blocks the same command in the same repo on the
# same host. A host that lacks the memory kills the rerun too, so the message
# tells the agent to stop and report. It relaxes no other gate: a push or a
# pull request still needs its own passing run.
#
# PreToolUse hook for Bash. Exit 2 blocks the call and feeds the message back
# to the agent. Bypass with SKIP_OOM_RETRY_GATE=1 in the host's environment.

# shellcheck source=lib/oom-kill.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/oom-kill.sh"

# Runs on every Bash call, so a host with no recent kill leaves before it
# reads the payload.
oom_recent || exit 0

# shellcheck source=lib/resolve-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/resolve-repo.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"

hook_read
hook_bypass SKIP_OOM_RETRY_GATE && exit 0

CHECKS=$(oom_checks "$COMMAND")
[ -n "$CHECKS" ] || exit 0

# A `cd <dir> &&` prefix moves the command away from the payload cwd.
DIR=$(resolve_repo_dir "$COMMAND" "$CWD")
[ -d "$DIR" ] || DIR="$CWD"
REPO=$(oom_repo "$DIR")
[ -n "$REPO" ] || exit 0

while IFS= read -r CHECK; do
  if KILLED_AT=$(oom_fresh_kill "$REPO" "$CHECK"); then
    oom_block pre-oom-retry-gate SKIP_OOM_RETRY_GATE "$CHECK" "$KILLED_AT"
  fi
done <<< "$CHECKS"
exit 0
