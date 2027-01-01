#!/bin/bash
# Checks that every package the config runs through npx names an exact version.
# An unpinned package runs whatever was published last, with the agent's access.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"

cd "$PROJECT_DIR" || exit 1

harness_init pinned-npx

# unpinned_servers <file>: each npx server in an MCP config whose package, the
# first argument that is not a flag, is missing or has no exact version.
unpinned_servers() {
  jq -r '.mcpServers | to_entries[] | select(.value.command == "npx")
    | .key as $name
    | ([(.value.args // [])[] | select(startswith("-") | not)][0] // "") as $package
    | select($package | test("@[0-9]+\\.[0-9]+\\.[0-9]+$") | not)
    | "\($name): \($package)"' "$1"
}

# Commands a project installs for itself, which npx runs from node_modules.
LOCAL_BINS="tsc"

# unpinned_uses <path>...: each npx call in the tracked text under the paths
# whose package, the first word that is not a flag, has no exact version. A
# call with --no-install cannot download, and a shell comment runs nothing.
unpinned_uses() {
  git grep -nE 'npx ' -- "$@" | while IFS= read -r line; do
    case "$line" in *.sh:*) [[ "${line#*:*:}" =~ ^[[:space:]]*# ]] && continue ;; esac
    grep -oE 'npx( +-[^ ]+)* +[^ -][^ `]*' <<< "$line" | while IFS= read -r call; do
      package=${call##* }
      case " $call " in *" --no-install "*) continue ;; esac
      case " $LOCAL_BINS " in *" $package "*) continue ;; esac
      [[ "$package" =~ @[0-9]+\.[0-9]+\.[0-9]+$ ]] || echo "${line%%:*}:$(cut -d: -f2 <<< "$line"):$call"
    done
  done
}

none() { [ -z "$("$@")" ]; }
diagnose() { "${LAST[@]}"; }

for f in .mcp.json pi/mcp.json; do
  LAST=(unpinned_servers "$f")
  check "$f pins every npx server" none unpinned_servers "$f"
done

LAST=(unpinned_uses rules skills agents AGENTS.md references templates hooks scripts)
check "no rule, skill, persona, hook or script runs an unpinned package" none "${LAST[@]}"

echo
echo "== the checks catch each unpinned form =="
eq() {
  if [ "$1" = "$2" ]; then pass "$3"; else echo "    want $2, got $1" >&2; fail "$3"; fi
}
LAST=(true)
cat > "$TEST_ROOT/mcp.json" <<'JSON'
{"mcpServers": {
  "pinned": {"command": "npx", "args": ["-y", "@scope/pkg@1.2.3", "--browser", "chromium"]},
  "latest": {"command": "npx", "args": ["-y", "pkg@latest"]},
  "bare": {"command": "npx", "args": ["pkg"]},
  "empty": {"command": "npx"},
  "remote": {"url": "https://example.test/mcp"}
}}
JSON
eq "$(unpinned_servers "$TEST_ROOT/mcp.json" | tr '\n' ',')" "latest: pkg@latest,bare: pkg,empty: ," \
  "an MCP server at latest, with no version, or with no package is reported"

FIXTURE="$TEST_ROOT/repo"
mkdir -p "$FIXTURE/rules"
printf '%s\n' \
  '1. `npx pkg@1.2.3 docs`' \
  '2. `npx pkg@latest docs`' \
  '3. `npx -y pkg@latest docs`' \
  '4. `npx pkg docs`' \
  '5. `npx tsc --noEmit`' \
  '6. `npx --no-install pkg docs`' > "$FIXTURE/rules/sample.md"
mkdir -p "$FIXTURE/hooks"
printf '%s\n' '# A bare `npx pkg` would download it.' 'npx pkg --write' > "$FIXTURE/hooks/sample.sh"
make_repo "$FIXTURE" >/dev/null
eq "$(cd "$FIXTURE" && unpinned_uses rules | cut -d: -f2 | tr '\n' ',')" "2,3,4," \
  "a rule at latest, behind a flag, or with no version is reported"
eq "$(cd "$FIXTURE" && unpinned_uses hooks | cut -d: -f1,2)" "hooks/sample.sh:2" \
  "a hook's command is reported and its comment is not"

finish
