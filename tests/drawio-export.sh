#!/bin/bash
# Tests for scripts/drawio-export.sh: it writes only <name>.png next to a
# .drawio under the dev root, refuses symlinks and paths outside it, keeps a
# failed or non-PNG export out of the repo, and ignores the caller's HOME and
# PATH. A stub stands in for the draw.io app.

set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
harness_init -P drawio-export

REAL_HOME="$TEST_ROOT/home"
DEV="$REAL_HOME/dev"
TMP_ROOT="$TEST_ROOT/tmp"
APP="$TEST_ROOT/app"
mkdir -p "$DEV/repo/docs/diagrams" "$TMP_ROOT"
export HOME="$TEST_ROOT/caller-home"
mkdir -p "$HOME"

# The stub writes a PNG signature plus the diagram, so a test can tell which
# diagram was rendered. A diagram holding FAIL fails; NOTPNG writes text.
# Like the real CLI, it rejects any flag it does not know.
stub "$APP" draw.io <<'EOF'
#!/bin/bash
printf '%s\n' "HOME=$HOME" "PWD=$(pwd)" "SANDBOX_OFF=${ELECTRON_DISABLE_SANDBOX:-}" "$@" > "$(dirname "$0")/last-call"
out=""; in=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output) out="$2"; shift ;;
    --quality) shift ;;
    --export|--format|png) ;;
    -*) echo "error: too many arguments"; exit 1 ;;
    *) in="$1" ;;
  esac
  shift
done
grep -q FAIL "$in" && { echo "render error"; exit 1; }
grep -q SLOW "$in" && sleep 30
if grep -q NOTPNG "$in"; then echo text > "$out"; exit 0; fi
{ printf '\211PNG\r\n\032\n'; cat "$in"; } > "$out"
EOF

# The sandbox-exec stub keeps the profile it gets, then runs the command.
stub "$APP" sandbox-exec <<'EOF'
#!/bin/bash
[ "$1" = -p ] || exit 64
printf '%s\n' "$2" > "$(dirname "$0")/profile"
shift 2
exec "$@"
EOF

SCRIPT="$TEST_ROOT/drawio-export.sh"
sed -e "s|^HOME=\$(passwd_home)\$|HOME=\"$REAL_HOME\"|" \
  -e "s|^DRAWIO=.*|DRAWIO=\"$APP/draw.io\"|" \
  -e "s|^TMP_ROOT=.*|TMP_ROOT=\"$TMP_ROOT\"|" \
  -e "s|^SANDBOX_EXEC=.*|SANDBOX_EXEC=\"$APP/sandbox-exec\"|" \
  -e "s|^LIMIT=.*|LIMIT=3|" \
  "$PROJECT_DIR/scripts/drawio-export.sh" > "$SCRIPT"
chmod +x "$SCRIPT"

# A decoy cp first on PATH proves the caller's PATH is ignored.
DECOY="$TEST_ROOT/decoy"
stub "$DECOY" cp <<'EOF'
#!/bin/bash
echo ran >> "$(dirname "$0")/cp-ran"
exec /bin/cp "$@"
EOF

export_diagram() { PATH="$DECOY:$PATH" "$SCRIPT" "$@"; }

D="$DEV/repo/docs/diagrams"
printf 'flow\n' > "$D/flow.drawio"

expect_exit --says "wrote $D/flow.png" "exports an absolute path" 0 export_diagram "$D/flow.drawio"
check "the PNG holds the rendered diagram" grep -q flow "$D/flow.png"
check "draw.io gets the fixed HOME" grep -qx "HOME=$REAL_HOME" "$APP/last-call"
check "draw.io runs with IP traffic blocked" grep -qF '(deny network-outbound (remote ip "*:*"))' "$APP/profile"
check "draw.io cannot read or write the home folder" grep -qF "(deny file-read* file-write* (subpath \"$REAL_HOME\"))" "$APP/profile"
check "draw.io keeps its own support folder" grep -qF "(subpath \"$REAL_HOME/Library/Application Support/draw.io\")" "$APP/profile"
check "draw.io starts in its temp dir" grep -q "^PWD=$TMP_ROOT/drawio-export\." "$APP/last-call"
check "Chromium's own sandbox is off inside the profile" grep -qx -- SANDBOX_OFF=1 "$APP/last-call"
check "Electron skips the login keychain" grep -qx -- --use-mock-keychain "$APP/last-call"
check "the caller's PATH is ignored" [ ! -e "$DECOY/cp-ran" ]
check "no staging file is left" [ -z "$(find "$D" -name '.drawio-export.*')" ]
check "the temp dir is removed" [ -z "$(ls -A "$TMP_ROOT")" ]

