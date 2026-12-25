#!/bin/bash
# knowledge-base: find the notes for a repo, and record how a branch left them.
#
# Usage, from inside the repo:
#   knowledge-base.sh notes                  # notes to read, one path per line
#   knowledge-base.sh affected               # notes citing files this branch changes
#   knowledge-base.sh record updated <pr-url>
#   knowledge-base.sh record not-needed <reason>
#
# Prints nothing and exits 0 when KNOWLEDGE_BASE_DIR is not configured. The
# recorded outcome stays in the git dir and holds for the current branch only.
# hooks/pre-pr-knowledge-base-gate.sh reads it.
set -u

# ~/.agents/scripts is a symlink, so the physical dir comes before its parent.
LIB="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && cd .. && pwd)/hooks/lib"
# shellcheck source=../hooks/lib/local-env.sh
. "$LIB/local-env.sh"
# shellcheck source=../hooks/lib/knowledge-base.sh
. "$LIB/knowledge-base.sh"

usage() { sed -n '2,/^[^#]/s/^# \{0,1\}//p' "$0"; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  notes|affected|record) ;;
  *) usage >&2; exit 2 ;;
esac
kb_enabled || exit 0

case "$1" in
  notes)
    index="$KNOWLEDGE_BASE_DIR/${KNOWLEDGE_BASE_INDEX:-README.md}"
    [ -f "$index" ] && printf '%s\n' "$index"
    kb_repo_note "$PWD"
    exit 0
    ;;
  affected) kb_citing_notes "$PWD"; exit 0 ;;
esac

OUTCOME="${2:-}"
[ $# -ge 2 ] && shift 2
DETAIL="$*"
case "$OUTCOME" in
  updated)
    [[ "$DETAIL" =~ ^https://[^[:space:]]+/(pull|merge_requests)/[0-9]+$ ]] \
      || { echo "updated needs the URL of the knowledge base PR." >&2; exit 2; }
    ;;
  not-needed)
    [[ "$DETAIL" =~ [^[:space:]] ]] || { echo "not-needed needs a reason." >&2; exit 2; }
    ;;
  *) usage >&2; exit 2 ;;
esac
BRANCH=$(git branch --show-current 2>/dev/null)
FILE=$(kb_record_file "$PWD") && [ -n "$BRANCH" ] \
  || { echo "Run this from a branch of the repo you changed." >&2; exit 2; }
printf '%s\n%s: %s\n' "$BRANCH" "$OUTCOME" "$DETAIL" > "$FILE" || exit 1
echo "Recorded for $BRANCH: $OUTCOME: $DETAIL"
