#!/bin/bash
# Pre-PR gate: block opening a PR, or marking one ready, before the repo's
# checks pass, and block a PR title that is not a conventional commit.
# Runs as a PreToolUse hook on Bash(gh pr create *) and Bash(gh pr ready *).
# Exit code 2 blocks the action and sends the error message to Claude.
#
# In a repo that declares a `verify` script, post-verify-stamp.sh records each
# full pass by writing HEAD to `<git-dir>/agent-verify-passed`. This hook only
# reads that stamp: the full run takes minutes, longer than a hook may block.
# It ignores `<git-dir>/verify-passed`, which sandboxed commands can write. A draft
# PR skips the stamp check, because `gh pr ready` checks it before anyone
# reviews.
# A repo without `verify` gets `npm test` on create, run here.
#
# Bypass with SKIP_PR_TEST_GATE=1.

# shellcheck source=lib/commit-msg.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/commit-msg.sh"
# shellcheck source=lib/pr-body.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/pr-body.sh"
# shellcheck source=lib/package-json.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/package-json.sh"
# shellcheck source=lib/once.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/once.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"

hook_read
first_run_for_call "$INPUT" pre-pr-test-gate || exit 0

case "$COMMAND" in
  *"gh pr create"*) ACTION=create ;;
  *"gh pr ready"*) ACTION=ready ;;
  *) exit 0 ;;
esac

hook_bypass SKIP_PR_TEST_GATE && exit 0

# A `cd <repo> &&` prefix moves the command away from the payload cwd, which
# is where a hub or sibling session started. The parse also splits the gh
# call into words, so a flag spelled inside a quoted body or title stays
# part of that value. Only the create and ready calls count, so another git
# or gh call in the chain neither skips the gate nor sets its flags.
gh_runs "$COMMAND" "$CWD" "pr create|pr ready"
git_args_ask_help && exit 0
DIR=$GIT_REPO_DIR
DRAFT=""
for WORD in ${GIT_ARGS[@]+"${GIT_ARGS[@]}"}; do
  case "$WORD" in
    --undo) [ "$ACTION" = ready ] && exit 0 ;;
    --draft|--draft=true|-d) DRAFT=1 ;;
  esac
done

if [ "$ACTION" = create ]; then
  TITLE=$(extract_pr_title "$COMMAND")
  if [ -n "$TITLE" ] && ! is_conventional "$TITLE"; then
    hook_block pre-pr-test-gate "" \
      "The PR title is not a conventional commit, so the CI title check would fail." \
      "Title: $TITLE" \
      "Expected: <type>(<scope>)?!?: <subject>, type one of $CONVENTIONAL_TYPES"
  fi
fi

# No package.json - skip (not a JS/TS project)
PROJECT_ROOT=$(package_root "$DIR") || exit 0
cd "$PROJECT_ROOT" || exit 0
_agent_nvmrc_node

if has_script verify; then
  [ "$ACTION" = create ] && [ -n "$DRAFT" ] && exit 0
  STAMP="$(git rev-parse --path-format=absolute --git-dir 2>/dev/null)/agent-verify-passed"
  HEAD_SHA=$(git rev-parse HEAD 2>/dev/null)
  if [ -n "$HEAD_SHA" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$HEAD_SHA" ] \
    && [ -z "$(git status --porcelain 2>/dev/null)" ]; then
    echo "[pre-pr-test-gate] npm run verify passed at HEAD $HEAD_SHA." >&2
    exit 0
  fi
  hook_block pre-pr-test-gate "" \
    "$PROJECT_ROOT has no verify pass for HEAD ${HEAD_SHA:-?} with a clean tree." \
    "Run \`npm run verify\` there on its own in the foreground (600000ms timeout), then retry." \
    "A background or piped run writes no stamp."
fi

# The fallback keeps its create-only scope: `npm test` can outrun a ready hook.
[ "$ACTION" = create ] && has_script test || exit 0

echo "[pre-pr-test-gate] Running tests before PR creation..." >&2
TEST_OUTPUT=$(CI=true npm test 2>&1)
TEST_EXIT=$?

if [ $TEST_EXIT -ne 0 ]; then
  hook_block pre-pr-test-gate "" "Tests failed - fix before creating PR:" \
    "$(printf '%s\n' "$TEST_OUTPUT" | tail -20)"
fi

echo "[pre-pr-test-gate] All tests passed." >&2
exit 0
