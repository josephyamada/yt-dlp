#!/usr/bin/env bash
set -uo pipefail

# yt-mp3.sh - download YouTube audio as MP3, then identify and normalize each
# song as soon as it finishes downloading (so Ctrl-C only loses the song that
# is still downloading, never the ones already finished).
#
# Usage:
#   ./yt-mp3.sh [--playlist [--start S] [--max N]] [--no-identify] [--no-normalize] URL [URL ...]
#   --start S  begin at song S of each playlist (default 1)
#   --max N    songs to take from each playlist, counted from S (default 25,
#              or YT_PLAYLIST_MAX)
#
# Requires: yt-dlp, ffmpeg, identify-mp3.sh, normalize-mp3.sh (rsgain)
# Credentials are read from .env next to this script (see .env.sample);
# variables already set in the environment take precedence.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IDENTIFY_SCRIPT="$SCRIPT_DIR/identify-mp3.sh"
NORMALIZE_SCRIPT="$SCRIPT_DIR/normalize-mp3.sh"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"

if [[ -f "$SCRIPT_DIR/load-env.sh" ]]; then
    # shellcheck source=load-env.sh
    . "$SCRIPT_DIR/load-env.sh"
    load_env
fi

PLAYLIST_FLAG="--no-playlist"
PLAYLIST_MAX="${YT_PLAYLIST_MAX:-25}"
PLAYLIST_START=1
DO_IDENTIFY=1
DO_NORMALIZE=1
URLS=()

usage() {
    sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --playlist)     PLAYLIST_FLAG="--yes-playlist"; shift ;;
        --start)        [[ $# -ge 2 ]] || { echo "--start needs a number" >&2; exit 1; }
                        PLAYLIST_START="$2"; shift 2 ;;
        --max)          [[ $# -ge 2 ]] || { echo "--max needs a number" >&2; exit 1; }
                        PLAYLIST_MAX="$2"; shift 2 ;;
        --no-identify)  DO_IDENTIFY=0; shift ;;
        --no-normalize) DO_NORMALIZE=0; shift ;;
        -h|--help)      usage; exit 0 ;;
        --)             shift; while [[ $# -gt 0 ]]; do URLS+=("$1"); shift; done ;;
        -*)             echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *)              URLS+=("$1"); shift ;;
    esac
done

