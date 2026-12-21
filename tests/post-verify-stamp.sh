#!/bin/bash
# Tests for hooks/post-verify-stamp.sh.
#
# A successful foreground `npm run verify` on a clean tree writes HEAD to
# <git-dir>/agent-verify-passed. Any command whose exit code could come from
# something else, a background run, a dirty tree or a repo without `verify`
# leaves no stamp.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
HOOK="$PROJECT_DIR/hooks/post-verify-stamp.sh"
harness_init post-verify-stamp

# probe_repo <dir> <scripts-json>
probe_repo() {
  mkdir -p "$1"
  printf '{ "name": "probe", "private": true, "scripts": %s }\n' "$2" > "$1/package.json"
  make_repo "$1"
}

stamp_file() { echo "$(git -C "$1" rev-parse --path-format=absolute --git-dir)/agent-verify-passed"; }

# run_hook <payload-cwd> <command> [background] [interrupted] [background-task-id]
run_hook() {
  CWD="$1" COMMAND="$2" BG="${3:-false}" INT="${4:-false}" TASK="${5:-}" python3 -c '
import json, os
response = {"stdout": "", "stderr": "", "interrupted": os.environ["INT"] == "true"}
if os.environ["TASK"]:
    response["backgroundTaskId"] = os.environ["TASK"]
print(json.dumps({
  "cwd": os.environ["CWD"],
  "tool_input": {"command": os.environ["COMMAND"], "run_in_background": os.environ["BG"] == "true"},
  "tool_response": response,
}))' | (cd "$TEST_ROOT" && CLAUDE_PROJECT_DIR="" SKIP_VERIFY_STAMP="" bash "$HOOK")
}

# assert_stamp <name> <repo> <want: head|none> <payload-cwd> <command> [background] [interrupted]
assert_stamp() {
  local name="$1" repo="$2" want="$3" got
  shift 3
  rm -f "$(stamp_file "$repo")"
  run_hook "$@" > /dev/null
  got=$(cat "$(stamp_file "$repo")" 2>/dev/null || echo none)
  [ "$want" = head ] && want=$(git -C "$repo" rev-parse HEAD)
  if [ "$got" = "$want" ]; then
    pass "$name"
  else
    echo "    want $want, got $got" >&2
    fail "$name"
  fi
}

# note <run_hook args...>: print the hook's additionalContext text.
note() {
  run_hook "$@" | jq -r '.hookSpecificOutput.additionalContext // empty'
}

# assert_note <name> <want-substring> <unwanted-regex> <run_hook args...>
assert_note() {
  local name="$1" want="$2" unwanted="$3" out
  shift 3
  out=$(note "$@")
  if printf '%s' "$out" | grep -qF "$want" && ! printf '%s' "$out" | grep -qE "$unwanted"; then
    pass "$name"
  else
    echo "    note was: $out" >&2
    fail "$name"
  fi
}

REPO="$TEST_ROOT/repo"
HUB="$TEST_ROOT/hub"
BARE="$TEST_ROOT/no-verify"
probe_repo "$REPO" '{ "verify": "exit 0" }'
probe_repo "$BARE" '{ "test": "exit 0" }'
mkdir -p "$HUB" "$REPO/packages/sub"

echo "== stamps =="
assert_stamp "plain npm run verify stamps HEAD" "$REPO" head "$REPO" "npm run verify"
assert_stamp "a leading cd from another dir stamps the target" "$REPO" head "$HUB" "cd $REPO && npm run verify"
assert_stamp "a relative cd resolves from the cwd before the cd" "$REPO" head "$TEST_ROOT" \
  "cd repo/packages/sub && npm run verify"
assert_stamp "a relative cd still stamps when the cwd is already the target" "$REPO" head "$REPO/packages/sub" \
  "cd repo/packages/sub && npm run verify"
HOME="$TEST_ROOT" assert_stamp "a ~ cd path expands to HOME" "$REPO" head "$HUB" "cd ~/repo && npm run verify"
assert_stamp "a redirect outside the repo is allowed" "$REPO" head "$REPO" \
  "npm run verify > $TEST_ROOT/out.log 2>&1"
