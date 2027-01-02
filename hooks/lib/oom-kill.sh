#!/bin/bash
# Memory kill records: one JSON line for each check the kernel killed for
# memory, so a retry on the same host is refused before it runs.
#
# A line holds the time, the host, the path of the repo's main checkout, the
# package inside it, HEAD, and a hash of the normalised command. It never holds the command text, which
# can carry a secret. Location: AGENT_OOM_KILLS, else
# ~/.cache/agent/oom-kills.jsonl. A record that cannot be written is skipped.
#
# A record can only refuse a run. No gate reads it as a pass, so a forged or
# deleted line cannot let an unchecked push or pull request through. The agent
# can write the file, so a reader takes only a small plain file, never waits
# on it, and prints nothing from it but a time in the exact form written here.

# shellcheck source=block-log.sh
. "$(dirname "${BASH_SOURCE[0]}")/block-log.sh"

OOM_FILE="${AGENT_OOM_KILLS:-$HOME/.cache/agent/oom-kills.jsonl}"
# Seconds a kill refuses its command. A working session is shorter than this,
# and a host whose memory the owner raised overnight runs the check again.
OOM_RETRY_WINDOW=21600
# A write keeps 200 lines, far below this. A larger file is not a record file,
# and reading one could outlast a hook's timeout.
OOM_MAX_BYTES=262144
OOM_TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
OOM_CHECK_RE='(^|[^[:alnum:]])(verify|typecheck|type-check|tsc|build|compile|tests?|lint|check|validate|knip|vitest|jest|pytest|playwright)([^[:alnum:]]|$)'
OOM_ASSIGN_RE='^[A-Za-z_][A-Za-z0-9_]*='
OOM_WRAPPER_ARG_RE='^(-.*|[0-9.]+[smhd]?)$'
OOM_REDIRECT_BARE_RE='^([0-9]*(>>?|<)|&>>?)$'
OOM_REDIRECT_RE='^([0-9]*[<>]|&>)'
OOM_KILLED_RE='^Killed(: 9)?$'
OOM_YARN_KILLED='error Command failed with signal "SIGKILL".'

