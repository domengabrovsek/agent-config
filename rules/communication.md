# Communication

**When to apply:** every interaction with the user.

Writing style lives in `AGENTS.md` under "Read this first". "Working with the user" there sets one question per turn, recommendation first, and a URL for anything linkable. This file adds the details.

**why-no-hook:** every rule here governs the phrasing and turn shape of free-form text sent to the user. Hooks fire on tool calls and never see a reply.

A one-line answer is a complete reply.

- Open with the answer. Add only the detail that changes what the user does next `(review-time: see section note)`
- Report finished work as what changed, where, and what is next. Leave out steps the user does not need `(review-time: see section note)`
- With many things to clarify, ask the single most blocking one. No stacking, no bundling, no "and also confirm X, Y, Z" `(review-time: see section note)`
- After the recommendation, ask for confirmation or pushback. An open "what do you think?" wastes a turn `(review-time: see section note)`
- Linkable means PRs, issues, Jira keys, commits, CI runs, dashboards, Sentry issues, and cloud console resources. Print the full URL, never a bare identifier. If you cannot build the URL, say so `(review-time: see section note)`

A skill instructing a different cadence loses to this file. Fix the skill rather than following it.
