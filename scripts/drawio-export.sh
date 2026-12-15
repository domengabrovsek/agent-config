#!/bin/bash -p
# Exports the first page of a draw.io diagram to a PNG next to it, with the
# draw.io desktop app. Electron cannot start inside the Claude Code sandbox,
# so agents run this outside it through one excludedCommands entry,
# `~/.agents/scripts/drawio-export.sh *`.
#
# Usage: drawio-export.sh <dir>/<name>.drawio
#
# Writes <dir>/<name>.png and nothing else. The diagram must be a regular file
# under ~/dev. Its directory may be relative to the current directory. The
# script renders into a private temp directory and moves the result into
# place only when it is a PNG. It refuses a symlinked diagram or destination,
# and re-checks the written file, so a planted link cannot redirect the write.
#
# draw.io runs under its own sandbox-exec profile, because it renders an
# agent-written diagram. The profile blocks IP traffic and denies reads and
# writes under HOME except draw.io's own Library folders and the user's fonts.
# So an image URL or file:// reference in the diagram cannot reach a blocked
# host or put a protected file into the PNG.
#
# HOME and PATH are fixed, and bash -p skips BASH_ENV, because agents set the
# caller's environment. Only the draw.io binary at its install path runs.
#
# Exit codes: 0 exported, 1 refused or export failed, 2 usage error.

set -euo pipefail
PATH=/usr/bin:/bin
export PATH
umask 022

die() { echo "drawio-export: $1" >&2; exit 1; }

# passwd_home: prints the account's home from the user database, not $HOME.
passwd_home() {
  local user
  user=$(id -un)
  case "$user" in ''|*[!A-Za-z0-9._-]*) die "unexpected user name: $user" ;; esac
  eval "printf '%s\n' ~$user"
}

# The test suite rewrites these six lines.
HOME=$(passwd_home)
DEV_ROOT="$HOME/dev"
DRAWIO=/Applications/draw.io.app/Contents/MacOS/draw.io
TMP_ROOT=/tmp
SANDBOX_EXEC=/usr/bin/sandbox-exec
LIMIT=60

case "${1:-}" in -h|--help) sed -n '2,/^[^#]/s/^# \{0,1\}//p' "$0"; exit 0 ;; esac
[ $# -eq 1 ] || { echo "Usage: drawio-export.sh <dir>/<name>.drawio" >&2; exit 2; }
export HOME

SRC_ARG="$1"
case "$SRC_ARG" in *.drawio) ;; *) die "not a .drawio file: $SRC_ARG" ;; esac
case "$SRC_ARG" in */*) DIR_ARG="${SRC_ARG%/*}" ;; *) DIR_ARG=. ;; esac
[ -n "$DIR_ARG" ] || DIR_ARG=/
NAME="${SRC_ARG##*/}"
STEM="${NAME%.drawio}"
case "$STEM" in ''|.*|*[!A-Za-z0-9._-]*) die "diagram name must be letters, digits, dots, hyphens, or underscores: $NAME" ;; esac

