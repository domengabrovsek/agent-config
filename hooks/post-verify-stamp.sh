#!/bin/bash
# PostToolUse hook: after a foreground `npm run verify` succeeds on a clean
# tree, write HEAD to <git-dir>/agent-verify-passed. pre-pr-test-gate.sh reads
# that stamp before `gh pr create` and `gh pr ready`.
#
# The name differs from <git-dir>/verify-passed, which a repo's own verify
# script may write from inside the sandbox. Deny rules keep sandboxed commands
# and the Edit and Write tools away from agent-verify-passed, and this hook
# runs outside the sandbox, so only it can write the stamp the gate trusts.
#
# PostToolUse fires only when the Bash call exits 0, so success is the exit
# code of the whole command. The command must therefore be `npm run verify`
# alone: a pipe, a `;` or `||` would report another command's exit code, and
# a background run reports success when it starts, not when it ends. Only a
# leading `cd <dir> &&` and trailing output redirections are allowed around
# it. A redirect must point outside the repo or at an ignored path: an
# untracked log file makes the tree dirty.
#
# A VAR=value prefix, an npm_config_* setting or --ignore-scripts leaves no
# stamp, because npm_config_script_shell=/usr/bin/true or a skipped script
# exits 0 without running verify.
#
# A rejected run gets one note naming each matched cause and its fix; the
# hook never repeats the full list of requirements. Always exits 0. Bypass
# with SKIP_VERIFY_STAMP=1.

# shellcheck source=lib/local-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/local-env.sh"
[ "${SKIP_VERIFY_STAMP:-}" = "1" ] && exit 0

# shellcheck source=lib/resolve-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/resolve-repo.sh"
# shellcheck source=lib/find-up.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/find-up.sh"
# shellcheck source=lib/package-json.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/package-json.sh"
# shellcheck source=lib/context.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/context.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"

hook_read

case "$COMMAND" in
  *"npm run verify"*) ;;
  *) exit 0 ;;
esac

# verify:fast and other verify:* scripts never stamp and get no note.
printf '%s\n' "$COMMAND" | grep -qE 'npm run verify($|[[:space:];|&)])' || exit 0

