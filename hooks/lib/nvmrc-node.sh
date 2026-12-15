# shellcheck shell=bash
# Shared by agent-shell.sh, for Bash commands, and package-json.sh, for hooks.
# Hooks inherit the Claude Code process PATH, which holds no nvm node.

# _agent_nvmrc_node: puts the node named by the nearest .nvmrc first on PATH.
# A partial version such as `26` picks the newest installed match. An alias
# such as `lts/*` or a version that is not installed leaves PATH unchanged.
_agent_nvmrc_node() {
  local dir="$PWD" want="" match="" candidate rest
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  while [ -n "$dir" ]; do
    if [ -f "$dir/.nvmrc" ]; then
      want=$(tr -d ' \t\r\n' < "$dir/.nvmrc")
      break
    fi
    [ "$dir" = / ] && break
    dir=$(dirname "$dir")
  done
  want=${want#v}
  case "$want" in
    '' | *[!0-9.]*) return 0 ;;
  esac
  for candidate in "${NVM_DIR:-$HOME/.nvm}/versions/node/v$want" "${NVM_DIR:-$HOME/.nvm}/versions/node/v$want".*; do
    [ -x "$candidate/bin/node" ] || continue
    if [ -z "$match" ] || [ "$(printf '%s\n%s\n' "${match##*/v}" "${candidate##*/v}" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" = "${candidate##*/v}" ]; then
      match=$candidate
    fi
  done
  [ -n "$match" ] || return 0
  rest=$(printf '%s' "$PATH" | tr ':' '\n' | grep -vF "${NVM_DIR:-$HOME/.nvm}/versions/node/" | paste -sd: -)
  export PATH="$match/bin${rest:+:$rest}"
}
