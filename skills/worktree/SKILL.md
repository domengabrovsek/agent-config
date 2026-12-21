---
name: worktree
description: "Creates an isolated git worktree for the current task, in this repo or a sibling repo with --repo, so the task never collides with the main checkout. Use when the user says '/worktree <slug>', '/worktree --repo <path> <slug>', or wants an isolated working copy for a new task."
---

Create a worktree for: $ARGUMENTS

## Slug

If $ARGUMENTS holds `--repo <path>`, take it out and follow [Another repo](#another-repo) after choosing the slug and branch. If $ARGUMENTS is still non-empty, treat the first argument as the slug.

If $ARGUMENTS is empty:

- If a plan file exists at `.claude/state/plans/<latest>.md` in the current project, derive slug from its basename (strip date prefix and `.md` extension).
- Else generate `<topic>-<6char-hex>` and report it.

The slug must be lowercase, hyphen-separated, no spaces.

## Branch type

Default to `feat/<slug>`. If the user's request looks like a bug fix, use `fix/<slug>`. For cleanups, `chore/<slug>`.

## Location

Worktrees live at `<repo-root>/.claude/worktrees/<slug>`, the directory Claude Code's `EnterWorktree` tool uses. Agent teammates with `isolation: "worktree"` land there too. The path sits inside the session's working directory, so the sandbox lets the session write to it.

## Steps

1. Find the repo root: `git rev-parse --show-toplevel`. Refuse if not inside a git repo.
2. Check that `git -C "<repo-root>" check-ignore -q .claude/worktrees/x` succeeds. If it fails, append `.claude/worktrees/` to `$(git rev-parse --git-common-dir)/info/exclude` now. Otherwise the main checkout lists every worktree as untracked.
3. If `<repo-root>/.claude/worktrees/<slug>` already exists, offer to enter it with `EnterWorktree` and `path` instead of creating a new one.
4. Create and enter the worktree with `EnterWorktree` and `name: "<slug>"`. It branches from `origin/<default-branch>` on a branch named `worktree-<slug>`, and moves the session into the worktree.
5. Move to the chosen branch name: `git switch --no-track -c "<branch>"`, then `git branch -D "worktree-<slug>"`. Do not use `git branch -m`: it rewrites `.git/config`, which the sandbox keeps read-only. The delete may warn that it cannot lock `.git/config`; the branch is still gone.
6. If step 2 had to add the exclude, also add `.claude/worktrees/` to `.gitignore` and commit it with the task. The exclude covers this clone only; the `.gitignore` entry covers every clone once it merges.
7. If `package-lock.json` exists, run `npm ci`. If only `package.json` exists, run `npm install --no-package-lock`, because `npm ci` needs a lockfile. The worktree holds only tracked files, and the push hooks need `node_modules`.
8. If `git config core.hooksPath` is `.husky/_` and `.husky/_` is missing, continue. The sandbox keeps `.husky` read-only, so the install cannot create it, and the commit and push gates copy it from the main worktree before the first commit.
9. Return the main checkout to the latest default branch: `bash ~/.agents/scripts/checkout-converge.sh "$PWD"`. It resolves the main checkout from the worktree, fast-forwards, checks out the default branch, and stashes a dirty tree with a named, findable message instead of leaving it behind.
10. Report the new working dir and branch name, then continue with the task.

A host without `EnterWorktree` creates the same layout itself: `git worktree add --no-track -b "<branch>" "<repo-root>/.claude/worktrees/<slug>" origin/<default-branch>`, then `cd` into it. Under the Claude Code sandbox, use `EnterWorktree` for the session's own repo. A sandboxed `git worktree add` fails on a base that tracks a protected path: `.husky`, or `.claude` settings, `hooks`, `skills`, `agents`, or `commands`. For another repo, `repo-worktree.sh` skips those paths and `worktree-fill-protected.sh` copies them.

`EnterWorktree` also changes `$TMPDIR`, so a file written there before the switch is gone after it. Keep PR and comment bodies in the session scratchpad.

## Another repo

With `--repo <path>`, the worktree goes in that repo instead of the session's repo. The session creates it and works there itself. It hands off to a new session only when the sandbox refuses.

### Create it in this session

Run this from a folder that holds the repos, such as a hub folder, not from inside another worktree. If the session is in a worktree, leave it first with `ExitWorktree` and `action: "keep"`.

1. Run `~/.agents/scripts/repo-worktree.sh "<path>" "<slug>" --branch "<branch>"`. Add `--base <ref>` when the user names a base. Never pass `--allow-protected` here.
   - A local branch with no worktree is checked out as it is. Leave out `--base` for it.
   - A branch that exists only on origin takes `--base <branch> --branch <branch>`.
   - If `<path>/.claude/worktrees/<slug>` already exists, do not run the script. If `<path>/.git/worktrees/<slug>/fill-protected` exists, run step 2 for it, which skips files already there. Then go to step 4.
2. If it exits 4, run the exact `~/.agents/scripts/worktree-fill-protected.sh <worktree>` line it prints, alone, with no pipe or redirect. A pre-tool hook rejects any other form.
3. If it printed `! git ... checkout` lines for drifted files, give them to the user and continue.
4. Enter it with `EnterWorktree` and `path: "<worktree>"`. The sandbox lets git write a repo's `.git` only while the session's working directory is a worktree of that repo.
5. Install dependencies as in steps 7 and 8 above.
6. Push with `git push origin <branch>`, never `-u`.

Finish every git write in a worktree before you switch away. To move to another repo, run `ExitWorktree` with `action: "keep"`, then repeat these steps there. A switch removes git write access to the worktree you left, and to its teammates' worktrees.

Hand off only when the script or `EnterWorktree` fails on a sandbox refusal. A session started inside a git repo can hit this on the sibling's `.git/worktrees/<name>`.

### Hand off to a new session

Build this command for the user's own terminal:

```bash
wt="$(~/.agents/scripts/repo-worktree.sh "<path>" "<slug>" --branch "<branch>" --allow-protected)" && cd "$wt" && claude '<task prompt>'
```

- Write `<path>` as an absolute path, because the user's terminal has its own cwd.
- Add `--base <ref>` when the user names a base.
- Write the task prompt so a fresh session can start without this conversation. Open it by asking that session to install dependencies as in steps 7 and 8 above, because the new worktree has no `node_modules`.
- Single-quote the prompt and write each `'` inside as `'\''`, so the shell expands nothing.
- If the worktree already exists, the script refuses it. Build this instead, which restores every missing protected file from the index:

  ```bash
  cd "<worktree>" && git ls-files --deleted -z -- ':(glob)**/.husky/**' ':(glob)**/.claude/settings.json' ':(glob)**/.claude/settings.local.json' ':(glob)**/.claude/hooks/**' ':(glob)**/.claude/skills/**' ':(glob)**/.claude/agents/**' ':(glob)**/.claude/commands/**' | git checkout-index -z --stdin && claude '<task prompt>'
  ```

Give the user the command and tell them to run it in a terminal, not with the `!` prefix, because `claude` needs its own terminal. Then stop. The command runs outside the sandbox, so it also checks out `.husky` and the `.claude` settings, `hooks`, `skills`, `agents`, and `commands`.

Never work around the sandbox for a sibling worktree. Do not use a raw `git worktree add`, clone the repo, use a sparse checkout, or pass `--allow-protected` from this session.

## After creation

The worktree is its own working tree, so the session can change files without colliding with the main checkout.

When work is done:

- Open a PR from the worktree's branch as normal.
- After merge, run `/worktree-merge` to clean up the worktree and remove the local branch. A `--repo` worktree needs nothing: the SessionEnd cleanup hook prunes it after merge, outside the sandbox.
