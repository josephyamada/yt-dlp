#!/usr/bin/env bash
set -uo pipefail

# yt-mp3.sh - download YouTube audio as MP3, then identify and normalize each
# song as soon as it finishes downloading (so Ctrl-C only loses the song that
# is still downloading, never the ones already finished).
#
# Usage:
#   ./yt-mp3.sh [options] URL [URL ...]
#
# DEFAULTS
#   Playlists      A playlist URL downloads the whole playlist (multiple
#                  songs). Use --no-playlist to take only the single video.
#   Start          Song 1. Use --start S to skip ahead to song S.
#   Batch size     100 songs (--max N or YT_PLAYLIST_MAX). After every N
#                  completed downloads the script pauses and asks whether to
#                  continue.
#   Ask timeout    100 seconds (YT_ASK_TIMEOUT). No answer, "n", or no
#                  terminal to ask on = stop automatically.
#   Ctrl-C         Stops yt-dlp and deletes the incomplete download in
#                  progress. Songs that finished are kept (and were already
#                  identified and normalized as they arrived).
#   Per song       Identify and rename (identify-mp3.sh --yes), then add
#                  ReplayGain tags (normalize-mp3.sh). Use --no-identify /
#                  --no-normalize to skip either.
#   Output         ~/Downloads (DOWNLOAD_DIR), named "Title [videoid].mp3".
#   Credentials    Read from .env next to this script (see .env.sample);
#                  variables already set in the environment take precedence.
#
# Options:
#   --no-playlist     only the single video, even for a playlist URL
#   --playlist        download the whole playlist (the default)
#   --start S         begin at song S of each playlist
#   --max N           ask whether to continue after every N downloads
#   --no-identify     skip identify-mp3.sh
#   --no-normalize    skip normalize-mp3.sh
#   -h, --help        show this help
#
# Requires: yt-dlp, ffmpeg, identify-mp3.sh, normalize-mp3.sh (rsgain)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IDENTIFY_SCRIPT="$SCRIPT_DIR/identify-mp3.sh"
NORMALIZE_SCRIPT="$SCRIPT_DIR/normalize-mp3.sh"

if [[ -f "$SCRIPT_DIR/load-env.sh" ]]; then
    # shellcheck source=load-env.sh
    . "$SCRIPT_DIR/load-env.sh"
    load_env
fi

if [[ -f "$SCRIPT_DIR/mp3-deps.sh" ]]; then
    # shellcheck source=mp3-deps.sh
    . "$SCRIPT_DIR/mp3-deps.sh"
else
    ensure_mp3_deps() { :; }
fi

DOWNLOAD_DIR="${DOWNLOAD_DIR:-$HOME/Downloads}"
PLAYLIST_FLAG="--yes-playlist"
PLAYLIST_MAX="${YT_PLAYLIST_MAX:-100}"
ASK_TIMEOUT="${YT_ASK_TIMEOUT:-100}"
PLAYLIST_START=1
DO_IDENTIFY=1
DO_NORMALIZE=1
URLS=()

# Remember whether we have a terminal to ask questions on.
HAVE_TTY=0
[[ -t 0 && -r /dev/tty ]] && HAVE_TTY=1

usage() {
    sed -n '3,40p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --playlist)     PLAYLIST_FLAG="--yes-playlist"; shift ;;
        --no-playlist)  PLAYLIST_FLAG="--no-playlist"; shift ;;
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

