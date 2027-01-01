#!/bin/bash
# Pre-push gate: block a `git push` that the repo's checks would fail.
# Runs as a PreToolUse hook on Bash(git push *) and Bash(git -C *).
#
# Order: a target that is not a git repo blocks, a repo whose hooks directory
# is missing blocks, a repo with its own pre-push hook gates itself, a repo
# declaring `verify:fast` runs only that, and any other repo gets the guessed
# lint/typecheck/knip/test/build/audit run. A push of a branch whose PR
# already merged blocks after the checks, whatever they decide.
# Node checks run through the repo's own package manager.
# A check the kernel killed for memory (exit 137) is recorded, and while the
# record is fresh the gate blocks without running that check again. The push
# stays blocked either way. SKIP_OOM_RETRY_GATE=1 makes the gate run it again.
# Exit code 2 blocks the action and sends the error message to Claude.
# Bypass with SKIP_PUSH_GATE=1 in the host's environment.

# shellcheck source=lib/resolve-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/resolve-repo.sh"
# shellcheck source=lib/package-json.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/package-json.sh"
# shellcheck source=lib/once.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/once.sh"
# shellcheck source=lib/husky-hooks.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/husky-hooks.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"
# shellcheck source=lib/oom-kill.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/oom-kill.sh"

# detect_package_manager <dir>
# The packageManager field, then the lockfile, walking up to the git top level
# so a workspace package finds the root's. Prints npm when nothing names one.
detect_package_manager() {
  local dir top field
  dir=$(cd "$1" && pwd -P)
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || echo "$dir")
  while :; do
    if [ -f "$dir/package.json" ]; then
      field=$(jq -r '.packageManager // empty' "$dir/package.json" 2>/dev/null)
      case "${field%%@*}" in
        npm|pnpm|yarn) echo "${field%%@*}"; return ;;
      esac
    fi
    if [ -f "$dir/pnpm-lock.yaml" ]; then echo pnpm; return; fi
    if [ -f "$dir/yarn.lock" ]; then echo yarn; return; fi
    if [ -f "$dir/package-lock.json" ]; then echo npm; return; fi
    if [ "$dir" = "$top" ] || [ "$dir" = "/" ]; then break; fi
    dir=$(dirname "$dir")
  done
  echo npm
}

# install_cmd <manager>: the command that creates node_modules.
install_cmd() {
  case "$1" in
    npm) echo "npm ci" ;;
    *) echo "$1 install" ;;
  esac
}

# audit_base: print the merge-base this push builds on, or nothing. The
# remote's default comes first - origin/HEAD, then the usual default
# branches - because the rule being enforced is "already failing on main",
# and a branch's @{upstream} is agent-writable and can point anywhere, so it
# is only a last resort for a repo with a non-standard default and no
# origin/HEAD. No base means the pushed dependency diff is unknowable, so
# the audit runs unconditionally.
audit_base() {
  local base mb
  for base in "$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)" \
              origin/main origin/master \
              "$(git rev-parse --abbrev-ref '@{upstream}' 2>/dev/null)"; do
    [ -n "$base" ] || continue
    git rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1 || continue
    mb=$(git merge-base HEAD "$base" 2>/dev/null) || continue
    [ -n "$mb" ] && { printf '%s\n' "$mb"; return; }
  done
}

# dependency_files_changed <merge-base>: succeed when the committed diff
# touches a manifest or lockfile anywhere in the tree. A script-only
# package.json edit triggers the audit too; one extra audit is cheaper than
# field-level diffing. A git failure fails closed: the audit runs.
dependency_files_changed() {
  local out
  out=$(git diff --name-only "$1" HEAD 2>/dev/null) || return 0
  printf '%s\n' "$out" | grep -qE \
    '(^|/)(package(-lock)?\.json|npm-shrinkwrap\.json|pnpm-lock\.yaml|yarn\.lock|bun\.lockb?)$'
}

# extract_tree <rev>: print a fresh temp dir holding the committed tree at
# <rev>, or print nothing on failure. Audits run on extracted committed
# trees, never on the working tree, which can hold an uncommitted revert of
# the very lockfile a push ships.
extract_tree() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/pre-push-audit.XXXXXX" 2>/dev/null) || return 1
  # tar exits 0 even on empty input, so an empty result is checked explicitly.
  if ! { git archive "$1" 2>/dev/null | tar -x -C "$tmp" 2>/dev/null; } \
    || [ -z "$(ls -A "$tmp" 2>/dev/null)" ]; then
    rm -rf "${tmp:?}"
    return 1
  fi
  printf '%s\n' "$tmp"
}

