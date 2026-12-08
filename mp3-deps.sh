#!/bin/bash
# mp3-deps.sh - sourced by identify-mp3.sh, normalize-mp3.sh and yt-mp3.sh.
#
# ensure_mp3_deps cmd...
#   Returns 0 if every command is installed. Otherwise the dependency check
#   runs through make (`make check-mp3-deps`), then offers to run
#   `make install-mp3-deps` (asks on the terminal; AUTO_INSTALL_DEPS=1 skips
#   the question; with no terminal it only prints the command to run).

ensure_mp3_deps() {
    local cmd missing=""
    local dir
    dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
    done
    [ -z "$missing" ] && return 0

    echo "Missing required tool(s):$missing" >&2

    if ! command -v make >/dev/null 2>&1 || [ ! -f "$dir/Makefile" ]; then
        echo "Install them (macOS: brew install$missing) and try again." >&2
        return 1
    fi

    echo "Running the dependency check: make check-mp3-deps" >&2
    make -s -C "$dir" check-mp3-deps >&2 2>/dev/null

    local answer="y"
    if [ "${AUTO_INSTALL_DEPS:-0}" != "1" ]; then
        if [ -t 0 ] && [ -r /dev/tty ]; then
            printf 'Run "make install-mp3-deps" now to install what is missing? [Y/n] ' >&2
            read -r -t "${YT_ASK_TIMEOUT:-100}" answer < /dev/tty || answer="n"
        else
            echo "Run this to install them: make -C \"$dir\" install-mp3-deps" >&2
            return 1
        fi
    fi

    case "$answer" in
        ""|y|Y|yes|YES|Yes) ;;
        *) echo "Not installing. Run: make -C \"$dir\" install-mp3-deps" >&2; return 1 ;;
    esac

    make -C "$dir" install-mp3-deps >&2 || return 1

    # Re-check: a fresh install may not be on this shell's PATH yet.
    hash -r 2>/dev/null
    missing=""
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
    done
    if [ -n "$missing" ]; then
        echo "Still missing:$missing (open a new shell or fix your PATH)." >&2
        return 1
    fi
    return 0
}