if ! [[ "$PLAYLIST_MAX" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: playlist max must be a positive whole number (got '$PLAYLIST_MAX')." >&2
    exit 1
fi

if ! [[ "$PLAYLIST_START" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: playlist start must be a positive whole number (got '$PLAYLIST_START')." >&2
    exit 1
fi

PLAYLIST_END=$((PLAYLIST_START + PLAYLIST_MAX - 1))

if [[ ${#URLS[@]} -eq 0 ]]; then
    usage >&2
    exit 1
fi

# yt-dlp: YTDLP_BIN, then PATH, then the copy in this repo.
if [[ -n "${YTDLP_BIN:-}" && -x "${YTDLP_BIN:-}" ]]; then
    YTDLP="$YTDLP_BIN"
elif command -v yt-dlp >/dev/null 2>&1; then
    YTDLP="$(command -v yt-dlp)"
elif [[ -x "$SCRIPT_DIR/yt-dlp" ]]; then
    YTDLP="$SCRIPT_DIR/yt-dlp"
else
    echo "Error: yt-dlp is not installed." >&2
    exit 1
fi

if [[ $DO_IDENTIFY -eq 1 && ! -f "$IDENTIFY_SCRIPT" ]]; then
    echo "Error: Song identification script not found: $IDENTIFY_SCRIPT" >&2
    exit 1
fi

if [[ $DO_NORMALIZE -eq 1 ]]; then
    if [[ ! -f "$NORMALIZE_SCRIPT" ]]; then
        echo "Error: Normalize script not found: $NORMALIZE_SCRIPT" >&2
        exit 1
    fi
    if ! command -v rsgain >/dev/null 2>&1; then
        echo "Warning: rsgain not installed; skipping normalization (make install-mp3-deps)."
        DO_NORMALIZE=0
    fi
fi

mkdir -p "$DOWNLOAD_DIR"

DOWNLOADED=0
IDENTIFIED=0
NORMALIZED=0
FAILED=0
CURRENT=""
RESULT_FILE="$(mktemp "${TMPDIR:-/tmp}/yt-mp3-result.XXXXXX")" || exit 1

print_summary() {
    echo
    echo "=============================================="
    echo "yt-mp3 summary"
    echo "=============================================="
    echo "Downloaded:       $DOWNLOADED"
    [[ $DO_IDENTIFY -eq 1 ]] && echo "Identified/renamed: $IDENTIFIED"
    [[ $DO_NORMALIZE -eq 1 ]] && echo "Normalized:       $NORMALIZED"
    echo "Needs attention:  $FAILED"
    echo "=============================================="
}

on_exit() {
    rm -f "$RESULT_FILE"
}
trap on_exit EXIT

on_interrupt() {
    echo
    echo "Interrupted."
    [[ -n "$CURRENT" ]] && echo "Was processing: $CURRENT"
    print_summary
    exit 130
}
trap on_interrupt INT TERM

# Identify then normalize one downloaded file. stdin is closed so ffmpeg /
# claude cannot consume the list of downloaded paths.
process_song() {
    local file="$1"
    local final="$file"

    CURRENT="$file"

    if [[ $DO_IDENTIFY -eq 1 ]]; then
        echo
        echo "Identifying: $file"
        : > "$RESULT_FILE"
        bash "$IDENTIFY_SCRIPT" --yes --result-file "$RESULT_FILE" "$file" </dev/null
        if [[ -s "$RESULT_FILE" ]]; then
            final="$(head -n 1 "$RESULT_FILE")"
        fi
        # identify-mp3.sh renames the file only when it identified the song.
        if [[ "$final" != "$file" ]]; then
            IDENTIFIED=$((IDENTIFIED + 1))
        else
            FAILED=$((FAILED + 1))
            echo "Warning: not identified or not renamed: $file"
        fi
    fi

    if [[ $DO_NORMALIZE -eq 1 && -f "$final" ]]; then
        echo
        echo "Normalizing: $final"
        if bash "$NORMALIZE_SCRIPT" "$final" </dev/null; then
            NORMALIZED=$((NORMALIZED + 1))
        else
            FAILED=$((FAILED + 1))
            echo "Warning: normalization failed: $final"
        fi
    fi

    CURRENT=""
}

echo "Downloading and converting to MP3 (each song is processed as it finishes)..."
[[ "$PLAYLIST_FLAG" == "--yes-playlist" ]] && echo "Playlist range: songs $PLAYLIST_START-$PLAYLIST_END of each playlist."

# yt-dlp prints each final path as soon as that song is done; the loop
# processes it while yt-dlp moves on to the next download.
while IFS= read -r file; do
    [[ -n "$file" && -f "$file" ]] || continue
    DOWNLOADED=$((DOWNLOADED + 1))
    echo
    echo "Downloaded: $file"
    process_song "$file"
done < <(
    "$YTDLP" \
        "$PLAYLIST_FLAG" \
        --playlist-start "$PLAYLIST_START" \
        --playlist-end "$PLAYLIST_END" \
        -x \
        -f bestaudio \
        --audio-format mp3 \
        --audio-quality 0 \
        -o "%(title)s [%(id)s].%(ext)s" \
        --embed-metadata \
        --parse-metadata "%(id)s:%(meta_youtube_id)s" \
        --ignore-errors \
        -P "$DOWNLOAD_DIR" \
        --sponsorblock-remove music_offtopic,sponsor,intro,outro \
        --no-progress \
        --print after_move:filepath \
        -- "${URLS[@]}"
)

if [[ $DOWNLOADED -eq 0 ]]; then
    echo "Error: nothing was downloaded." >&2
    exit 1
fi

print_summary
