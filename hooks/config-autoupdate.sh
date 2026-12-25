#!/bin/bash
# SessionStart hook (matcher: startup).
# Fast-forwards the agent config checkout to its remote default branch, so a
# merged pull request goes live on the next session without a manual pull. Does
# the same for the knowledge base when KNOWLEDGE_BASE_DIR is set.
# Non-blocking: it always exits 0.
#
# The sandbox keeps the live checkout read-only to agent commands, so a pull
# from inside a session fails halfway. Hooks run outside the sandbox, which
# makes this hook the one place that can update the checkout. It only
# fast-forwards, and only a clean checkout on the default branch, so it never
# touches local work. Untracked files do not count as local work. A clean
# checkout left on a branch that is gone from the remote, as after a merge,
# first switches back to the default branch.
#
# The checkout resolves through config_repo_dir in hooks/lib/config-repo.sh.
#
# Bypass with SKIP_CONFIG_AUTOUPDATE=1 or SKIP_KNOWLEDGE_BASE_AUTOUPDATE=1.

# shellcheck source=lib/local-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/local-env.sh"
# shellcheck source=lib/config-repo.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/config-repo.sh"

say() { echo "[config-autoupdate] $1"; }

# fast_forward <repo> <label> <Label>: updates one checkout, or says why not.
fast_forward() {
  local repo="$1" label="$2" title="$3" default clean branch behind
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 0

  default=$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
  default=${default#origin/}
  default=${default:-main}

  # A slow network or a credential prompt must not hold up the session start.
  export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=5}"
  if ! GIT_TERMINAL_PROMPT=0 git -C "$repo" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=5 \
    fetch --quiet origin "$default" 2>/dev/null; then
    return 0
  fi

  clean=1
  [ -z "$(git -C "$repo" status --porcelain --untracked-files=no)" ] || clean=0

  # A branch that was pushed and is now gone from the remote was merged or
  # dropped, so a clean checkout returns to the default branch. The branch and
  # its commits stay; only the checkout moves.
  branch=$(git -C "$repo" branch --show-current)
  if [ -n "$branch" ] && [ "$branch" != "$default" ] && [ "$clean" -eq 1 ] \
    && git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    GIT_TERMINAL_PROMPT=0 git -C "$repo" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1
    if [ $? -eq 2 ] && git -C "$repo" switch --quiet "$default" 2>/dev/null; then
      say "Switched $label from $branch, which is gone from origin, back to $default."
      branch=$default
    fi
  fi

  behind=$(git -C "$repo" rev-list --count "HEAD..origin/$default" 2>/dev/null)
  [ "${behind:-0}" -gt 0 ] || return 0

  if [ "$branch" != "$default" ]; then
    say "$title in $repo is on ${branch:-a detached HEAD}, so $behind merged commits on $default are not live. Make changes in a worktree."
    return 0
  fi
  if [ "$clean" -eq 0 ]; then
    say "$title in $repo has local changes, so $behind merged commits are not live."
    return 0
  fi

  if git -C "$repo" merge --ff-only --quiet "origin/$default" >/dev/null 2>&1; then
    say "Updated $label to $(git -C "$repo" log -1 --format='%h %s')."
  else
    say "$title in $repo could not fast-forward to origin/$default."
  fi
}

if [ "${SKIP_CONFIG_AUTOUPDATE:-}" != "1" ] \
  && REPO=$(config_repo_dir "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"); then
  fast_forward "$REPO" "agent config" "Agent config"
fi
if [ "${SKIP_KNOWLEDGE_BASE_AUTOUPDATE:-}" != "1" ] && [ -n "${KNOWLEDGE_BASE_DIR:-}" ]; then
  fast_forward "$KNOWLEDGE_BASE_DIR" "knowledge base" "Knowledge base"
fi
exit 0
