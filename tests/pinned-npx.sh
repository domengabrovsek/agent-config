#!/bin/bash
# Checks that every package the config runs through npx names an exact version.
# An unpinned package runs whatever was published last, with the agent's access.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"

cd "$PROJECT_DIR" || exit 1

# unpinned_servers <file>: the npx packages in an MCP config with no exact version.
unpinned_servers() {
  jq -r '.mcpServers[] | select(.command == "npx") | .args[] | select(startswith("-") | not)
    | select(test("@[0-9]+\\.[0-9]+\\.[0-9]+$") | not)' "$1"
}
none() { [ -z "$("$@")" ]; }
diagnose() { "${LAST[@]}"; }

for f in .mcp.json pi/mcp.json; do
  LAST=(unpinned_servers "$f")
  check "$f pins every npx server" none unpinned_servers "$f"
done

# latest_uses: the tracked rules, skills and personas that run a package at @latest.
latest_uses() { git grep -nE 'npx [^ ]*@latest' -- rules skills agents AGENTS.md; }
LAST=(latest_uses)
check "no rule, skill or persona runs a package at @latest" none latest_uses

finish
