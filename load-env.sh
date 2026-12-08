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

# set_env_var KEY VALUE [file]
#   Set KEY=VALUE in .env (next to this file by default): replaces an existing
#   KEY line or appends one, keeps every other line and the file's mode.
#   Refuses empty values and values containing whitespace, quotes, \, $ or `.
set_env_var() {
    local key="$1"
    local value="$2"
    local env_file="${3:-}"

    if [ -z "$env_file" ]; then
        env_file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env"
    fi

    case "$value" in
        ""|*[[:space:]\"\'\\\$\`]*) return 1 ;;
    esac

    local tmp mode="" found=0 line
    tmp=$(mktemp "${env_file}.XXXXXX") || return 1

    if [ -f "$env_file" ]; then
        mode=$(stat -f '%Lp' "$env_file" 2>/dev/null || stat -c '%a' "$env_file" 2>/dev/null)
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                "$key="*|"export $key="*)
                    if [ "$found" -eq 0 ]; then
                        printf '%s=%s\n' "$key" "$value"
                        found=1
                    fi
                    ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < "$env_file" > "$tmp"
    fi

    [ "$found" -eq 1 ] || printf '%s=%s\n' "$key" "$value" >> "$tmp"

    chmod "${mode:-600}" "$tmp" && mv -f "$tmp" "$env_file" || {
        rm -f "$tmp"
        return 1
    }
}

# validate_audd_token TOKEN
#   Sends AudD a request with no audio. AudD checks the token first, so:
#   returns 0 token accepted, 1 invalid/inactive, 2 usage limit reached,
#   3 could not reach AudD / unexpected reply.
validate_audd_token() {
    local token="$1"
    local resp code

    [ -n "$token" ] || return 1

    resp=$(curl --silent --max-time 30 -X POST "https://api.audd.io/" \
        -F "api_token=$token") || return 3
    printf '%s' "$resp" | jq -e '.status' >/dev/null 2>&1 || return 3

    code=$(printf '%s' "$resp" | jq -r '.error.error_code // empty' 2>/dev/null)
    case "$code" in
        900|901) return 1 ;;
        902) return 2 ;;
        *) return 0 ;;
    esac
}

# prompt_audd_token [timeout-seconds]
#   Ask on the terminal for a new AudD token (hidden input), verify it, save
#   it to .env and export it. Returns 0 only if a good token was saved.
prompt_audd_token() {
    local timeout="${1:-0}"
    local token rc
    local rargs=(-r -s)

    [ "$timeout" -gt 0 ] 2>/dev/null && rargs+=(-t "$timeout")

    printf 'Paste a new AudD API token (input hidden; Enter to skip): ' > /dev/tty
    if ! read "${rargs[@]}" token < /dev/tty; then
        echo
        echo "No token entered."
        return 1
    fi
    echo

    token=$(printf '%s' "$token" | tr -d '[:space:]')
    if [ -z "$token" ]; then
        echo "Skipped."
        return 1
    fi

    validate_audd_token "$token"
    rc=$?
    case "$rc" in
        1) echo "AudD rejected that token (invalid or inactive)."; return 1 ;;
        2) echo "That token has also reached its limit."; return 1 ;;
        3) echo "Could not reach AudD to verify the token; not saved."; return 1 ;;
    esac

    if ! set_env_var AUDD_API_TOKEN "$token"; then
        echo "Could not save the token to .env."
        return 1
    fi

    export AUDD_API_TOKEN="$token"
    echo "Token verified and saved to .env."
    return 0
}
