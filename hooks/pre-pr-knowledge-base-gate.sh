#!/bin/bash
# Pre-PR knowledge base gate: asks for a decision on the notes before a PR opens.
#
# PreToolUse hook on Bash(gh pr create *). Off unless KNOWLEDGE_BASE_DIR is set
# in the environment or in ~/.agents/local.env, and only for a repo that has a
# repos/<repo>.md note there. The decision is recorded with
# scripts/knowledge-base.sh and stays in the git dir, so a public PR never
# mentions a private knowledge base.
#
# KNOWLEDGE_BASE_GATE=warn adds the message as context instead of blocking.
# Exit 2 blocks the action and feeds the message back to the model.
# Bypass with SKIP_KNOWLEDGE_BASE_GATE=1.

# shellcheck source=lib/resolve-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/resolve-repo.sh"
# shellcheck source=lib/context.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/context.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"
# shellcheck source=lib/knowledge-base.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/knowledge-base.sh"

hook_read
kb_enabled || exit 0
hook_bypass SKIP_KNOWLEDGE_BASE_GATE && exit 0
gh_runs "$COMMAND" "$CWD" "pr create" || exit 0
git_args_ask_help && exit 0

DIR=$GIT_REPO_DIR
NOTE=$(kb_repo_note "$DIR") || exit 0
# A PR to the knowledge base is itself the note change.
kb_is_own_repo "$DIR" && exit 0
RECORD=$(kb_record_file "$DIR") || exit 0
BRANCH=$(git -C "$DIR" branch --show-current 2>/dev/null)
[ -n "$BRANCH" ] && [ "$(head -1 "$RECORD" 2>/dev/null)" = "$BRANCH" ] && exit 0

LINES=("No knowledge base decision is recorded for $BRANCH." "Repo note: $NOTE")
CITING=$(kb_citing_notes "$DIR")
[ -n "$CITING" ] && LINES+=("Notes that cite files this branch changes:" "$CITING")
LINES+=(
  "Check whether this change makes a note wrong or adds a connection between repos. Then record one, from the repo:"
  "  ~/.agents/scripts/knowledge-base.sh record updated <knowledge-base-pr-url>"
  "  ~/.agents/scripts/knowledge-base.sh record not-needed <reason>"
)

if [ "${KNOWLEDGE_BASE_GATE:-block}" = warn ]; then
  emit_context PreToolUse "$(printf '%s\n' "${LINES[@]}")"
  exit 0
fi
hook_block pre-pr-knowledge-base-gate SKIP_KNOWLEDGE_BASE_GATE "${LINES[@]}"