for pair in "playlist max:$PLAYLIST_MAX" "playlist start:$PLAYLIST_START" "ask timeout:$ASK_TIMEOUT"; do
    if ! [[ "${pair#*:}" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: ${pair%%:*} must be a positive whole number (got '${pair#*:}')." >&2
        exit 1
    fi
done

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
    if ! ensure_mp3_deps rsgain; then
        echo "Warning: rsgain not installed; skipping normalization."
        DO_NORMALIZE=0
    fi
fi

ensure_mp3_deps ffmpeg jq curl || exit 1

mkdir -p "$DOWNLOAD_DIR"

DOWNLOADED=0
IDENTIFIED=0
NORMALIZED=0
FAILED=0
CURRENT=""
STOP_REASON=""
RESULT_FILE="$(mktemp "${TMPDIR:-/tmp}/yt-mp3-result.XXXXXX")" || exit 1
WORK="$(mktemp -d "${TMPDIR:-/tmp}/yt-mp3-work.XXXXXX")" || exit 1
FIFO="$WORK/paths"
STARTED="$WORK/started"     # ids yt-dlp began downloading (one per line)
FINISHED="$WORK/finished"   # ids yt-dlp completely finished
# identify-mp3.sh creates this file when AudD's quota is reached, so later
# songs (each a separate identify-mp3.sh process) skip AudD.
AUDD_QUOTA_FLAG="$WORK/audd_quota_reached"
export AUDD_QUOTA_FLAG
AUDD_SKIPPED=0
AUDD_ANNOUNCED=0
mkfifo "$FIFO" || exit 1
: > "$STARTED"
: > "$FINISHED"
YT_PID=""

print_summary() {
    echo
    echo "=============================================="
    echo "yt-mp3 summary"
    echo "=============================================="
    echo "Downloaded:       $DOWNLOADED"
    [[ $DO_IDENTIFY -eq 1 ]] && echo "Identified/renamed: $IDENTIFIED"
    [[ $DO_NORMALIZE -eq 1 ]] && echo "Normalized:       $NORMALIZED"
    echo "Needs attention:  $FAILED"
    if [[ -e "$AUDD_QUOTA_FLAG" ]]; then
        echo "AudD quota:       reached; skipped AudD for $AUDD_SKIPPED later song(s)"
    fi
    [[ -n "$STOP_REASON" ]] && echo "Stopped:          $STOP_REASON"
    echo "=============================================="
}

# Signal yt-dlp and its ffmpeg children.
signal_ytdlp() {
    local sig="$1"
    [[ -n "$YT_PID" ]] || return 0
    pkill -"$sig" -P "$YT_PID" 2>/dev/null
    kill -"$sig" "$YT_PID" 2>/dev/null
    return 0
}

ytdlp_alive() {
    [[ -n "$YT_PID" ]] && kill -0 "$YT_PID" 2>/dev/null
}

# Stop yt-dlp for good (CONT first so a paused process can receive TERM).
# Needed because --ignore-errors makes yt-dlp treat an interrupted conversion
# as a per-video error and carry on with the next one.
stop_ytdlp() {
    if ytdlp_alive; then
        signal_ytdlp CONT
        signal_ytdlp TERM
        sleep 1
        signal_ytdlp KILL
    fi
    return 0
}

# Delete the download that was in progress when we stopped: yt-dlp's last
# started id, if it never finished. Removes partial/intermediate files
# (.part, .ytdl, .temp, anything created since that download began).
cleanup_incomplete() {
    local id f removed=0

    id="$(tail -n 1 "$STARTED" 2>/dev/null)"
    [[ -n "$id" && "$id" != */* ]] || return 0
    grep -Fxq -- "$id" "$FINISHED" 2>/dev/null && return 0

    while IFS= read -r f; do
        [[ -f "$f" ]] || continue
        case "$f" in
            *.part|*.ytdl|*.part-*|*.temp.*) ;;
            *) [[ "$STARTED" -nt "$f" ]] && continue ;;   # older: not ours
        esac
        rm -f -- "$f" && { echo "Removed incomplete: $f"; removed=1; }
    done < <(find "$DOWNLOAD_DIR" -maxdepth 1 -type f -name "*\\[$id\\]*" 2>/dev/null)

    [[ $removed -eq 1 ]] || echo "No incomplete files to remove for: $id"
    return 0
}

on_exit() {
    stop_ytdlp
    rm -f "$RESULT_FILE" "$FIFO" "$STARTED" "$FINISHED" "$AUDD_QUOTA_FLAG"
    rmdir "$WORK" 2>/dev/null
}
trap on_exit EXIT

on_interrupt() {
    echo
    echo "Interrupted."
    [[ -n "$CURRENT" ]] && echo "Was processing: $CURRENT"
    stop_ytdlp
    cleanup_incomplete
    STOP_REASON="interrupted (Ctrl-C)"
    print_summary
    exit 130
}
trap on_interrupt INT TERM

# Ask whether to keep going. Returns 0 to continue; anything else stops.
ask_continue() {
    local answer=""

    if [[ $HAVE_TTY -ne 1 ]]; then
        echo "Reached $DOWNLOADED downloads and there is no terminal to ask on; stopping."
        return 1
    fi

    echo
    printf 'Downloaded %d song(s) so far. Download up to %d more? [y/N] (stops automatically in %ds): ' \
        "$DOWNLOADED" "$PLAYLIST_MAX" "$ASK_TIMEOUT"

    if ! read -r -t "$ASK_TIMEOUT" answer < /dev/tty; then
        echo
        echo "No answer within ${ASK_TIMEOUT}s; stopping."
        return 1
    fi

    case "$answer" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) echo "Stopping."; return 1 ;;
    esac
}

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
        [[ -e "$AUDD_QUOTA_FLAG" ]] && AUDD_SKIPPED=$((AUDD_SKIPPED + 1))
        bash "$IDENTIFY_SCRIPT" --yes --result-file "$RESULT_FILE" "$file" </dev/null
        if [[ -s "$RESULT_FILE" ]]; then
            final="$(head -n 1 "$RESULT_FILE")"
        fi
        if [[ -e "$AUDD_QUOTA_FLAG" && $AUDD_ANNOUNCED -eq 0 ]]; then
            AUDD_ANNOUNCED=1
            echo
            echo "!! AudD quota reached. AudD will be skipped for the rest of this run;"
            echo "!! ACRCloud, lyrics, YouTube metadata and Claude are still used."
            echo "!! Put a new AUDD_API_TOKEN in .env to use AudD again on the next run."
            # Offer to set up a new key right now (pauses yt-dlp meanwhile).
            if [[ $HAVE_TTY -eq 1 ]] && declare -F prompt_audd_token >/dev/null; then
                echo
                signal_ytdlp STOP
                if prompt_audd_token "$ASK_TIMEOUT"; then
                    rm -f "$AUDD_QUOTA_FLAG"
                    AUDD_ANNOUNCED=0
                fi
                signal_ytdlp CONT
            fi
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

if [[ "$PLAYLIST_FLAG" == "--yes-playlist" ]]; then
    echo "Playlist mode: starting at song $PLAYLIST_START; asking to continue after every $PLAYLIST_MAX download(s) (${ASK_TIMEOUT}s to answer)."
else
    echo "Single video mode (--no-playlist)."
fi
echo "Downloading and converting to MP3 (each song is processed as it finishes)..."

# yt-dlp prints each final path as soon as that song is done; the loop
# processes it while yt-dlp moves on to the next download. The ids it starts
# and finishes are logged so an interrupted download can be cleaned up.
"$YTDLP" \
    "$PLAYLIST_FLAG" \
    --playlist-start "$PLAYLIST_START" \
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
    --print-to-file "before_dl:%(id)s" "$STARTED" \
    --print-to-file "after_move:%(id)s" "$FINISHED" \
    --print after_move:filepath \
    -- "${URLS[@]}" > "$FIFO" &
YT_PID=$!

while IFS= read -r file; do
    [[ -n "$file" && -f "$file" ]] || continue
    DOWNLOADED=$((DOWNLOADED + 1))
    echo
    echo "Downloaded: $file"
    process_song "$file"

    # Batch limit: pause yt-dlp (so it does not keep downloading), then ask.
    if (( DOWNLOADED % PLAYLIST_MAX == 0 )) && ytdlp_alive; then
        signal_ytdlp STOP
        if ask_continue; then
            signal_ytdlp CONT
        else
            STOP_REASON="batch limit ($DOWNLOADED downloads), not continued"
            stop_ytdlp
            cleanup_incomplete
            # No break: keep reading so songs yt-dlp had already finished
            # (but we had not yet read) are still identified and normalized.
        fi
    fi
done < "$FIFO"

[[ -z "$STOP_REASON" ]] && wait "$YT_PID" 2>/dev/null
YT_PID=""

if [[ $DOWNLOADED -eq 0 ]]; then
    echo "Error: nothing was downloaded." >&2
    exit 1
fi

print_summary