# tree_lockfile <dir> <manager>: print the lockfile the manager's audit
# reads when one exists under <dir>, else nothing. Extraction is asserted
# through this, not through the archive pipeline alone, because tar exits 0
# even on empty input. A tree with no lockfile cannot be audited, and a base
# without one means every finding is new.
tree_lockfile() {
  local dir="$1" pm="$2" f
  case "$pm" in
    npm) for f in package-lock.json npm-shrinkwrap.json; do
           [ -f "$dir/$f" ] && { printf '%s\n' "$f"; return; }
         done ;;
    bun) for f in bun.lock bun.lockb; do
           [ -f "$dir/$f" ] && { printf '%s\n' "$f"; return; }
         done ;;
    pnpm) [ -f "$dir/pnpm-lock.yaml" ] && printf '%s\n' pnpm-lock.yaml ;;
    yarn) [ -f "$dir/yarn.lock" ] && printf '%s\n' yarn.lock ;;
  esac
}

# findings_report <text>: succeed when an audit output looks like a findings
# report. Every supported audit tool prints "vulnerabilities" in its report,
# while a tool or registry failure prints an error instead. Comparing exit
# codes alone would read an offline failure on both sides as "inherited" and
# fail the gate open (found in review), so a failed audit without this
# signature blocks as inconclusive on either side.
findings_report() {
  printf '%s' "$1" | grep -qi 'vulnerabilit'
}

# audit_block: ends a failed audit, whose lines are already on stderr.
audit_block() {
  hook_log_block pre-push-gate
  exit 2
}

hook_read
first_run_for_call "$INPUT" pre-push-gate || exit 0

case "$COMMAND" in
  *git*) ;;
  *) exit 0 ;;
esac
parse_git_command "$COMMAND" "$CWD" push || exit 0
git_args_ask_help && exit 0

# Hooks inherit the host's environment, not the tool command's, so only a
# human starting the host can set this.
if hook_bypass SKIP_PUSH_GATE; then
  echo "[pre-push-gate] SKIP_PUSH_GATE=1 - bypassing pre-push gate." >&2
  exit 0
fi

DIR=$GIT_REPO_DIR
if ! git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1; then
  hook_block pre-push-gate "" "$DIR is not a git repo, so the push cannot be checked. Run the push from inside the repo, or name it with git -C <repo>."
fi

# A push to a branch whose PR already merged recreates the deleted remote
# branch, and its commits land in no open PR.
# Only a push of the checked-out branch is checked: bare `gh pr view` resolves
# its PR through the upstream, while a bare name also matches fork PRs.
pushes_current_branch() {
  local word dst value=""
  local -a refspecs=()
  for word in ${GIT_ARGS[@]+"${GIT_ARGS[@]}"}; do
    if [ -n "$value" ]; then value=""; continue; fi
    case "$word" in
      --delete|-d|--tags|:*) return 1 ;;
      -o|--push-option|--repo|--receive-pack|--exec) value=1 ;;
      -*) ;;
      *) refspecs+=("$word") ;;
    esac
  done
  # The first word is the remote; none or one refspec after it is supported.
  [ "${#refspecs[@]}" -le 1 ] && return 0
  [ "${#refspecs[@]}" -gt 2 ] && return 1
  dst=${refspecs[1]#+}
  dst=${dst#*:}
  case "$dst" in
    HEAD|"$1"|"refs/heads/$1") return 0 ;;
  esac
  return 1
}

block_merged_branch() {
  local pr_state=""
  IFS= read -r pr_state <&3
  if [ "${pr_state%% *}" = "MERGED" ]; then
    hook_block pre-push-gate "" "$BRANCH already merged in ${pr_state#* }. Start a new branch from the default branch for new work."
  fi
}