[ -x "$DRAWIO" ] || die "draw.io is not installed at $DRAWIO"
[ -x "$SANDBOX_EXEC" ] || die "sandbox-exec is missing at $SANDBOX_EXEC"
case "$HOME" in /*) ;; *) die "unexpected home: $HOME" ;; esac
case "$HOME" in *[!A-Za-z0-9._/-]*) die "unexpected home: $HOME" ;; esac
DEV_REAL=$(cd -P -- "$DEV_ROOT" 2>/dev/null && pwd -P) || die "no $DEV_ROOT"
DIR=$(cd -P -- "$DIR_ARG" 2>/dev/null && pwd -P) || die "no such directory: $DIR_ARG"
case "$DIR/" in "$DEV_REAL"/*) ;; *) die "diagram is outside $DEV_REAL: $DIR/$NAME" ;; esac
SRC="$DIR/$NAME"
[ -f "$SRC" ] && [ ! -L "$SRC" ] || die "not a regular file: $SRC"
OUT="$STEM.png"
if [ -e "$DIR/$OUT" ] || [ -L "$DIR/$OUT" ]; then
  [ -f "$DIR/$OUT" ] && [ ! -L "$DIR/$OUT" ] || die "destination is not a regular file: $DIR/$OUT"
fi

TMP=$(mktemp -d "$TMP_ROOT/drawio-export.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf -- "$TMP"' EXIT
# file_id [-L] <path>: inode and link count. macOS reports another device for
# /dev/fd/N, so the device stays out. GNU stat first: its -f prints file
# system status instead of failing.
file_id() { stat -c '%i:%h' "$@" 2>/dev/null || stat -f '%i:%l' "$@"; }
# Open the diagram once, then check that the open file is the regular,
# unlinked file at its path. A symlink or hard link swapped in after the
# check above cannot point the unsandboxed read at a protected file.
exec 3< "$SRC" || die "cannot open $SRC"
OPENED=$(file_id -L /dev/fd/3) || die "cannot stat the open diagram"
AT_PATH=$(file_id "$SRC") || die "cannot stat $SRC"
[ -f "$SRC" ] && [ ! -L "$SRC" ] && [ "$OPENED" = "$AT_PATH" ] && [ "${AT_PATH##*:}" = 1 ] \
  || die "diagram changed, or has more than one link: $SRC"
cat <&3 > "$TMP/in.drawio" || die "cannot copy $SRC"
exec 3<&-
L="$HOME/Library"
PROFILE="(version 1)
(allow default)
(deny network-outbound (remote ip \"*:*\"))
(deny file-read* file-write* (subpath \"$HOME\"))
(allow file-read-metadata)
(allow file-read* file-write*
  (subpath \"$L/Application Support/draw.io\")
  (subpath \"$L/Caches/draw.io\")
  (subpath \"$L/Caches/com.jgraph.drawio.desktop\")
  (subpath \"$L/HTTPStorages/com.jgraph.drawio.desktop\")
  (subpath \"$L/Logs/draw.io\"))
(allow file-read* (subpath \"$L/Fonts\"))"
# draw.io's CLI counts every flag it does not know as an extra input file and
# exits with "too many arguments", so no bare Chromium switch can be passed.
# Chromium cannot start its own sandbox inside this profile, so
# ELECTRON_DISABLE_SANDBOX hands confinement to the profile. Chromium reads
# --use-mock-keychain anywhere in argv, so it rides as the value of --quality,
# a JPEG-only option a PNG export ignores. It keeps Electron from asking for
# the login keychain over Mach IPC, which the profile cannot block, so no
# dialog hangs the export. A watchdog stops a hung export after LIMIT seconds.
# draw.io starts in the temp dir, because the profile denies reading the
# caller's directory under HOME and Electron fails without a readable cwd.
(cd -- "$TMP" && ELECTRON_DISABLE_SANDBOX=1 exec "$SANDBOX_EXEC" -p "$PROFILE" "$DRAWIO" \
  --export --format png --quality --use-mock-keychain \
  --output "$TMP/out.png" "$TMP/in.drawio") >"$TMP/log" 2>&1 &
PID=$!
# The watchdog stops its own sleep on TERM, so a finished export leaves none.
(
  sleep "$LIMIT" &
  SLEEP=$!
  trap 'kill "$SLEEP"; exit 0' TERM
  wait "$SLEEP" && touch "$TMP/timed-out" && kill "$PID"
) >/dev/null 2>&1 &
WATCH=$!
RC=0
wait "$PID" 2>/dev/null || RC=$?
{ kill "$WATCH" && wait "$WATCH"; } 2>/dev/null || true
if [ -e "$TMP/timed-out" ]; then
  tail -n 20 -- "$TMP/log" >&2
  die "draw.io did not finish within $LIMIT seconds for $SRC"
fi
[ "$RC" -eq 0 ] || { tail -n 20 -- "$TMP/log" >&2; die "draw.io export failed for $SRC"; }
[ -f "$TMP/out.png" ] && [ ! -L "$TMP/out.png" ] || { tail -n 20 -- "$TMP/log" >&2; die "draw.io wrote no PNG for $SRC"; }
[ "$(head -c 8 -- "$TMP/out.png" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ] || die "draw.io output is not a PNG"

# GNU stat first: its -f prints file system status instead of failing.
link_count() { stat -c %h -- "$1" 2>/dev/null || stat -f %l -- "$1"; }

cd -P -- "$DIR" && [ "$(pwd -P)" = "$DIR" ] || die "directory moved: $DIR"
# noclobber opens the stage with O_EXCL, so a file or symlink planted at its
# name fails the open instead of taking the write. umask 022 gives it mode 644.
STAGE="./.drawio-export.$$.$RANDOM"
set -C
exec 4> "$STAGE" || die "cannot write in $DIR"
set +C
# mv -h (BSD) and -T (GNU) rename onto a symlinked destination instead of
# moving into the directory it points to.
case "$(uname -s)" in Darwin) MV_FLAG=-h ;; *) MV_FLAG=-T ;; esac
if ! { cat -- "$TMP/out.png" >&4 && exec 4>&- && mv -f "$MV_FLAG" -- "$STAGE" "$OUT"; }; then
  rm -f -- "$STAGE"
  die "cannot write $DIR/$OUT"
fi
if [ -L "$OUT" ] || [ ! -f "$OUT" ] || [ "$(link_count "$OUT")" != 1 ] || ! cmp -s -- "$TMP/out.png" "$OUT"; then
  rm -f -- "$OUT"
  die "the written file changed under the export: $DIR/$OUT"
fi
echo "drawio-export: wrote $DIR/$OUT" >&2
