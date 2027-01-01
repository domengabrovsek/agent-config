#!/bin/bash
# Budget gate for the always-loaded surface: AGENTS.md plus every rule without
# paths: frontmatter, and the persona and skill descriptions a host lists in
# every session. The config reached ~8,300 words one reasonable bullet at a
# time; this fails the build when it starts growing back. Raising a budget is
# a deliberate edit to this file, reviewed in the same PR as the text that
# needs it.
set -euo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,/^[^#]/s/^# \{0,1\}//p' "$0"; exit 0 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MAX_WORDS=3950
MAX_REVIEW_TIME=100
MAX_PERSONA_WORDS=900
# A host cuts skill descriptions once the listing passes its own budget, and
# a cut description loses the words that trigger the skill.
MAX_SKILL_CHARS=9500

# description <file>: the frontmatter description of a persona or skill.
description() {
  awk '/^---$/ { n++; next } n == 1 && /^description:/ { sub(/^description:[[:space:]]*/, ""); print }' "$1"
}

# Claude Code loads a rule at launch unless its frontmatter scopes it with paths:.
has_paths() {
  awk 'NR == 1 && $0 != "---" { exit 1 }
       NR > 1 && $0 == "---" { exit 1 }
       /^paths:/ { found = 1; exit }
       END { exit !found }' "$1"
}

FILES=(AGENTS.md)
for f in rules/*.md; do
  has_paths "$f" || FILES+=("$f")
done

total=0
printf '%-38s %6s\n' "file" "words"
for f in "${FILES[@]}"; do
  w=$(wc -w < "$f" | tr -d ' ')
  total=$((total + w))
  printf '%-38s %6s\n' "$f" "$w"
done
printf '%-38s %6s  (~%s tokens)\n' "TOTAL" "$total" "$((total * 4 / 3))"

review=$(grep -hoE '\(review-time' "${FILES[@]}" | wc -l | tr -d ' ')
hook=$(grep -hoE '\(hook\)' "${FILES[@]}" | wc -l | tr -d ' ')
echo
echo "review-time bullets: $review (budget $MAX_REVIEW_TIME)"
echo "hook-backed bullets: $hook"

persona_words=$(for f in agents/*.md; do description "$f"; done | wc -w | tr -d ' ')
# A skill with disable-model-invocation is not listed to the model.
skill_chars=$(for f in skills/*/SKILL.md; do
  grep -q '^disable-model-invocation: true$' "$f" || description "$f"
done | wc -c | tr -d ' ')
echo "persona descriptions: $persona_words words (budget $MAX_PERSONA_WORDS)"
echo "skill descriptions: $skill_chars characters (budget $MAX_SKILL_CHARS)"

fail=0
if [ "$persona_words" -gt "$MAX_PERSONA_WORDS" ]; then
  echo "FAIL: persona descriptions are $persona_words words, budget is $MAX_PERSONA_WORDS." >&2
  echo "Shorten a description to what decides the routing, or raise the budget here on purpose." >&2
  fail=1
fi
if [ "$skill_chars" -gt "$MAX_SKILL_CHARS" ]; then
  echo "FAIL: skill descriptions are $skill_chars characters, budget is $MAX_SKILL_CHARS." >&2
  echo "Shorten a description to its triggers, or raise the budget here on purpose." >&2
  fail=1
fi
if [ "$total" -gt "$MAX_WORDS" ]; then
  echo "FAIL: always-loaded surface is $total words, budget is $MAX_WORDS." >&2
  echo "Cut a rule, move one behind a paths: trigger or a skill, or raise the budget here on purpose." >&2
  fail=1
fi
if [ "$review" -gt "$MAX_REVIEW_TIME" ]; then
  echo "FAIL: $review review-time bullets, budget is $MAX_REVIEW_TIME." >&2
  echo "Attention-dependent rules are the ones that get missed. Hook it, scope it, or drop it." >&2
  fail=1
fi

[ "$fail" -eq 0 ] && echo "OK: within budget."
exit "$fail"
