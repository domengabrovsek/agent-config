#!/bin/bash
# Tests for hooks/pre-pr-knowledge-base-gate.sh and scripts/knowledge-base.sh
# against a throwaway repo and knowledge base.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
GATE="$PROJECT_DIR/hooks/pre-pr-knowledge-base-gate.sh"
KB_SCRIPT="$PROJECT_DIR/scripts/knowledge-base.sh"
# Assembled so this file never carries the literal command the hooks match.
GH_CREATE="gh ""pr create --title t --body b"

harness_init -P knowledge-base
unset KNOWLEDGE_BASE_DIR KNOWLEDGE_BASE_INDEX KNOWLEDGE_BASE_GATE SKIP_KNOWLEDGE_BASE_GATE
export AGENT_LOCAL_ENV="$TEST_ROOT/local.env"

KB="$TEST_ROOT/notes"
mkdir -p "$KB/repos" "$KB/areas"
echo "The app." > "$KB/repos/app.md"
echo "Start." > "$KB/README.md"
echo "Set in app/src/port.ts:3." > "$KB/areas/Ports.md"
echo "See app/src/other.ts." > "$KB/areas/Other.md"

REPO="$TEST_ROOT/app"
make_repo "$REPO"
git -C "$REPO" update-ref refs/remotes/origin/main HEAD
git -C "$REPO" worktree add -q -b feat/x "$TEST_ROOT/wt"
mkdir -p "$TEST_ROOT/wt/src"
echo 1 > "$TEST_ROOT/wt/src/port.ts"
git -C "$TEST_ROOT/wt" add -A
git -C "$TEST_ROOT/wt" commit -q -m "feat: port"
make_repo "$TEST_ROOT/unlisted"

run_gate() { payload "${2:-$GH_CREATE}" "$1" | bash "$GATE"; }
kb() { (cd "$TEST_ROOT/wt" && bash "$KB_SCRIPT" "$@"); }

expect_exit "without a knowledge base the gate is off" 0 run_gate "$TEST_ROOT/wt"
expect_exit "without a knowledge base the script succeeds" 0 kb notes
check "and prints nothing" [ -z "$OUT" ]

echo "KNOWLEDGE_BASE_DIR=$KB" > "$AGENT_LOCAL_ENV"
expect_exit --says "$KB/repos/app.md" "a PR without a decision blocks and names the repo note" 2 run_gate "$TEST_ROOT/wt"
check "a note citing a changed file is listed" says "areas/Ports.md"
check "a note citing another file is not" omits "areas/Other.md"
expect_exit "a help call passes" 0 run_gate "$TEST_ROOT/wt" "gh ""pr create --help"
expect_exit "a repo without a note passes" 0 run_gate "$TEST_ROOT/unlisted"
echo "This folder." > "$KB/repos/notes.md"
make_repo "$KB"
expect_exit "a PR to the knowledge base itself passes" 0 run_gate "$KB"
git -C "$KB" worktree add -q -b docs/x "$TEST_ROOT/kb-wt"
expect_exit "so does one from its worktree" 0 run_gate "$TEST_ROOT/kb-wt"
KNOWLEDGE_BASE_GATE=warn expect_exit --says additionalContext "warn mode adds context and passes" 0 run_gate "$TEST_ROOT/wt"
SKIP_KNOWLEDGE_BASE_GATE=1 expect_exit "the bypass passes" 0 run_gate "$TEST_ROOT/wt"

expect_exit --says "$KB/README.md" "notes lists the index" 0 kb notes
check "notes lists the repo note from a worktree" says "$KB/repos/app.md"

ln -s "$PROJECT_DIR/scripts" "$TEST_ROOT/linked-scripts"
linked() { (cd "$TEST_ROOT/wt" && bash "$TEST_ROOT/linked-scripts/knowledge-base.sh" notes); }
expect_exit --says "$KB/repos/app.md" "the script works through a linked scripts dir" 0 linked

expect_exit "not-needed requires a reason" 2 kb record not-needed
expect_exit "updated requires a PR URL" 2 kb record updated soon
expect_exit "rejected records leave the gate on" 2 run_gate "$TEST_ROOT/wt"
expect_exit "a reason is recorded" 0 kb record not-needed internal refactor
expect_exit "a recorded reason opens the gate" 0 run_gate "$TEST_ROOT/wt"
git -C "$TEST_ROOT/wt" switch -q -c feat/y
expect_exit "the record does not carry to another branch" 2 run_gate "$TEST_ROOT/wt"
expect_exit "a PR URL is recorded" 0 kb record updated https://github.com/o/notes/pull/1
expect_exit "a recorded PR opens the gate" 0 run_gate "$TEST_ROOT/wt"

finish
