#!/bin/bash
# Tests for hooks/lib/local-env.sh: which lines count and what wins.

set -u

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/harness.sh
. "$PROJECT_DIR/tests/lib/harness.sh"
harness_init local-env
export AGENT_LOCAL_ENV="$TEST_ROOT/local.env"

# value <name>: what a hook sees for the variable after loading the file.
value() { bash -c '. "$1"; printf "%s" "${!2-unset}"' _ "$PROJECT_DIR/hooks/lib/local-env.sh" "$1"; }
is() { [ "$(value "$1")" = "$2" ]; }

unset SKIP_PROSE_GATE SKIP_PUSH_GATE KNOWLEDGE_BASE_DIR KNOWLEDGE_BASE_INDEX KNOWLEDGE_BASE_GATE FOO
check "a missing file sets nothing" is SKIP_PROSE_GATE unset

cat > "$AGENT_LOCAL_ENV" <<'ENV'
# SKIP_PUSH_GATE=1
SKIP_PROSE_GATE=1   # personal choice
KNOWLEDGE_BASE_DIR=~/notes
KNOWLEDGE_BASE_INDEX="System map.md"
FOO=bar
PATH=/nowhere
KNOWLEDGE_BASE_GATE=$(touch "$AGENT_LOCAL_ENV.ran")
ENV
check "a SKIP_ line is read without its comment" is SKIP_PROSE_GATE 1
check "a commented line is ignored" is SKIP_PUSH_GATE unset
check "a leading ~ expands" is KNOWLEDGE_BASE_DIR "$HOME/notes"
check "a quoted value keeps its space" is KNOWLEDGE_BASE_INDEX "System map.md"
check "another name is ignored" is FOO unset
check "PATH cannot be changed" is PATH "$PATH"
check "a command in a value never runs" not [ -e "$AGENT_LOCAL_ENV.ran" ]
check "the environment wins over the file" [ "$(SKIP_PROSE_GATE=0 value SKIP_PROSE_GATE)" = 0 ]

finish