assert_stamp "a subdirectory finds the repo's package.json" "$REPO" head "$REPO/packages/sub" "npm run verify"
out=$(run_hook "$REPO" "npm run verify")
if printf '%s' "$out" | grep -qF "[verify-stamp] Recorded a verify pass"; then
  pass "it tells the agent the stamp was written"
else
  fail "it tells the agent the stamp was written"
fi

echo
echo "== no stamp =="
assert_stamp "verify:fast does not stamp" "$REPO" none "$REPO" "npm run verify:fast"
assert_stamp "a pipe hides the exit code" "$REPO" none "$REPO" "npm run verify | tail -5"
assert_stamp "a ; hides the exit code" "$REPO" none "$REPO" "npm run verify; echo done"
assert_stamp "|| hides the exit code" "$REPO" none "$REPO" "npm run verify || true"
assert_stamp "a chained cd prefix could name the wrong repo" "$REPO" none "$HUB" \
  "cd $REPO; cd $BARE && npm run verify"
assert_stamp "an env assignment prefix could swap the script shell" "$REPO" none "$REPO" \
  "npm_config_script_shell=/usr/bin/true npm run verify"
assert_stamp "any env assignment prefix leaves no stamp" "$REPO" none "$REPO" "CI=1 npm run verify"
assert_stamp "an env prefix after a cd leaves no stamp" "$REPO" none "$HUB" "cd $REPO && CI=1 npm run verify"
assert_stamp "an npm_config setting in a cd prefix leaves no stamp" "$REPO" none "$HUB" \
  "cd $REPO && NPM_CONFIG_SCRIPT_SHELL=/usr/bin/true npm run verify"
assert_stamp "--ignore-scripts skips the script" "$REPO" none "$REPO" "npm run verify --ignore-scripts"
assert_stamp "a background run has not finished" "$REPO" none "$REPO" "npm run verify" true
assert_stamp "an interrupted run does not stamp" "$REPO" none "$REPO" "npm run verify" false true
assert_stamp "a run moved to the background at the timeout does not stamp" "$REPO" none "$REPO" \
  "npm run verify" false false bz123
assert_note "a rejected verify run tells the agent why" \
  "a leading environment assignment can change the script shell" \
  "not exactly|a pipe hides|a chained command" \
  "$REPO" "PATH=/x:\$PATH npm run verify"
out=$(run_hook "$REPO" "npm run verify:fast")
if [ -z "$out" ]; then
  pass "verify:fast gets no note"
else
  fail "verify:fast gets no note"
fi
assert_stamp "an unrelated command does not stamp" "$REPO" none "$REPO" "npm test"
touch "$REPO/dirty"
assert_stamp "a dirty tree does not stamp" "$REPO" none "$REPO" "npm run verify"
rm "$REPO/dirty"
# The hook never runs the command, so create the log the redirect would write.
touch "$REPO/out.log"
assert_stamp "a log redirected into the repo dirties the tree" "$REPO" none "$REPO" \
  "npm run verify > out.log 2>&1"
rm "$REPO/out.log"
assert_stamp "a repo without verify does not stamp" "$BARE" none "$BARE" "npm run verify"

echo
echo "== rejection notes =="
assert_note "a pipe names the pipe cause" "a pipe hides the exit code" \
  "a chained command|a leading environment assignment|tree has uncommitted|redirect writes|started in the background|moved to the background|was interrupted|only one plain|not exactly|npm_config_" \
  "$REPO" "npm run verify | tail -5"
out=$(note "$REPO" "npm run verify | tail -5")
if printf '%s' "$out" | grep -qF "alone, in the foreground, on a clean tree"; then
  fail "a rejection does not repeat the shared list"
else
  pass "a rejection does not repeat the shared list"
fi
assert_note "a ; names the chain cause" "a chained command can supply the exit code" \
  "a pipe hides|a leading environment assignment|tree has uncommitted|redirect writes|started in the background|moved to the background|was interrupted|only one plain|not exactly|npm_config_" \
  "$REPO" "npm run verify; echo done"