printf 'flow v2\n' > "$D/flow.drawio"
# shellcheck disable=SC2034  # the harness's exited reads STATUS
OUT=$(cd "$DEV/repo" && export_diagram docs/diagrams/flow.drawio 2>&1)
# shellcheck disable=SC2034  # the harness's exited reads STATUS
STATUS=$?
check "a relative path from the repo overwrites the PNG" exited 0 grep -q "flow v2" "$D/flow.png"
(cd "$D" && export_diagram flow.drawio >/dev/null 2>&1)
check "a bare file name resolves in the current directory" [ $? -eq 0 ]

expect_exit "no argument is a usage error" 2 export_diagram
expect_exit "two arguments are a usage error" 2 export_diagram "$D/flow.drawio" "$D/flow.drawio"
expect_exit --says "not a .drawio file" "refuses another extension" 1 export_diagram "$D/flow.png"
expect_exit --says "not a regular file" "refuses a missing diagram" 1 export_diagram "$D/none.drawio"
printf 'x\n' > "$D/bad name.drawio"
expect_exit --says "diagram name must be" "refuses an unusual file name" 1 export_diagram "$D/bad name.drawio"

OUTSIDE="$TEST_ROOT/outside"
mkdir -p "$OUTSIDE"
printf 'x\n' > "$OUTSIDE/o.drawio"
expect_exit --says "outside" "refuses a diagram outside the dev root" 1 export_diagram "$OUTSIDE/o.drawio"
ln -s "$OUTSIDE" "$DEV/repo/linked"
expect_exit --says "outside" "refuses a symlinked directory leading outside" 1 export_diagram "$DEV/repo/linked/o.drawio"
check "writes nothing outside" [ ! -e "$OUTSIDE/o.png" ]
ln -s "$OUTSIDE/o.drawio" "$D/link.drawio"
expect_exit --says "not a regular file" "refuses a symlinked diagram" 1 export_diagram "$D/link.drawio"

printf 'x\n' > "$OUTSIDE/secret"
ln "$OUTSIDE/secret" "$D/hard.drawio"
expect_exit --says "more than one link" "refuses a hard-linked diagram" 1 export_diagram "$D/hard.drawio"
check "a refused diagram writes no PNG" [ ! -e "$D/hard.png" ]

printf 'x\n' > "$D/victim.drawio"
printf 'keep\n' > "$OUTSIDE/target"
ln -s "$OUTSIDE/target" "$D/victim.png"
expect_exit --says "destination is not a regular file" "refuses a symlinked destination" 1 export_diagram "$D/victim.drawio"
check "the link target is untouched" grep -qx keep "$OUTSIDE/target"
rm "$D/victim.png"
mkdir "$D/victim.png"
expect_exit --says "destination is not a regular file" "refuses a directory destination" 1 export_diagram "$D/victim.drawio"

printf 'FAIL\n' > "$D/broken.drawio"
expect_exit --says "render error" "a failed render passes on draw.io's output" 1 export_diagram "$D/broken.drawio"
check "a failed render writes no PNG" [ ! -e "$D/broken.png" ]
printf 'SLOW\n' > "$D/slow.drawio"
expect_exit --says "did not finish within 3 seconds" "stops a hung export" 1 export_diagram "$D/slow.drawio"
check "a hung export writes no PNG" [ ! -e "$D/slow.png" ]
printf 'NOTPNG\n' > "$D/text.drawio"
expect_exit --says "not a PNG" "refuses output that is not a PNG" 1 export_diagram "$D/text.drawio"
check "a non-PNG output stays out of the repo" [ ! -e "$D/text.png" ]
check "the temp dir is removed after a failure" [ -z "$(ls -A "$TMP_ROOT")" ]

sed -e "s|^DRAWIO=.*|DRAWIO=\"$TEST_ROOT/missing\"|" "$SCRIPT" > "$TEST_ROOT/no-app.sh"
chmod +x "$TEST_ROOT/no-app.sh"
expect_exit --says "draw.io is not installed" "says when draw.io is missing" 1 "$TEST_ROOT/no-app.sh" "$D/flow.drawio"
sed -e "s|^SANDBOX_EXEC=.*|SANDBOX_EXEC=\"$TEST_ROOT/missing\"|" "$SCRIPT" > "$TEST_ROOT/no-sandbox.sh"
chmod +x "$TEST_ROOT/no-sandbox.sh"
expect_exit --says "sandbox-exec is missing" "refuses to run draw.io without sandbox-exec" 1 "$TEST_ROOT/no-sandbox.sh" "$D/flow.drawio"

finish
