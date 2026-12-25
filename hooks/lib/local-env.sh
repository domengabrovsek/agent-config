#!/bin/bash
# Loads the machine-local settings file into the hook's environment.
#
# The file is read as plain KEY=value lines and never sourced, so a line in it
# cannot run a command. Only SKIP_* and KNOWLEDGE_BASE_* names count, which
# keeps it from changing PATH or another variable a hook relies on. A variable
# already set in the environment wins over the file.
#
# Settings: templates/local.env.example. Location: AGENT_LOCAL_ENV, else
# ~/.agents/local.env. A missing file sets nothing.

load_local_env() {
  local file="${AGENT_LOCAL_ENV:-$HOME/.agents/local.env}" line name value
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*((SKIP|KNOWLEDGE_BASE)_[A-Z_]+)=(.*)$ ]] || continue
    name=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[3]}
    [ -z "${!name+x}" ] || continue
    if [[ "$value" =~ ^\"([^\"]*)\" ]] || [[ "$value" =~ ^\'([^\']*)\' ]]; then
      value=${BASH_REMATCH[1]}
    else
      value=${value%%[[:space:]]#*}
      value=${value%"${value##*[![:space:]]}"}
    fi
    # shellcheck disable=SC2088  # a literal ~ from the file, expanded here
    case "$value" in
      '~/'*) value="$HOME/${value#'~/'}" ;;
      '$HOME/'*) value="$HOME/${value#'$HOME/'}" ;;
    esac
    export "$name=$value"
  done < "$file"
}

load_local_env