CAUSES=()
add_cause() { CAUSES[${#CAUSES[@]}]="$1"; }
WORK="$COMMAND"
SHAPE=0

# emit_causes: print one note naming every matched cause and exit 0.
emit_causes() {
  local note="" cause
  for cause in "${CAUSES[@]}"; do
    if [ -z "$note" ]; then note="$cause"; else note="$note; $cause"; fi
  done
  emit_context PostToolUse "[verify-stamp] No verify stamp: $note."
  exit 0
}

if printf '%s\n' "$COMMAND" | grep -qiE 'npm_config_|--ignore-scripts'; then
  add_cause '`npm_config_*` or `--ignore-scripts` can skip the script (remove it)'
  SHAPE=1
fi
[ "$(echo "$INPUT" | jq -r '.tool_input.run_in_background // false')" = "true" ] \
  && add_cause 'the run was started in the background, so it had not finished (run it in the foreground)'
# A foreground run that outlives the Bash timeout moves to the background and
# reports success at that moment, before verify has finished.
[ -n "$(echo "$INPUT" | jq -r '.tool_response.backgroundTaskId // empty')" ] \
  && add_cause 'the run moved to the background at the Bash timeout (raise the timeout or run it in the foreground)'
[ "$(echo "$INPUT" | jq -r '.tool_response.interrupted // false')" = "true" ] \
  && add_cause 'the run was interrupted (rerun it)'

# A single plain `cd <dir> &&` may lead the command. Any other cd prefix is
# its own cause; leave WORK whole so later checks still see the command.
case "$WORK" in
  "cd "*"&&"*)
    # Only a single `cd <path>`: a `;` before the `&&` would name the wrong repo.
    PREFIX=${WORK%%"&&"*}
    if printf '%s\n' "$PREFIX" | grep -qE '^cd[[:space:]]+[^[:space:];|&]+[[:space:]]*$'; then
      WORK=${WORK#*&&}
      WORK=$(printf '%s\n' "$WORK" | sed -E 's/^[[:space:]]+//')
    else
      add_cause 'only one plain `cd <dir> &&` may come before the command (use one plain `cd`)'
      SHAPE=1
    fi
    ;;
esac

# `||` is a chain, not a pipe, so drop the pairs before testing for `|`.
PIPE_TEST=$(printf '%s\n' "$WORK" | sed 's/||//g')
case "$PIPE_TEST" in
  *"|"*)
    add_cause 'a pipe hides the exit code (run `npm run verify` without it)'
    SHAPE=1
    ;;
esac
case "$WORK" in
  *";"*|*"&&"*|*"||"*)
    add_cause 'a chained command can supply the exit code (run `npm run verify` alone)'
    SHAPE=1
    ;;
esac

# Strip trailing output redirections and remember their file targets. An fd
# duplicate such as `2>&1` has no path and is dropped on its own.
REDIRECT_TARGETS=()
while :; do
  if printf '%s\n' "$WORK" | grep -qE '[[:space:]]+[0-9]?>&[0-9-]+$'; then
    WORK=$(printf '%s\n' "$WORK" | sed -E 's/[[:space:]]+[0-9]?>&[0-9-]+$//')
    continue
  fi
  if printf '%s\n' "$WORK" | grep -qE '[[:space:]]+[0-9]?>>?[[:space:]]*[^[:space:]]+$'; then
    target=$(printf '%s\n' "$WORK" | sed -E 's/^.*[[:space:]]+[0-9]?>>?[[:space:]]*([^[:space:]]+)$/\1/')
    REDIRECT_TARGETS[${#REDIRECT_TARGETS[@]}]="$target"
    WORK=$(printf '%s\n' "$WORK" | sed -E 's/[[:space:]]+[0-9]?>>?[[:space:]]*[^[:space:]]+$//')
    continue
  fi
  break
done

if printf '%s\n' "$WORK" | grep -qE '^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)+'; then
  add_cause 'a leading environment assignment can change the script shell (remove it)'
  SHAPE=1
  WORK=$(printf '%s\n' "$WORK" | sed -E 's/^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)+//')
fi

WORK=$(printf '%s\n' "$WORK" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
if [ "$SHAPE" = 0 ] && [ "$WORK" != "npm run verify" ]; then
  add_cause 'the command is not exactly `npm run verify` plus a trailing redirect (run `cd <repo> && npm run verify` alone)'
fi

[ "${#CAUSES[@]}" -gt 0 ] && emit_causes

DIR=$(resolve_repo_dir "$COMMAND" "$CWD")
# The PostToolUse cwd may already be the cd target, so a relative cd path resolves twice.
[ -d "$DIR" ] || [ -z "$CWD" ] || DIR="$CWD"
# npm runs the script from the nearest package.json, as pre-pr-test-gate.sh reads it.
PACKAGE=$(find_up "$DIR" package.json) || exit 0
DIR=$(dirname "$PACKAGE")
cd "$DIR" || exit 0

has_script verify || exit 0

# A redirect inside the repo leaves an untracked file and dirties the tree, so
# name its target before the dirty check.
DIR=$(cd "$DIR" && pwd -P)
for target in "${REDIRECT_TARGETS[@]}"; do
  [ -n "$target" ] || continue
  case "$target" in
    /*) abs="$target" ;;
    *) abs="$DIR/$target" ;;
  esac
  target_dir=$(dirname "$abs")
  if resolved=$(cd "$target_dir" 2>/dev/null && pwd -P); then
    abs="$resolved/$(basename "$abs")"
  fi
  case "$abs" in
    "$DIR"/*)
      add_cause "the redirect writes \`$target\` inside the repo (point the log outside the repo or at an ignored path)"
      ;;
  esac
done
[ "${#CAUSES[@]}" -gt 0 ] && emit_causes

GIT_DIR=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || exit 0
HEAD_SHA=$(git rev-parse HEAD 2>/dev/null) || exit 0

# A dirty tree lists up to three entries, so the note says what to clean.
DIRTY_PATHS=$(git status --porcelain 2>/dev/null | sed -E 's/^.. //' | LC_ALL=C sort)
if [ -n "$DIRTY_PATHS" ]; then
  listed=""
  shown=0
  total=0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    total=$((total + 1))
    if [ "$shown" -lt 3 ]; then
      path=$(printf '%s' "$path" | tr -d '\r\n')
      if [ -z "$listed" ]; then listed="\`$path\`"; else listed="$listed, \`$path\`"; fi
      shown=$((shown + 1))
    fi
  done <<< "$DIRTY_PATHS"
  extra=""
  if [ "$total" -gt 3 ]; then
    extra=" and $((total - 3)) more"
  fi
  add_cause "the tree has uncommitted or untracked files: $listed$extra (commit, stash, or ignore them)"
  emit_causes
fi

printf '%s\n' "$HEAD_SHA" > "$GIT_DIR/agent-verify-passed" || exit 0

emit_context PostToolUse "[verify-stamp] Recorded a verify pass for HEAD $HEAD_SHA in $DIR."
exit 0
