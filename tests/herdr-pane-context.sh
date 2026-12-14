#!/bin/bash
# Tests for hooks/herdr-pane-context.sh. A fake herdr on PATH records the
# report-metadata arguments; repos and worktrees live in a disposable dir.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
HOOK="$PROJECT_DIR/hooks/herdr-pane-context.sh"
harness_init -P herdr-pane-context
trap 'kill "${SERVER_PID:-}" 2>/dev/null; harness_cleanup' EXIT HUP INT TERM

LOG="$TEST_ROOT/herdr.log"
stub "$TEST_ROOT/bin" herdr <<EOF
#!/bin/bash
case "\$1 \$2" in
  "workspace get") printf '{"result":{"workspace":{"label":"%s"}}}\n' "\${FAKE_SPACE:-space-a}" ;;
  "pane list") printf '%s\n' "\${FAKE_PANES:-}" ;;
  *)
    tokens=\$(printf '%s\n' "\$@" | grep -c -- '-token\$')
    [ "\$tokens" -le 16 ] || exit 1
    printf '%s\n' "\$*" >>"$LOG" ;;
esac
EOF
SOCKET="$TEST_ROOT/herdr.sock"
VIEW_LOG="$TEST_ROOT/view.log"
python3 - "$SOCKET" "$VIEW_LOG" <<'PY_SERVER' &
import json, socket, sys
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
    server.bind(sys.argv[1])
    server.listen()
    while True:
        conn, _ = server.accept()
        with conn:
            request = json.loads(conn.recv(4096))
            with open(sys.argv[2], "a") as log:
                log.write(f"{request['method']} {request['params']['sort'][1]['field']['token']}\n")
            conn.sendall(b'{"result":{}}\n')
PY_SERVER
SERVER_PID=$!
for _ in $(seq 50); do
  [ -S "$SOCKET" ] || ! kill -0 "$SERVER_PID" 2>/dev/null && break
  sleep 0.1
done
if [ ! -S "$SOCKET" ]; then
  echo "Bail out! The fake herdr socket server did not start at $SOCKET" >&2
  exit 1
fi

REPO="$TEST_ROOT/my-repo"
make_repo "$REPO"
git -C "$REPO" worktree add -q -b feat/x "$TEST_ROOT/wt-x"
mkdir -p "$TEST_ROOT/plain"
git init -q -b main "$TEST_ROOT/plain2"
git init -q -b main "$TEST_ROOT/my spaced"
git clone -q --bare "$REPO" "$TEST_ROOT/bare-repo.git"
git -C "$TEST_ROOT/bare-repo.git" worktree add -q "$TEST_ROOT/bare-wt" main
SUPER="$TEST_ROOT/super"
git init -q -b main "$SUPER"
git -C "$SUPER" -c protocol.file.allow=always submodule add -q "$REPO" sub-repo

run_hook() {
  : >"$LOG"
  printf '%s' "$2" | PATH="$TEST_ROOT/bin:$PATH" HERDR_ENV="$1" HERDR_PANE_ID=w0:p1 \
    HERDR_SOCKET_PATH="$SOCKET" XDG_STATE_HOME="$TEST_ROOT/state" bash "$HOOK"
  sed -E 's/ --clear-token c[0-9]+//g' "$LOG"
}

expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else echo "  got: $2" >&2; fail "$1"; fi
}

prefix="pane report-metadata w0:p1 --source agent-config:pane-context"

expect "skips panes outside herdr" \
  "$(run_hook 0 "{\"cwd\":\"$REPO\"}")" ""

expect "reports repo and branch, clears wt in the main checkout" \
  "$(run_hook 1 "{\"cwd\":\"$REPO\"}")" \
  "$prefix --token repo=my-repo --token branch=main --clear-token wt"$'\n'"$prefix --clear-token icon --token c0=●"

expect "reports the parent repo and worktree name in a linked worktree" \
  "$(run_hook 1 "{\"cwd\":\"$TEST_ROOT/wt-x\"}")" \
  "$prefix --token repo=my-repo --token branch=feat/x --token wt=⎇ wt-x"$'\n'"$prefix --clear-token icon --token c0=●"

cwd_changed=$(printf '{"cwd":"%s","new_cwd":"%s"}' "$REPO" "$TEST_ROOT/wt-x")
expect "prefers new_cwd from CwdChanged" \
  "$(run_hook 1 "$cwd_changed")" \
  "$prefix --token repo=my-repo --token branch=feat/x --token wt=⎇ wt-x"$'\n'"$prefix --clear-token icon --token c0=●"

expect "names a submodule after its own checkout, not .git/modules" \
  "$(run_hook 1 "{\"cwd\":\"$SUPER/sub-repo\"}")" \
  "$prefix --token repo=sub-repo --token branch=main --clear-token wt"$'\n'"$prefix --clear-token icon --token c1=●"

expect "names a bare repo worktree after the bare repo" \
  "$(run_hook 1 "{\"cwd\":\"$TEST_ROOT/bare-wt\"}")" \
  "$prefix --token repo=bare-repo --token branch=main --token wt=⎇ bare-wt"$'\n'"$prefix --clear-token icon --token c2=●"

view_requests() {
  : >"$VIEW_LOG"
  run_hook 1 "{\"cwd\":\"$REPO\",\"hook_event_name\":\"SessionStart\",\"source\":\"$1\"}" >/dev/null
  cat "$VIEW_LOG"
}