assert_note "|| names the chain cause, not a pipe" "a chained command can supply the exit code" \
  "a pipe hides" "$REPO" "npm run verify || true"
assert_note "an env prefix names the environment cause" "a leading environment assignment can change the script shell" \
  "a pipe hides|not exactly" "$REPO" "PATH=/x:\$PATH npm run verify"
assert_note "an env prefix after cd names the environment cause" "a leading environment assignment can change the script shell" \
  "only one plain|not exactly" "$HUB" "cd $REPO && CI=1 npm run verify"
assert_note "npm_config names that cause" "\`npm_config_*\` or \`--ignore-scripts\` can skip the script" \
  "not exactly" "$REPO" "npm_config_script_shell=/usr/bin/true npm run verify"
assert_note "--ignore-scripts names that cause" "\`npm_config_*\` or \`--ignore-scripts\` can skip the script" \
  "not exactly" "$REPO" "npm run verify --ignore-scripts"
assert_note "a chained cd prefix names the cd cause" "only one plain \`cd <dir> &&\` may come before the command" \
  "not exactly" "$HUB" "cd $REPO; cd $BARE && npm run verify"
assert_note "another command shape names the catch-all cause" "the command is not exactly \`npm run verify\` plus a trailing redirect" \
  "a pipe hides|a chained command|a leading environment assignment|tree has uncommitted|redirect writes|started in the background|moved to the background|was interrupted|only one plain|npm_config_" \
  "$REPO" "npm run verify --silent"
touch "$REPO/out.log"
assert_note "an in-repo redirect names its target" "the redirect writes \`out.log\` inside the repo" \
  "tree has uncommitted" "$REPO" "npm run verify > out.log 2>&1"
rm "$REPO/out.log"
assert_note "a background run names its cause" "the run was started in the background" \
  "a pipe hides|a chained command|a leading environment assignment|tree has uncommitted|redirect writes|moved to the background|was interrupted|only one plain|not exactly|npm_config_" \
  "$REPO" "npm run verify" true
assert_note "a timeout-moved run names its cause" "the run moved to the background at the Bash timeout" \
  "started in the background|not exactly" "$REPO" "npm run verify" false false bz123
assert_note "an interrupted run names its cause" "the run was interrupted" \
  "a pipe hides|a chained command|a leading environment assignment|tree has uncommitted|redirect writes|started in the background|moved to the background|only one plain|not exactly|npm_config_" \
  "$REPO" "npm run verify" false true
out=$(note "$REPO" "CI=1 npm run verify | tail -5")
if printf '%s' "$out" | grep -qF "a leading environment assignment can change the script shell" \
  && printf '%s' "$out" | grep -qF "a pipe hides the exit code" \
  && ! printf '%s' "$out" | grep -qE "not exactly|only one plain|tree has uncommitted"; then
  pass "several shape causes are reported together"
else
  echo "    note was: $out" >&2
  fail "several shape causes are reported together"
fi
touch "$REPO/d1" "$REPO/d2" "$REPO/d3" "$REPO/d4"
out=$(note "$REPO" "npm run verify")
if printf '%s' "$out" | grep -qF "the tree has uncommitted or untracked files: \`d1\`, \`d2\`, \`d3\` and 1 more"; then
  pass "a dirty tree lists three entries and the count left"
else
  echo "    note was: $out" >&2
  fail "a dirty tree lists three entries and the count left"
fi
rm "$REPO/d1" "$REPO/d2" "$REPO/d3" "$REPO/d4"

rm -f "$(stamp_file "$REPO")"
echo '{"cwd":"'"$REPO"'","tool_input":{"command":"npm run verify"}}' \
  | (cd "$TEST_ROOT" && SKIP_VERIFY_STAMP=1 bash "$HOOK") > /dev/null
if [ -e "$(stamp_file "$REPO")" ]; then fail "the bypass writes nothing"; else pass "the bypass writes nothing"; fi

finish
