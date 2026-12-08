#!/bin/bash
# set-audd-key.sh - verify a new AudD API token and save it to .env.
# Get a token at https://dashboard.audd.io (account signup is manual).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/load-env.sh"

for cmd in curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required." >&2; exit 1; }
done

[ -r /dev/tty ] || { echo "Error: needs a terminal to read the token." >&2; exit 1; }

prompt_audd_token 0
