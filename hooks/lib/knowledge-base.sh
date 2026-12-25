#!/bin/bash
# Shared lookup for the optional knowledge base: a folder of Markdown notes, in
# its own git repo, that explains how several repos work together. Everything
# here is off until KNOWLEDGE_BASE_DIR names an existing folder.
#
# A repo takes part when the folder holds repos/<repo>.md, named after the
# repo's main checkout. Source lib/local-env.sh first.

# kb_enabled: succeeds when a knowledge base is configured and present.
kb_enabled() { [ -n "${KNOWLEDGE_BASE_DIR:-}" ] && [ -d "$KNOWLEDGE_BASE_DIR" ]; }

# kb_repo_name <dir>: prints the main checkout's folder name, also from a
# worktree, or fails outside a repo.
kb_repo_name() {
  local common
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  basename "${common%/.git}"
}

# kb_repo_note <dir>: prints the path of the repo's note, or fails without one.
kb_repo_note() {
  local name note
  name=$(kb_repo_name "$1") || return 1
  note="$KNOWLEDGE_BASE_DIR/repos/$name.md"
  [ -f "$note" ] && printf '%s\n' "$note"
}

# kb_is_own_repo <dir>: succeeds in the knowledge base's own checkout or worktree.
kb_is_own_repo() {
  local a b
  a=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  b=$(git -C "$KNOWLEDGE_BASE_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "$a" -ef "$b" ]
}

# kb_citing_notes <dir>: prints the notes that cite a file this branch changes,
# written in a note as <repo>/<path>.
kb_citing_notes() {
  local name base
  name=$(kb_repo_name "$1") || return 0
  base=$(git -C "$1" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || base=origin/main
  git -C "$1" -c core.quotePath=false diff --name-only "$base...HEAD" 2>/dev/null \
    | sed "s|^|$name/|" \
    | grep -rlF --include='*.md' --exclude-dir=.git --exclude-dir=.claude -f - "$KNOWLEDGE_BASE_DIR" 2>/dev/null \
    | sort
}

# kb_record_file <dir>: prints where this checkout keeps its outcome.
kb_record_file() {
  local dir
  dir=$(git -C "$1" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  printf '%s/knowledge-base-outcome\n' "$dir"
}