# The lookup is a network call, so it runs on fd 3 alongside the checks. The
# EXIT trap reads its answer, so a merged branch blocks on every outcome,
# including a failed check whose own message would otherwise hide it.
BRANCH=$(git -C "$DIR" branch --show-current 2>/dev/null)
if [ -n "$BRANCH" ] && command -v gh >/dev/null 2>&1 && pushes_current_branch "$BRANCH"; then
  exec 3< <(cd "$DIR" && gh pr view --json state,url -q '.state + " " + .url' 2>/dev/null)
  MERGED_CHECK=1
  trap block_merged_branch EXIT
fi

# declares_dependencies: ./package.json lists dependencies or devDependencies,
# so the checks need node_modules to run.
declares_dependencies() {
  jq -e '((.dependencies // {}) + (.devDependencies // {})) | length > 0' package.json >/dev/null 2>&1
}

# Husky points the repo-local core.hooksPath at a directory the install creates.
# A checkout that never ran it has the setting but not the directory, and git
# then skips every repo hook without a word, so the push would go out ungated.
# --type=path expands a leading ~ the way git does.
HOOKS_PATH=$(git -C "$DIR" config --local --type=path --get core.hooksPath 2>/dev/null)
if [ -n "$HOOKS_PATH" ]; then
  TOP=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null)
  case "$HOOKS_PATH" in
    /*) HOOKS_DIR="$HOOKS_PATH" ;;
    *) HOOKS_DIR="$TOP/$HOOKS_PATH" ;;
  esac
  [ -n "$TOP" ] && restore_husky_hooks "$TOP" "$HOOKS_PATH"
  if [ -n "$TOP" ] && [ ! -d "$HOOKS_DIR" ]; then
    INSTALL=$(install_cmd "$(detect_package_manager "$TOP")")
    hook_block pre-push-gate "" "core.hooksPath is $HOOKS_PATH, but $HOOKS_DIR does not exist, so the repo's own hooks would not run. Run '$INSTALL' in $TOP, then push again."
  fi
fi

# Find project root: walk up looking for package.json or *.tf
PROJECT_ROOT=""
PROJECT_TYPE=""
while [ "$DIR" != "/" ] && [ -n "$DIR" ]; do
  if [ -f "$DIR/package.json" ]; then
    PROJECT_ROOT="$DIR"
    PROJECT_TYPE="node"
    break
  fi
  if ls "$DIR"/*.tf >/dev/null 2>&1; then
    PROJECT_ROOT="$DIR"
    PROJECT_TYPE="terraform"
    break
  fi
  DIR=$(dirname "$DIR")
done

# No matching project - skip silently (Claude config repo, dotfiles, docs-only)
[ -z "$PROJECT_ROOT" ] && exit 0

cd "$PROJECT_ROOT" || exit 0
_agent_nvmrc_node

# A repo with its own pre-push hook runs its own full gate on this push, so
# running ours as well repeats every check. `--no-verify` skips the repo hook,
# so ours stays in force then.
case "$COMMAND" in
  *"--no-verify"*) ;;
  *)
    REPO_HOOK=$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute --git-path hooks/pre-push 2>/dev/null)
    if [ -n "$REPO_HOOK" ] && [ -x "$REPO_HOOK" ]; then
      echo "[pre-push-gate] $PROJECT_ROOT has its own pre-push hook, which gates this push." >&2
      exit 0
    fi
    ;;
esac

run_step() {
  local label="$1"
  local cmd="$2"
  local checks repo check at nl=$'\n'
  local unpassed="The push stays blocked, because $label has not passed."
  checks=$(oom_checks "$cmd")
  repo=$(oom_repo "$PROJECT_ROOT")
  # A host that killed this check for memory kills the rerun too, so a fresh
  # record blocks the push without running it.
  if [ -n "$checks" ] && [ -n "$repo" ] && oom_recent && ! hook_bypass SKIP_OOM_RETRY_GATE; then
    while IFS= read -r check; do
      if at=$(oom_fresh_kill "$repo" "$check"); then
        oom_block pre-push-gate SKIP_OOM_RETRY_GATE "$check" "$at" "$unpassed"
      fi
    done <<< "$checks"
  fi
  echo "[pre-push-gate] $label..." >&2
  OUT=$(bash -c "$cmd" 2>&1)
  STATUS=$?
  if [ $STATUS -ne 0 ]; then
    if [ -n "$checks" ] && [ -n "$repo" ] && oom_killed "$STATUS" "$OUT"; then
      at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      while IFS= read -r check; do
        oom_record "$repo" "$(git rev-parse HEAD 2>/dev/null)" "$check" "$at"
      done <<< "$checks"
      oom_block pre-push-gate "" "${checks%%"$nl"*}" "$at" "$unpassed"
    fi
    hook_block pre-push-gate "" "$label FAILED. Fix before pushing:" "$(printf '%s\n' "$OUT" | tail -40)"
  fi
}

if [ "$PROJECT_TYPE" = "node" ]; then
  PM=$(detect_package_manager "$PROJECT_ROOT")
  if ! command -v "$PM" >/dev/null 2>&1; then
    hook_block pre-push-gate "" "$PROJECT_ROOT uses $PM, which is not on PATH. Install it or enable corepack."
  fi
  # A fresh worktree has no node_modules; the checks below would fail with
  # noise unrelated to the branch. Fail with the actionable step instead. A
  # manifest with no dependencies installs nothing, so it needs none.
  if [ ! -d "$PROJECT_ROOT/node_modules" ] && declares_dependencies; then
    hook_block pre-push-gate "" "$PROJECT_ROOT has no node_modules - run '$(install_cmd "$PM")' there first."
  fi
  # pnpm hands flags after the script name to the script, so --silent goes
  # before `run`. Yarn Berry has no --silent.
  case "$PM" in
    yarn) RUN="yarn run" ;;
    *) RUN="$PM --silent run" ;;
  esac
  # A repo that declares its fast gate owns the push checks.
  if has_script "verify:fast"; then
    run_step "verify:fast" "$PM run verify:fast"
    echo "[pre-push-gate] verify:fast passed." >&2
    exit 0
  fi
  for step in lint typecheck knip test; do
    has_script "$step" && run_step "$step" "CI=true $RUN $step"
  done
  # A checkout with no local env, such as a fresh worktree, builds with the
  # committed template. CI builds with throwaway values the same way. The
  # template stays scoped to the build: test runners read env too.
  if [ ! -f .env ] && [ ! -f .env.local ] && [ -f .env.example ]; then
    has_script build && run_step "build (env from .env.example)" \
      "set -a && . ./.env.example && set +a && CI=true $RUN build"
  else
    has_script build && run_step "build" "CI=true $RUN build"
  fi
  # Only critical advisories block, and only when the pushed diff changes a
  # dependency file: pre-existing high/moderate transitive CVEs are
  # Dependabot's job, not a push gate's, and an unchanged dependency set
  # cannot grow a new critical finding. Both audits run on extracted
  # committed trees, never the working tree, which can hold an uncommitted
  # revert of the very lockfile a push ships. A failing branch audit is
  # compared against its merge-base: a base that fails the same way carries
  # an inherited finding, so the push passes with a notice; a base that
  # passes means the finding is new, so the push blocks. The comparison
  # reads exit codes only, so among findings reports any baseline failure
  # counts as inherited, and a change that swaps one inherited critical for
  # a different critical passes too; a human or CI is the backstop for
  # that. An audit that fails without a findings signature blocks as
  # inconclusive instead. A push of a ref that is not checked out is
  # not audited, as it never was; the audit follows HEAD.
  # npm audit needs package-lock.json, so a Bun repo audits its bun.lock with Bun.
  AUDIT_CMD=""
  AUDIT_PM="$PM"
  if [ -f bun.lock ] || [ -f bun.lockb ]; then
    AUDIT_PM=bun
    if command -v bun >/dev/null 2>&1; then
      AUDIT_CMD="bun audit --audit-level=critical"
    else
      echo "[pre-push-gate] audit skipped: bun is not installed." >&2
    fi
  else
    case "$PM" in
      npm) AUDIT_CMD="npm audit --audit-level=critical" ;;
      # Not --json: that form exits 1 on a finding of any severity.
      pnpm) AUDIT_CMD="pnpm audit --audit-level critical" ;;
      # Yarn Classic ignores --level for its exit code, a severity bitmask where
      # 16 is critical. Without --all --recursive, Yarn Berry audits only the
      # current workspace's direct deps.
      yarn)
        case "$(yarn --version 2>/dev/null)" in
          1.*) AUDIT_CMD='yarn audit --level critical; [ $(( $? & 16 )) -eq 0 ]' ;;
          *) AUDIT_CMD="yarn npm audit --all --recursive --severity critical" ;;
        esac
        ;;
    esac
  fi
  if [ -n "$AUDIT_CMD" ]; then
    MB=$(audit_base)
    if [ -z "$MB" ]; then
      RUN_AUDIT=1
    elif dependency_files_changed "$MB"; then
      RUN_AUDIT=1
    else
      RUN_AUDIT=0
      echo "[pre-push-gate] audit skipped: no dependency file changed since the merge-base." >&2
    fi
    if [ "$RUN_AUDIT" = 1 ]; then
      echo "[pre-push-gate] audit..." >&2
      PREFIX=$(git rev-parse --show-prefix)
      AUDIT_DIR="$PROJECT_ROOT"
      BRANCH_TMP=$(extract_tree HEAD)
      if [ -n "$BRANCH_TMP" ]; then
        # This trap replaces the merged-branch one, so it runs that check too.
        trap 'if [ -n "${BRANCH_TMP:-}" ] || [ -n "${BASE_TMP:-}" ]; then rm -rf "$BRANCH_TMP" "$BASE_TMP" 2>/dev/null; fi; [ "${MERGED_CHECK:-0}" = 1 ] && block_merged_branch; :' EXIT
        if [ -z "$(tree_lockfile "${BRANCH_TMP}/${PREFIX}" "$AUDIT_PM")" ]; then
          echo "[pre-push-gate] audit FAILED setup: the pushed tree has no $AUDIT_PM lockfile to audit. Fix before pushing:" >&2
          audit_block
        fi
        AUDIT_DIR="${BRANCH_TMP}/${PREFIX}"
      elif git rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        echo "[pre-push-gate] audit FAILED setup: the pushed tree could not be extracted. Fix before pushing:" >&2
        audit_block
      fi
      # An unborn HEAD leaves AUDIT_DIR on the working tree, the only tree
      # there is; nothing has been committed, so nothing else can be pushed.
      AUDIT_OUT=$( (cd "$AUDIT_DIR" && bash -c "$AUDIT_CMD") 2>&1 )
      AUDIT_STATUS=$?
      if [ -n "$BRANCH_TMP" ]; then
        rm -rf "${BRANCH_TMP:?}"
      fi
      if [ "$AUDIT_STATUS" -ne 0 ]; then
        if ! findings_report "$AUDIT_OUT"; then
          echo "[pre-push-gate] audit FAILED without a findings report (tool or registry failure), so the comparison cannot run. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        if [ -z "$MB" ]; then
          echo "[pre-push-gate] audit FAILED and no merge-base is available to compare against. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        BASE_TMP=$(extract_tree "$MB")
        if [ -z "$BASE_TMP" ]; then
          echo "[pre-push-gate] audit FAILED and the merge-base tree could not be prepared, so the finding cannot be compared. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        if [ -z "$(tree_lockfile "${BASE_TMP}/${PREFIX}" "$AUDIT_PM")" ]; then
          echo "[pre-push-gate] audit FAILED and the merge-base lacks the $AUDIT_PM lockfile, so the finding is new. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        BASE_OUT=$( (cd "${BASE_TMP}/${PREFIX}" && bash -c "$AUDIT_CMD") 2>&1 )
        BASE_STATUS=$?
        if [ "$BASE_STATUS" -eq 0 ]; then
          rm -rf "${BASE_TMP:?}"
          echo "[pre-push-gate] audit FAILED with a critical finding the merge-base does not carry. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        if ! findings_report "$BASE_OUT"; then
          echo "[pre-push-gate] audit FAILED and the merge-base audit failed without a findings report, so the comparison is inconclusive. Fix before pushing:" >&2
          echo "$AUDIT_OUT" | tail -40 >&2
          audit_block
        fi
        rm -rf "${BASE_TMP:?}"
        echo "[pre-push-gate] audit FAILED, but the merge-base $MB fails the same audit, so the critical is inherited, not new. Pushing; fix the inherited finding soon." >&2
        echo "$AUDIT_OUT" | tail -8 >&2
      fi
    fi
  fi
fi

if [ "$PROJECT_TYPE" = "terraform" ]; then
  command -v terraform >/dev/null 2>&1 || exit 0
  run_step "terraform fmt" "terraform fmt -check -recursive"
  run_step "terraform validate" "terraform validate"
fi

echo "[pre-push-gate] All checks passed." >&2
exit 0
