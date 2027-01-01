#!/bin/bash
# Tests for the block log: hooks/lib/block-log.sh through hook_block, and the
# line hooks/lib/deny-gate.ts adds. Each case writes to a log in the temp dir.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"

harness_init -P block-log

REPO="$TEST_ROOT/some-repo"
mkdir -p "$REPO"
make_repo "$REPO" >/dev/null
git -C "$REPO" worktree add -q "$TEST_ROOT/wt" -b side

# block_in <dir> <log>: a hook_block call from <dir>, as a hook would make it.
block_in() {
  (
    # shellcheck source=../hooks/lib/hook.sh
    . "$PROJECT_DIR/hooks/lib/hook.sh"
    export AGENT_HOOK_LOG="$2"
    # shellcheck disable=SC2034  # hook_log_block reads it
    CWD="$1"
    hook_block some-gate SKIP_SOME_GATE "Refusing token=hunter2."
  )
}

# field <log> <name>: that field of the log's last line.
field() { tail -1 "$1" | jq -r --arg k "$2" '.[$k]'; }
eq() {
  if [ "$1" = "$2" ]; then pass "$3"; else echo "    want $2, got $1" >&2; fail "$3"; fi
}

echo "== hook_block =="
LOG="$TEST_ROOT/logs/blocks.jsonl"
expect_exit --says "Refusing token=hunter2." "a block still exits 2 with its message" 2 block_in "$REPO" "$LOG"
eq "$(wc -l < "$LOG" | tr -d ' ')" 1 "a block adds one line, and creates the log's folder"
eq "$(field "$LOG" hook)" some-gate "the line names the hook"
eq "$(field "$LOG" repo)" some-repo "the line names the repo"
check "the line has a UTC time" grep -qE '"ts":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z"' "$LOG"
check "the line leaves out the message" not grep -q hunter2 "$LOG"

block_in "$TEST_ROOT/wt" "$LOG" 2>/dev/null
eq "$(field "$LOG" repo)" some-repo "a worktree logs its main checkout's name"

block_in "$TEST_ROOT" "$LOG" 2>/dev/null
eq "$(field "$LOG" repo)" "" "outside a repo the repo is empty"

mkdir -p "$TEST_ROOT/odd \$(touch pwned) name"
make_repo "$TEST_ROOT/odd \$(touch pwned) name" >/dev/null
block_in "$TEST_ROOT/odd \$(touch pwned) name" "$LOG" 2>/dev/null
eq "$(field "$LOG" repo)" "odd___touch_pwned__name" "a folder name keeps only plain characters"

# A repo whose .git is a pipe makes git wait forever. The log must not.
mkdir -p "$TEST_ROOT/stuck"
mkfifo "$TEST_ROOT/stuck/.git"
expect_exit "a repo that would hang git still blocks at once" 2 block_in "$TEST_ROOT/stuck" "$LOG"

twice() {
  (
    # shellcheck source=../hooks/lib/block-log.sh
    . "$PROJECT_DIR/hooks/lib/block-log.sh"
    export AGENT_HOOK_LOG="$1"
    hook_log_block some-gate
    hook_log_block some-gate
  )
}
twice "$TEST_ROOT/twice.jsonl"
eq "$(wc -l < "$TEST_ROOT/twice.jsonl" | tr -d ' ')" 1 "one hook run logs one line"

echo "kept" > "$TEST_ROOT/target"
ln -s "$TEST_ROOT/target" "$TEST_ROOT/link.jsonl"
block_in "$REPO" "$TEST_ROOT/link.jsonl" 2>/dev/null
eq "$(cat "$TEST_ROOT/target")" kept "a log that is a link is not written through"

block_in "$REPO" "$TEST_ROOT/private/blocks.jsonl" 2>/dev/null
eq "$(ls -l "$TEST_ROOT/private/blocks.jsonl" | cut -c1-10)" "-rw-------" "a new log is private to the user"

expect_exit "a log that cannot be written leaves the block as it is" 2 block_in "$REPO" "$TEST_ROOT"
check "and adds nothing to stderr" not grep -qi 'directory\|denied' <<< "$OUT"

echo
echo "== deny gate =="
RULES="$TEST_ROOT/settings.json"
printf '%s\n' '{"permissions":{"deny":["Bash(sudo *)"]}}' > "$RULES"
DENY_LOG="$TEST_ROOT/deny.jsonl"
# gate <command>: the deny gate on a Bash call from the repo.
gate() {
  jq -nc --arg c "$1" --arg d "$REPO" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' \
    | AGENT_HOOK_LOG="$DENY_LOG" DENY_RULES_SOURCE="$RULES" bash "$PROJECT_DIR/hooks/deny-gate.sh"
}

expect_exit "an allowed command passes" 0 gate "ls"
check "and logs nothing" not test -e "$DENY_LOG"
expect_exit "a denied command is blocked" 2 gate "sudo cat token=hunter2"
eq "$(field "$DENY_LOG" hook)" deny-gate "the line names the deny gate"
eq "$(field "$DENY_LOG" rule)" "Bash(sudo *)" "the line names the rule"
eq "$(field "$DENY_LOG" repo)" some-repo "the line names the repo"
check "the line leaves out the command" not grep -q hunter2 "$DENY_LOG"

ln -s "$TEST_ROOT/target" "$TEST_ROOT/deny-link.jsonl"
DENY_LOG="$TEST_ROOT/deny-link.jsonl"
expect_exit "a denied command is blocked when the log is a link" 2 gate "sudo ls"
eq "$(cat "$TEST_ROOT/target")" kept "the deny gate does not write through a link"

DENY_LOG="$TEST_ROOT/deny-wt.jsonl"
REPO="$TEST_ROOT/wt" gate "sudo ls" 2>/dev/null
eq "$(field "$DENY_LOG" repo)" some-repo "the deny gate logs a worktree's main checkout"

echo
echo "== email scrub =="
SCRUB_LOG="$TEST_ROOT/scrub.jsonl"
# scrub <host>: the scrub on a fetch whose URL carries an address.
scrub() {
  jq -nc '{tool_name: "WebFetch", tool_input: {url: "https://api.site.test/v1?contact=jane@corp.test"}}' \
    | AGENT_HOOK_HOST="$1" AGENT_HOOK_LOG="$SCRUB_LOG" bash "$PROJECT_DIR/hooks/pre-outbound-email-scrub.sh"
}

expect_exit "on Claude Code the scrub rewrites the call" 0 scrub ""
check "and logs nothing" not test -e "$SCRUB_LOG"
expect_exit "on Pi the scrub blocks the call" 2 scrub pi
eq "$(field "$SCRUB_LOG" hook)" pre-outbound-email-scrub "the line names the scrub"
check "the line leaves out the address" not grep -q jane "$SCRUB_LOG"

finish