expect "sorts the agent panel by repo on a fresh session start" \
  "$(view_requests startup)" "agent.view.set repo"

expect "leaves the agent view alone after /clear" \
  "$(view_requests clear)" ""

spaced_color() {
  FAKE_SPACE=space-c run_hook 1 "{\"cwd\":\"$TEST_ROOT/my spaced\"}" | grep -o 'c[0-9]*=●'
}
spaced_color >/dev/null
expect "keeps a repo with a space in its name on one color" \
  "$(spaced_color) $(grep -c 'my_spaced' "$TEST_ROOT/state/herdr/repo-colors")" "c0=● 1"

model_start=$(printf '{"cwd":"%s","hook_event_name":"SessionStart","source":"clear","model":"claude-opus-5-5[1m]"}' "$REPO")
expect "reports a short model name on SessionStart" \
  "$(run_hook 1 "$model_start" | grep -o 'model=.*')" "model=Opus 5.5"

parallel_dir="$TEST_ROOT/parallel"
for i in $(seq 6); do git init -q -b main "$parallel_dir/repo-$i"; done
pids=()
for i in $(seq 6); do
  FAKE_SPACE=space-p run_hook 1 "{\"cwd\":\"$parallel_dir/repo-$i\"}" >/dev/null &
  pids+=($!)
done
wait "${pids[@]}"
expect "gives parallel new repos distinct colors" \
  "$(awk '$1 == "space-p" { print $3 }' "$TEST_ROOT/state/herdr/repo-colors" | sort -u | wc -l | tr -d ' ')" "6"

: >"$TEST_ROOT/state/herdr/repo-colors.lock"
git init -q -b main "$TEST_ROOT/stale-lock"
expect "breaks a stale lock and releases it afterwards" \
  "$(FAKE_SPACE=space-s run_hook 1 "{\"cwd\":\"$TEST_ROOT/stale-lock\"}" | grep -o 'c[0-9]*=●') $([ -e "$TEST_ROOT/state/herdr/repo-colors.lock" ] && echo held || echo free)" \
  "c0=● free"

expect "starts each space at the first color" \
  "$(FAKE_SPACE=space-b run_hook 1 "{\"cwd\":\"$TEST_ROOT/plain2\"}" | grep -o 'c[0-9]*=●')" "c0=●"

for i in $(seq 4 14); do printf 'space-a filler-%s %s\n' "$i" "$((i - 1))" >>"$TEST_ROOT/state/herdr/repo-colors"; done
expect "gives each new repo in a space an unused color, then wraps after 14" \
  "$(run_hook 1 "{\"cwd\":\"$TEST_ROOT/plain2\"}" | grep -o 'c[0-9]*=●')" "c0=●"

expect "names the folder and clears the git tokens outside a git repo" \
  "$(run_hook 1 "{\"cwd\":\"$TEST_ROOT/plain\"}")" \
  "$prefix --token repo=plain --clear-token branch --clear-token wt"$'\n'"$prefix --clear-token icon"

pane() {
  printf '{"pane_id":"%s","workspace_id":"%s","agent":%s,"terminal_title_stripped":"%s","tokens":%s}' "$@"
}
headings() {
  FAKE_PANES="{\"result\":{\"panes\":[$1]}}" run_hook 1 "{\"cwd\":\"$REPO\"}" | tail -n +3 |
    sed 's/pane report-metadata //; s/ --source agent-config:pane-context//'
}
blank=$'\xe2\xa0\x80'
narrow=$'\xe2\x80\x8b'
on="--token pad=$narrow --token gap=$blank --token heading="
off="--token pad=$blank$blank --clear-token gap --clear-token heading"

expect "puts a heading on the first agent of each repo in a space" \
  "$(headings "$(pane w1:p1 w1 '"claude"' T '{"repo":"a","focus":"F"}'),$(pane w1:p2 w1 '"claude"' T '{"repo":"a","focus":"F","heading":"a"}'),$(pane w1:p3 w1 '"claude"' T '{"repo":"b","focus":"F"}'),$(pane w2:p1 w2 '"claude"' T '{"repo":"a","focus":"F"}')")" \
  "w1:p1 ${on}a --clear-token title
w1:p2 $off --clear-token title
w1:p3 ${on}b --clear-token title
w2:p1 ${on}a --clear-token title"

expect "shows the session title only on agents with no focus label" \
  "$(headings "$(pane w1:p1 w1 '"claude"' 'Fix it' '{"repo":"a","heading":"a"}'),$(pane w1:p2 w1 '"claude"' T '{"repo":"a","focus":"F","title":"T"}'),$(pane w1:p3 w1 '"claude"' 'Claude Code' '{"repo":"a"}')")" \
  "w1:p1 ${on}a --token title=Fix it
w1:p2 $off --clear-token title
w1:p3 $off --clear-token title"

expect "skips panes with no agent, but counts its own pane" \
  "$(headings "$(pane w0:p0 w0 null T '{"repo":"a"}'),$(pane w0:p1 w0 null 'Claude Code' '{"repo":"a"}')")" \
  "w0:p1 ${on}a --clear-token title"

expect "reports nothing when the headings are current" \
  "$(headings "$(pane w1:p1 w1 '"claude"' T '{"repo":"a","focus":"F","heading":"a","pad":"'"$narrow"'"}'),$(pane w1:p2 w1 '"claude"' T '{"repo":"a","title":"T","pad":"'"$blank$blank"'"}')")" ""

finish
