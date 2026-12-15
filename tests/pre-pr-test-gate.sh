#!/bin/bash
# Tests for hooks/pre-pr-test-gate.sh.
#
# A repo declaring `verify` opens a PR only when <git-dir>/agent-verify-passed holds
# HEAD and the tree is clean; the hook never runs the suite itself. The repo
# comes from a leading `cd`, not the payload cwd, so a hub session opening a
# sibling repo's PR checks the sibling. Every create also checks the title.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
HOOK="$PROJECT_DIR/hooks/pre-pr-test-gate.sh"
# Assembled so this file never carries the literal phrases the hooks trigger on.
GH_CREATE="gh ""pr create"
GH_READY="gh ""pr ready"
harness_init pre-pr-test-gate

# The verify and test scripts both fail, so a pass proves the hook ran neither.
probe_repo() {
  mkdir -p "$1"
  cat > "$1/package.json" <<'JSON'
{ "name": "probe", "private": true, "scripts": { "verify": "exit 1", "test": "exit 1" } }
JSON
  make_repo "$1"
}

git_dir() { git -C "$1" rev-parse --path-format=absolute --git-dir; }
stamp() { git -C "$1" rev-parse HEAD > "$(git_dir "$1")/agent-verify-passed"; }

# assert_gate <name> <payload-cwd> <command> <expected-exit> [expected-output]
assert_gate() {
  if [ -n "${5:-}" ]; then
    expect_exit --says "$5" "$1" "$4" run_gate "$2" "$3"
  else
    expect_exit "$1" "$4" run_gate "$2" "$3"
  fi
}
run_gate() {
  payload "$2" "$1" | (cd "$TEST_ROOT" && CLAUDE_PROJECT_DIR="" SKIP_PR_TEST_GATE="" bash "$HOOK")
}

REPO="$TEST_ROOT/repo"
HUB="$TEST_ROOT/hub"
probe_repo "$REPO"
mkdir -p "$HUB"
printf '{ "name": "hub", "private": true, "scripts": { "test": "exit 0" } }\n' > "$HUB/package.json"
TITLE='--title "feat(api): add a thing" --body "Adds it."'

echo "== verify stamp =="
assert_gate "no stamp blocks and says how to verify" "$REPO" "$GH_CREATE $TITLE" 2 "npm run verify"
git -C "$REPO" rev-parse HEAD > "$(git_dir "$REPO")/verify-passed"
assert_gate "a repo-written verify-passed at HEAD does not count" "$REPO" "$GH_CREATE $TITLE" 2 "npm run verify"
rm "$(git_dir "$REPO")/verify-passed"
stamp "$REPO"
assert_gate "a stamp at HEAD with a clean tree passes" "$REPO" "$GH_CREATE $TITLE" 0
assert_gate "ready reads the same stamp" "$REPO" "$GH_READY 12" 0
touch "$REPO/dirty"
assert_gate "a dirty tree blocks" "$REPO" "$GH_CREATE $TITLE" 2 "npm run verify"
rm "$REPO/dirty"
git -C "$REPO" commit -q --allow-empty -m "fix: move head"
assert_gate "a stamp for an older commit blocks" "$REPO" "$GH_READY 12" 2 "npm run verify"
assert_gate "a draft create skips the stamp" "$REPO" "$GH_CREATE --draft $TITLE" 0
assert_gate "a -d flag skips the stamp" "$REPO" "$GH_CREATE -d $TITLE" 0
assert_gate "a -d inside the body is not a draft" "$REPO" \
  "$GH_CREATE --title \"feat: a thing\" --body \"run it with -d to dry-run\"" 2 "npm run verify"
assert_gate "a --draft inside a heredoc body is not a draft" "$REPO" \
  "$GH_CREATE --title \"feat: a thing\" --body-file - <<'EOF'
mention --draft here
EOF" 2 "npm run verify"
assert_gate "a --help inside the body is not a help call" "$REPO" \
  "$GH_CREATE --title \"feat: a thing\" --body \"see --help\"" 2 "npm run verify"
assert_gate "--help is skipped" "$REPO" "$GH_CREATE --help" 0
assert_gate "a create chained before a help call is still gated" "$REPO" \
  "$GH_CREATE $TITLE && gh ""pr view --help" 2 "npm run verify"
