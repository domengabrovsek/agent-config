#!/bin/bash
# Memory kill records: one JSON line for each check the kernel killed for
# memory, so a retry on the same host is refused before it runs.
#
# A line holds the time, the host, the path of the repo's main checkout, HEAD,
# and a hash of the normalised command. It never holds the command text, which
# can carry a secret. Location: AGENT_OOM_KILLS, else
# ~/.cache/agent/oom-kills.jsonl. A record that cannot be written is skipped.
#
# A record can only refuse a run. No gate reads it as a pass, so a forged or
# deleted line cannot let an unchecked push or pull request through.

# shellcheck source=block-log.sh
. "$(dirname "${BASH_SOURCE[0]}")/block-log.sh"

OOM_FILE="${AGENT_OOM_KILLS:-$HOME/.cache/agent/oom-kills.jsonl}"
# Seconds a kill refuses its command. A working session is shorter than this,
# and a host whose memory the owner raised overnight runs the check again.
OOM_RETRY_WINDOW=21600
OOM_CHECK_RE='(^|[^[:alnum:]])(verify|typecheck|type-check|tsc|build|compile|tests?|lint|check|validate|knip|vitest|jest|pytest|playwright)([^[:alnum:]]|$)'
OOM_ASSIGN_RE='^[A-Za-z_][A-Za-z0-9_]*='
OOM_WRAPPER_ARG_RE='^(-.*|[0-9.]+[smhd]?)$'
OOM_REDIRECT_BARE_RE='^([0-9]*(>>?|<)|&>>?)$'
OOM_REDIRECT_RE='^([0-9]*[<>]|&>)'
OOM_KILLED_RE='Killed(: 9)?$'

# oom_checks <command>: prints each verify, typecheck, build, lint, or test
# call in the command, one per line, in a form that stays the same across
# spellings of one check. It drops leading VAR=value words, the wrappers env,
# command, builtin, exec, time, nice, nohup, timeout, npx, and bunx, a
# directory on the program name, redirections, --silent, and extra whitespace.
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
    [[ "$out" =~ $OOM_CHECK_RE ]] && printf '%s\n' "$out"
  done <<< "$text"
  return 0
}

# oom_killed <exit-code> <output>: succeeds when the kernel killed the command:
# exit 137, which is SIGKILL, or output whose last line ends in "Killed".
oom_killed() {
  local out="$2"
  [ "$1" = 137 ] && return 0
  [ "$1" = 0 ] && return 1
  out=${out%"${out##*[![:space:]]}"}
  [[ "$out" =~ $OOM_KILLED_RE ]]
}

# oom_repo <dir>: prints the resolved path of the main checkout above <dir>,
# so every worktree of a repo shares its records. Outside a repo it prints the
# resolved <dir>.
oom_repo() {
  local root
  root=$(hook_repo_root "$1" 2>/dev/null)
  (cd "${root:-$1}" 2>/dev/null && pwd -P)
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

# oom_recent: succeeds when the record file was written within the window. It
# starts no jq, so a host that never killed a check pays one file test on each
# Bash call.
oom_recent() {
  [ -s "$OOM_FILE" ] && [ ! -L "$OOM_FILE" ] || return 1
  [ -n "$(find "$OOM_FILE" -mmin "-$((OOM_RETRY_WINDOW / 60))" 2>/dev/null)" ]
}

# oom_record <repo> <head> <check> <time>: appends the line for one killed
# check. The time is UTC, as date -u +%Y-%m-%dT%H:%M:%SZ prints it.
oom_record() {
  local cmd
  cmd=$(printf '%s' "$3" | oom_hash)
  [ -n "$cmd" ] || return 0
  (
    umask 077
    mkdir -p "$(dirname "$OOM_FILE")" || exit 0
    # A link, or anything but a plain file, could send the line to a file the
    # agent chose.
    [ ! -L "$OOM_FILE" ] || exit 0
    [ ! -e "$OOM_FILE" ] || [ -f "$OOM_FILE" ] || exit 0
    jq -nc --arg ts "$4" --arg host "$(oom_host)" --arg repo "$1" --arg head "$2" --arg cmd "$cmd" \
      '{ts: $ts, host: $host, repo: $repo, head: $head, cmd: $cmd}' >> "$OOM_FILE"
  ) 2>/dev/null || true
  return 0
}

# oom_fresh_kill <repo> <check>: prints the time of the latest kill of <check>
# in <repo> on this host within the window, and fails when there is none. It
# reads the last 200 lines, skips a line that is not a record, and prints only
# a time that parsed as one, because the agent can write the file.
oom_fresh_kill() {
  local cmd ts
  [ -f "$OOM_FILE" ] || return 1
  cmd=$(printf '%s' "$2" | oom_hash)
  [ -n "$cmd" ] || return 1
  ts=$(tail -n 200 "$OOM_FILE" 2>/dev/null | jq -rR \
    --arg host "$(oom_host)" --arg repo "$1" --arg cmd "$cmd" --argjson window "$OOM_RETRY_WINDOW" '
      (try fromjson catch empty) | objects
      | select(.host == $host and .repo == $repo and .cmd == $cmd)
      | (.ts | strings) as $ts
      | (try ($ts | fromdateiso8601) catch empty) as $at
      | select((now - $at) < $window and (now - $at) > -300)
      | $ts' 2>/dev/null | tail -n 1)
  [ -n "$ts" ] || return 1
  printf '%s\n' "$ts"
}

# oom_message <check> <time>: the lines every refusal prints.
oom_message() {
  printf '%s\n' \
    "This host killed \`$1\` for memory at $2. It refuses that command for $((OOM_RETRY_WINDOW / 3600)) hours after a kill." \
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
