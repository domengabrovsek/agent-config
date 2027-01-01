#!/bin/bash
# Tests for scripts/config-budget.sh. Each case runs a copy of the script in a
# scratch tree, because the script measures the tree it sits in.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"

harness_init config-budget

# words <n>: <n> words on one line.
words() { yes word | head -n "$1" | tr '\n' ' '; }

# tree <name>: a tree within every budget, with one rule, persona and skill.
tree() {
  local dir="$TEST_ROOT/$1"
  mkdir -p "$dir/scripts" "$dir/rules" "$dir/agents" "$dir/skills/one"
  cp "$PROJECT_DIR/scripts/config-budget.sh" "$dir/scripts/"
  echo "# Guidance" > "$dir/AGENTS.md"
  # The script's tag counts need one tag of each kind to find.
  printf '%s\n' '- A rule (hook)' '- Another rule (review-time: judgment)' > "$dir/rules/always.md"
  printf -- '---\nname: Expert\ndescription: Reviews one thing.\n---\n\nBody text.\n' > "$dir/agents/expert.md"
  printf -- '---\nname: one\ndescription: Does one thing.\n---\n\nBody text.\n' > "$dir/skills/one/SKILL.md"
  echo "$dir"
}
budget() { bash "$1/scripts/config-budget.sh"; }

small=$(tree small)
expect_exit --says "OK: within budget." "a small tree passes" 0 budget "$small"
check "it counts the persona description, not the body" grep -q "persona descriptions: 3 words" <<< "$OUT"
check "it counts the skill description, not the body" grep -q "skill descriptions: 16 characters" <<< "$OUT"

rules=$(tree rules)
words 5000 >> "$rules/rules/always.md"
expect_exit --says "always-loaded surface is" "too many always-loaded words fail" 1 budget "$rules"

scoped=$(tree scoped)
{ printf -- '---\npaths:\n  - "**/*.ts"\n---\n'; words 5000; } > "$scoped/rules/scoped.md"
expect_exit "a rule with paths: is not counted" 0 budget "$scoped"

persona=$(tree persona)
printf -- '---\nname: Expert\ndescription: %s\n---\n' "$(words 2000)" > "$persona/agents/expert.md"
expect_exit --says "persona descriptions are" "too many persona description words fail" 1 budget "$persona"

skill=$(tree skill)
printf -- '---\nname: one\ndescription: %s\n---\n' "$(words 4000)" > "$skill/skills/one/SKILL.md"
expect_exit --says "skill descriptions are" "too many skill description characters fail" 1 budget "$skill"

hidden=$(tree hidden)
printf -- '---\nname: one\ndescription: %s\ndisable-model-invocation: true\n---\n' "$(words 4000)" > "$hidden/skills/one/SKILL.md"
expect_exit "a skill the model cannot invoke is not counted" 0 budget "$hidden"

finish
