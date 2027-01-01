#!/bin/bash
# Memory kill record: note each check the kernel killed for memory, so
# pre-oom-retry-gate.sh and pre-push-gate.sh refuse to run it again here.
#
# PostToolUseFailure hook for Bash. Claude Code sends the failed call's result
# in `error`, whose first line is `Exit code N`. A kill is exit 137, or a
# failed call whose last output line is "Killed", or one that prints Yarn's
# report of a killed script. A call that timed out or was interrupted leaves
# no record, because Claude Code stopped that one, not the kernel. Only a
# verify, typecheck, build, lint, or test command is recorded.
# The result does not say which part of a chain was running, so a killed
# chain records every check in it.
#
# It adds the refusal message to the agent's context and always exits 0.

# shellcheck source=lib/oom-kill.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/oom-kill.sh"

PAYLOAD=$(cat)
# Most failed calls are not kills, and leave before any parse.
case "$PAYLOAD" in
  *"Exit code 137"*|*Killed*|*SIGKILL*) ;;
  *) exit 0 ;;
esac

# shellcheck source=lib/resolve-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/resolve-repo.sh"
# shellcheck source=lib/context.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/context.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"

hook_read <<< "$PAYLOAD"

STATUS=""
OUTPUT=""
STOPPED=""
{
  IFS= read -r -d '' STATUS
  IFS= read -r -d '' OUTPUT
  IFS= read -r -d '' STOPPED
} < <(printf '%s' "$INPUT" | jq -j '
  (.error // "" | tostring) as $error
  | ($error | split("\n")) as $lines
  | [
      (($lines[0] // "" | capture("^Exit code (?<code>[0-9]+)\\s*$") | .code) // ""),
      ($lines[1:] | join("\n")),
      (if .is_interrupt == true or ($error | test("(^|\n)Command timed out")) then "1" else "" end)
    ]
  | map(gsub("\u0000"; "") + "\u0000") | add' 2>/dev/null)

[ -n "$STATUS" ] && [ -z "$STOPPED" ] || exit 0
oom_killed "$STATUS" "$OUTPUT" || exit 0

CHECKS=$(oom_checks "$COMMAND")
[ -n "$CHECKS" ] || exit 0

DIR=$(resolve_repo_dir "$COMMAND" "$CWD")
# The cwd after the call may already be the cd target, so a relative cd path resolves twice.
[ -d "$DIR" ] || DIR="$CWD"
oom_place "$DIR" || exit 0

HEAD_SHA=$(git -C "$DIR" rev-parse HEAD 2>/dev/null)
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
FIRST=""
while IFS= read -r CHECK; do
  oom_record "$HEAD_SHA" "$CHECK" "$NOW"
  [ -n "$FIRST" ] || FIRST="$CHECK"
done <<< "$CHECKS"

emit_context PostToolUseFailure "[post-oom-kill-record] $(oom_message "$FIRST" "$NOW")"
exit 0
