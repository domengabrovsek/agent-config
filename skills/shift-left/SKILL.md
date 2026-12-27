---
name: shift-left
description: "Turns a caught mistake into a check that catches the next one earlier: a type, lint rule, hook, or test, proven by a failing run. Use when the user says 'shift left', or after fixing a mistake that the user or a reviewer caught."
---

Shift left on: $ARGUMENTS (default: the mistake just caught in this conversation)

A fix repairs one instance. The check stops the next one before a person has to find it.

## Steps

**why-no-hook:** each step depends on what the mistake was and which checks the repo already runs.

1. **Name the class**: state the mistake as a rule that other code could break. "This endpoint lacks a permission check" becomes "every endpoint has a permission check" `(review-time: see section note)`
2. **Find the gap**: look for an existing check that should have caught it. Repair or extend that check before adding a new one `(review-time: see section note)`
3. **Pick the earliest layer that can express the rule**, from the table below `(review-time: see section note)`
4. **Write the check for the whole class**: it covers code added later without anyone editing a list. Use the repo's existing linter, test runner, or hooks `(review-time: see section note)`
5. **See it fail**: run the check once without the fix, and confirm that it fails for this mistake. If the fix is already in, reverse only that change, run the check, then restore the fix `(review-time: see section note)`
6. **See it pass**: run it once with the fix. Confirm that a command the agent or CI already runs includes it `(review-time: see section note)`
7. **Remove the prose it replaces**: delete the instruction line that the check now enforces. If the repo tags rules by enforcement layer, update the tag instead `(review-time: see section note)`
8. **Report**: name the check and where it runs, and quote the failing output from step 5 `(review-time: see section note)`

## Layers, earliest first

| Layer | Fits |
| --- | --- |
| Design model, such as TLA+ | Concurrency or protocol errors, checked before any code exists. Propose it, because it needs its own tooling |
| Type | An invalid state or a missing argument that the compiler can reject |
| Lint rule or edit hook | A banned call, import, or pattern visible in one file |
| Unit or structural test | A rule across many files, such as every route declaring a permission |
| Integration test | Behavior that appears only across a real boundary |
| CI-only check | A check too slow to run locally |
| Instruction file | Project context or a subjective decision that no check can express |

## When to stop at the fix

- Skip the check for a one-off mistake, such as a typo or a misread request, and say so in one line `(review-time: recurrence is a judgment)`
- Propose the check instead of adding it when it needs a new dependency, fails on existing code outside this change, or is much larger than the fix `(review-time: cost against benefit is a judgment)`
- When no check can express the rule, propose one instruction line and say why a check cannot `(review-time: depends on what the rule means)`
