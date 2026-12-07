#!/bin/bash
# load-env.sh - sourced by identify-mp3.sh and yt-mp3.sh (Bash 3.2 compatible).
#
# load_env [file]
#   Load KEY=VALUE pairs from .env next to this file (or from [file]).
#   Variables already set to a non-empty value in the environment win, and
#   blank values in the file are ignored. The file is parsed, never executed.

load_env() {
    local env_file="${1:-}"

    if [ -z "$env_file" ]; then
        env_file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env"
    fi
    [ -f "$env_file" ] || return 0

    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        case "$line" in
            ""|\#*) continue ;;
        esac
        line=${line#export }
        key=${line%%=*}
        value=${line#*=}
        case "$key" in
            ""|*[!A-Za-z0-9_]*|[0-9]*) continue ;;
        esac
        case "$value" in
            \"*\") value=${value#\"}; value=${value%\"} ;;
            \'*\') value=${value#\'}; value=${value%\'} ;;
        esac
        if [ -z "${!key:-}" ] && [ -n "$value" ]; then
            export "$key=$value"
        fi
    done < "$env_file"
}
