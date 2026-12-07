#!/usr/bin/env bash
# scripts/lib/load-config.sh  -  SOURCED by seed/make-seed.sh, not run directly.
#
# load_config REPO_DIR   exports every KEY=value found in the config files.
# Precedence (highest first): environment variable > config/lab.local.env > config/lab.env
# File format: KEY=value, one per line; lines starting with # are comments;
#              no inline comments; optional "..." or '...' around the value;
#              a leading ~ is expanded to $HOME; Windows CRLF line endings are tolerated.

# win_to_wsl 'C:\Users\me\Documents\x'  ->  /mnt/c/Users/me/Documents/x
win_to_wsl() {
  local p="$1" d rest
  if [[ $p =~ ^([A-Za-z]):[\\/](.*)$ ]]; then
    d="${BASH_REMATCH[1],,}"
    rest="${BASH_REMATCH[2]//\\//}"
    printf '/mnt/%s/%s\n' "$d" "$rest"
  else
    echo "win_to_wsl: not a Windows drive path: $p" >&2
    return 1
  fi
}

load_config() {
  local repo="$1" file line key val
  [ -f "$repo/config/lab.env" ] || { echo "ERROR: config/lab.env missing: cp config/lab.env.example config/lab.env" >&2; return 1; }
  for file in "$repo/config/lab.local.env" "$repo/config/lab.env"; do
    [ -f "$file" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      [[ $line =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      if [[ $val =~ ^\"(.*)\"$ ]] || [[ $val =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      val="${val/#\~/$HOME}"
      # already set (by the environment or by a higher-priority file): keep it
      [ -z "${!key+x}" ] || continue
      export "$key=$val"
    done < "$file"
  done
}

# need KEY...   stop with a clear message if a config value is missing or empty
need() {
  local k
  for k in "$@"; do
    [ -n "${!k:-}" ] || { echo "ERROR: config value $k is missing or empty (see config/lab.env)" >&2; exit 1; }
  done
}