# oom_checks <command>: prints each verify, typecheck, build, lint, or test
# call in the command, one per line, in a form that stays the same across
# spellings of one check. It drops leading VAR=value words, the wrappers env,
# command, builtin, exec, time, nice, nohup, timeout, npx, and bunx, a
# directory on the program name, redirections, --silent, and extra whitespace.
# A guard or a file tool is never a check, whatever its arguments name.
# The split on shell operators ignores quoting. A quoted operator only yields
# odd segments, and those match nothing but the same text.
oom_checks() {
  local text="$1" nl=$'\n' seg word out skip wrapped
  local -a words
  text=${text//&&/$nl}
  text=${text//||/$nl}
  text=${text//[;|()]/$nl}
  while IFS= read -r seg; do
    read -r -a words <<< "$seg"
    out="" skip=0 wrapped=0
    for word in ${words[@]+"${words[@]}"}; do
      if [ "$skip" = 1 ]; then skip=0; continue; fi
      if [[ "$word" =~ $OOM_REDIRECT_BARE_RE ]]; then skip=1; continue; fi
      [[ "$word" =~ $OOM_REDIRECT_RE ]] && continue
      [ "$word" = --silent ] && continue
      if [ -z "$out" ]; then
        [[ "$word" =~ $OOM_ASSIGN_RE ]] && continue
        case "$word" in
          env|command|builtin|exec|time|nice|nohup|timeout|npx|bunx) wrapped=1; continue ;;
        esac
        [ "$wrapped" = 1 ] && [[ "$word" =~ $OOM_WRAPPER_ARG_RE ]] && continue
        word=${word##*/}
      fi
      out="${out:+$out }$word"
    done
    case "${out%% *}" in
      test|'['|'[['|echo|printf|cat|tee|grep|rg|ls|cd|rm|mkdir|cp|mv|touch|head|tail|sed|awk|find|git|gh) continue ;;
    esac
    [[ "$out" =~ $OOM_CHECK_RE ]] && printf '%s\n' "$out"
  done <<< "$text"
  return 0
}

# oom_killed <exit-code> <output>: succeeds when the kernel killed the command.
# npm ends with the signal of a killed script, so the exit code is 137. A
# failed run also counts when its last line is "Killed", the shell's whole
# notice, or when one whole line is the report Yarn 1 prints before it exits
# 1. A line that only holds those words is test output.
oom_killed() {
  local out="$2" nl=$'\n'
  [ "$1" = 137 ] && return 0
  [ "$1" = 0 ] && return 1
  case "$nl$out$nl" in
    *"$nl$OOM_YARN_KILLED$nl"*) return 0 ;;
  esac
  out=${out%"${out##*[![:space:]]}"}
  out=${out##*"$nl"}
  out=${out#"${out%%[![:space:]]*}"}
  [[ "$out" =~ $OOM_KILLED_RE ]]
}

# oom_place <dir>: sets where a check in <dir> runs, for oom_record and
# oom_fresh_kill. OOM_REPO is the resolved main checkout, so every worktree of
# a repo shares its records. OOM_DIR is the nearest directory at or above
# <dir> that holds a package.json, as a path inside the checkout, so a kill in
# one package of a repo does not refuse the others. It is empty at the top,
# and in a checkout with no package.json. Outside a repo OOM_REPO is that
# package directory, else <dir>. Fails when <dir> cannot be entered.
oom_place() {
  local dir top pkg="" root
  OOM_REPO=""
  OOM_DIR=""
  dir=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  top=$dir
  while :; do
    [ -n "$pkg" ] || [ ! -f "$top/package.json" ] || pkg=$top
    if [ -d "$top/.git" ] || [ -f "$top/.git" ]; then break; fi
    if [ "$top" = / ]; then
      OOM_REPO=${pkg:-$dir}
      return 0
    fi
    top=$(dirname "$top")
  done
  root=$(hook_repo_root "$top" 2>/dev/null)
  OOM_REPO=$(cd "${root:-$top}" 2>/dev/null && pwd -P) || OOM_REPO=$top
  pkg=${pkg:-$top}
  OOM_DIR=${pkg#"$top"}
  OOM_DIR=${OOM_DIR#/}
}

# oom_hash: prints the SHA256 digest of stdin, or nothing when no tool
# computes one.
oom_hash() {
  local sum
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(sha256sum)
  else
    sum=$(shasum -a 256 2>/dev/null)
  fi
  printf '%s\n' "${sum%% *}"
}

# oom_host: this host's name, kept to plain characters.
oom_host() {
  local host="${HOSTNAME:-$(hostname 2>/dev/null)}"
  printf '%s\n' "${host//[^A-Za-z0-9._-]/_}"
}

# oom_readable [find-test...]: succeeds when the record file is a plain file,
# not a link, not empty, within the size limit, and passes the find tests.
# -maxdepth 0 keeps find on that one path.
oom_readable() {
  [ -f "$OOM_FILE" ] && [ ! -L "$OOM_FILE" ] && [ -s "$OOM_FILE" ] || return 1
  [ -n "$(find "$OOM_FILE" -maxdepth 0 -type f -size "-$((OOM_MAX_BYTES + 1))c" "$@" 2>/dev/null)" ]
}

# oom_recent: succeeds when a readable record file was written within the
# window. It starts no jq, so a host that never killed a check pays a file
# test on each Bash call.
oom_recent() {
  oom_readable -mmin "-$((OOM_RETRY_WINDOW / 60))"
}

# oom_record <head> <check> <time>: adds the line for one killed check at the
# place oom_place set, and keeps the last 200 lines. The time is UTC, as
# date -u +%Y-%m-%dT%H:%M:%SZ prints it. The new file replaces the old one by
# rename.
oom_record() {
  local cmd tmp
  cmd=$(printf '%s' "$2" | oom_hash)
  [ -n "$cmd" ] && [ -n "$OOM_REPO" ] || return 0
  (
    umask 077
    mkdir -p "$(dirname "$OOM_FILE")" || exit 0
    # A link, or anything but a plain file, could send the line to a file the
    # agent chose.
    [ ! -L "$OOM_FILE" ] || exit 0
    [ ! -e "$OOM_FILE" ] || [ -f "$OOM_FILE" ] || exit 0
    tmp=$(mktemp "$OOM_FILE.XXXXXX") || exit 0
    # An oversized file is not read, so its lines are dropped.
    if oom_readable; then
      tail -n 199 "$OOM_FILE" | tail -c "$((OOM_MAX_BYTES / 2))" > "$tmp"
    fi
    if jq -nc --arg ts "$3" --arg host "$(oom_host)" --arg repo "$OOM_REPO" --arg dir "$OOM_DIR" \
      --arg head "$1" --arg cmd "$cmd" \
      '{ts: $ts, host: $host, repo: $repo, dir: $dir, head: $head, cmd: $cmd}' >> "$tmp"; then
      mv -f "$tmp" "$OOM_FILE"
    fi
    rm -f "$tmp"
  ) 2>/dev/null || true
  return 0
}

# oom_fresh_kill <check>: prints the time of the latest kill of <check> on
# this host, at the place oom_place set, within the window. It fails when
# there is none. It skips a line that is not a record, and a record whose time
# has any other form, so no other text from the file reaches a message.
oom_fresh_kill() {
  local cmd ts
  oom_recent || return 1
  cmd=$(printf '%s' "$1" | oom_hash)
  [ -n "$cmd" ] && [ -n "$OOM_REPO" ] || return 1
  ts=$(tail -c "$OOM_MAX_BYTES" "$OOM_FILE" 2>/dev/null | jq -rR \
    --arg host "$(oom_host)" --arg repo "$OOM_REPO" --arg dir "$OOM_DIR" --arg cmd "$cmd" \
    --arg form "$OOM_TIME_RE" --argjson window "$OOM_RETRY_WINDOW" '
      (try fromjson catch empty) | objects
      | select(.host == $host and .repo == $repo and (.dir // "") == $dir and .cmd == $cmd)
      | (.ts | strings) as $ts
      # The length check holds whatever a line anchor matches in this jq.
      | select(($ts | length) == 20 and ($ts | test($form)))
      | (try ($ts | fromdateiso8601) catch empty) as $at
      | select((now - $at) < $window and (now - $at) > -300)
      | $ts' 2>/dev/null | tail -n 1)
  [[ "$ts" =~ $OOM_TIME_RE ]] || return 1
  printf '%s\n' "$ts"
}

# oom_message <check> <time>: the lines every refusal prints. A time in any
# other form is not printed.
oom_message() {
  local at="$2"
  [[ "$at" =~ $OOM_TIME_RE ]] || at="an unknown time"
  printf '%s\n' \
    "This host killed \`$1\` for memory at $at. It refuses that command for $((OOM_RETRY_WINDOW / 3600)) hours after a kill." \
    "Do not retry it here, and do not look for a way around it: another form of the same check needs the same memory." \
    "Stop and tell the user. The work is safe on its branch." \
    "Run the command on a host with more memory."
}

# oom_block <hook> <bypass-var> <check> <time> [line...]: blocks with the
# message and any lines after it. The caller sources hook.sh.
oom_block() {
  local name="$1" bypass="$2" line
  local -a lines=()
  while IFS= read -r line; do
    lines[${#lines[@]}]="$line"
  done < <(oom_message "$3" "$4")
  shift 4
  hook_block "$name" "$bypass" "${lines[@]}" "$@"
}