assert_gate "another call before a create help call does not gate it" "$REPO" \
  "git fetch -q && $GH_CREATE --help" 0
assert_gate "a draft flag on another call is not a draft" "$REPO" \
  "$GH_CREATE $TITLE && gh ""pr list -d" 2 "npm run verify"
assert_gate "ready --undo is not gated" "$REPO" "$GH_READY 12 --undo" 0

echo
echo "== repo resolution =="
assert_gate "a leading cd beats a hub payload cwd" "$HUB" "cd $REPO && $GH_CREATE $TITLE" 2 "$REPO"
stamp "$REPO"
assert_gate "a stamped sibling passes from the hub" "$HUB" "cd $REPO && $GH_CREATE $TITLE" 0

echo
echo "== title =="
assert_gate "a non-conventional title blocks" "$REPO" "$GH_CREATE --title \"Add a thing\" --body \"x\"" 2 "conventional commit"
assert_gate "an unknown type blocks" "$REPO" "$GH_CREATE -t \"feature: add a thing\" --body \"x\"" 2 "conventional commit"
assert_gate "a breaking-change title passes" "$REPO" "$GH_CREATE --title 'feat(api)!: drop v1' --body \"x\"" 0
assert_gate "no title flag is left to gh" "$REPO" "$GH_CREATE --fill" 0
assert_gate "a title the shell expands is left to CI" "$REPO" "$GH_CREATE --title \"\$TITLE\" --body \"x\"" 0
assert_gate "a command-substitution title is left to CI" "$REPO" "$GH_CREATE --title \"\$(cat title.txt)\" --body \"x\"" 0
assert_gate "a single-quoted dollar title is still checked" "$REPO" "$GH_CREATE --title 'Add a \$5 fee' --body \"x\"" 2 "conventional commit"
assert_gate "a -t inside the body is not read as the title" "$REPO" "$GH_CREATE --body \"run it with -t 'x'\" --title \"feat: add a thing\"" 0

echo
echo "== fallback without verify =="
assert_gate "a repo without verify runs npm test" "$HUB" "$GH_CREATE $TITLE" 0 "[pre-pr-test-gate] All tests passed"
assert_gate "an unrelated command is skipped" "$REPO" "npm test" 0

echo
echo "== node from .nvmrc =="
# Hooks inherit the Claude Code PATH, which holds no nvm node. A failing npm sits
# first on PATH, so a pass proves the hook put the fake NVM_DIR's npm ahead of it.
NVMRC_REPO="$TEST_ROOT/nvmrc-repo"
mkdir -p "$NVMRC_REPO" "$TEST_ROOT/nvm/versions/node/v24.22.3/bin"
printf '{ "name": "nvmrc", "private": true, "scripts": { "test": "exit 0" } }\n' > "$NVMRC_REPO/package.json"
echo "v24.22.3" > "$NVMRC_REPO/.nvmrc"
make_repo "$NVMRC_REPO"
for tool in node npm; do
  printf '#!/bin/sh\nexit 0\n' > "$TEST_ROOT/nvm/versions/node/v24.22.3/bin/$tool"
  chmod +x "$TEST_ROOT/nvm/versions/node/v24.22.3/bin/$tool"
done
mkdir -p "$TEST_ROOT/wrong-npm"
printf '#!/bin/sh\necho "wrong npm" >&2\nexit 1\n' > "$TEST_ROOT/wrong-npm/npm"
chmod +x "$TEST_ROOT/wrong-npm/npm"
run_gate_wrong_npm() {
  payload "$2" "$1" | (cd "$TEST_ROOT" && PATH="$TEST_ROOT/wrong-npm:$PATH" NVM_DIR="$TEST_ROOT/nvm" CLAUDE_PROJECT_DIR="" SKIP_PR_TEST_GATE="" bash "$HOOK")
}
expect_exit --says "[pre-pr-test-gate] All tests passed" "npm comes from the repo .nvmrc, ahead of PATH" 0 \
  run_gate_wrong_npm "$NVMRC_REPO" "$GH_CREATE $TITLE"

finish
