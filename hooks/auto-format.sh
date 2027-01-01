#!/bin/bash
# Auto-format files after Write/Edit tool use.
# Formats with Prettier; a Biome project is formatted by post-edit-typecheck.sh.
# Exits 0 always (non-blocking) - formatting failure should not block edits.

# shellcheck source=lib/find-up.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/find-up.sh"
# shellcheck source=lib/package-json.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/package-json.sh"
# shellcheck source=lib/hook.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/hook.sh"

hook_read

# Skip if no file path or file doesn't exist
[ -z "$FILE" ] && exit 0
[ -f "$FILE" ] || exit 0

# Skip binary files, and lockfiles, which are text but generated.
file "$FILE" 2>/dev/null | grep -q "text" || exit 0
case "$FILE" in
  *.lock) exit 0 ;;
esac

PROJECT_ROOT=$(package_root "$(dirname "$FILE")") || exit 0
cd "$PROJECT_ROOT" || exit 0
_agent_nvmrc_node

# hooks/post-edit-typecheck.sh runs `biome check --write` on the same file.
# Both hooks run at once, so formatting here too would race its write. A
# workspace package inherits the Biome config at the monorepo root.
if find_up . biome.json biome.jsonc >/dev/null; then
  exit 0
fi

# Prettier runs only where the repo declares a config. Prettier's defaults
# would rewrite a repo with its own style, such as one formatted by standard.
# A workspace package inherits the config at the monorepo root.
PRETTIER_CONFIGS=(.prettierrc .prettierrc.json .prettierrc.json5 .prettierrc.yaml .prettierrc.yml
  .prettierrc.toml .prettierrc.js .prettierrc.mjs .prettierrc.cjs .prettierrc.ts .prettierrc.mts
  .prettierrc.cts prettier.config.js prettier.config.mjs prettier.config.cjs prettier.config.ts
  prettier.config.mts prettier.config.cts)
TOP=$(git rev-parse --show-toplevel 2>/dev/null) || TOP=.
if find_up . "${PRETTIER_CONFIGS[@]}" >/dev/null \
  || jq -e 'has("prettier")' package.json "$TOP/package.json" 2>/dev/null | grep -q true; then
  # --no-install: a repo with a config but no installed prettier must not make
  # npx download whatever version was published last.
  npx --no-install prettier --write "$FILE" 2>/dev/null
fi

exit 0
