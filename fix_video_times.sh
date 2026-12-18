#!/bin/bash
#
# fix_video_times.sh — one-time fix for videos archived by manage_images.sh
# versions before 3.2.
#
# Those versions read the video time (QuickTime CreateDate) without converting
# it from UTC, so phone videos were named and filed 1-2 hours too early, e.g.
#   archive/2025/12/05/VID_20251205_133000.mp4   (real time 14:30)
# Version 3.2+ names the same video VID_20251205_143000.mp4. A copy run of the
# new version would therefore store every such video a second time.
#
# This script renames the old archive copies to the new names, so the next
# copy run finds them as identical files (MD5) and skips them.
#
# Only files that are proven to be the same video are touched:
#   - the source video has a QuickTime date whose UTC and local time differ,
#   - the archive holds a file named with the UTC time in the UTC day folder,
#   - that file has the same size and MD5 as the source video.
# Nothing is deleted or overwritten. Without --apply nothing is changed.
#
# Usage:
#   ./fix_video_times.sh SOURCE ARCHIVE            # preview (no changes)
#   ./fix_video_times.sh SOURCE ARCHIVE --apply    # rename
#
#   SOURCE   folder the videos were copied from (e.g. /volume1/homes/Tomek/Photos)
#   ARCHIVE  target folder of manage_images.sh (e.g. /volume1/photo/ARCHIWUM)
#
# Log: ./logs/fix_video_times_<date>.log (every planned/done rename)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXIFTOOL="$SCRIPT_DIR/Image-ExifTool/exiftool"
APPLY="no"
ARGS=()
for a in "$@"; do
    case "$a" in
        --apply) APPLY="yes" ;;
        -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "Unknown option: $a" >&2; exit 2 ;;
        *) ARGS+=("$a") ;;
    esac
done
if [ ${#ARGS[@]} -ne 2 ]; then
    echo "Usage: $0 SOURCE ARCHIVE [--apply]   (see --help)" >&2
    exit 2
fi
SOURCE="${ARGS[0]%/}"
ARCHIVE="${ARGS[1]%/}"
[ -d "$SOURCE" ]  || { echo "Source folder not found: $SOURCE" >&2; exit 2; }
[ -d "$ARCHIVE" ] || { echo "Archive folder not found: $ARCHIVE" >&2; exit 2; }
[ -x "$EXIFTOOL" ] || EXIFTOOL="$(command -v exiftool || true)"
[ -n "$EXIFTOOL" ] || { echo "ExifTool not found (expected $SCRIPT_DIR/Image-ExifTool/exiftool)" >&2; exit 2; }

mkdir -p "$SCRIPT_DIR/logs"
LOG="$SCRIPT_DIR/logs/fix_video_times_$(date +%Y_%m_%d_%H_%M_%S).log"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "Mode:    $([ "$APPLY" = yes ] && echo "APPLY (files will be renamed)" || echo "preview (no changes, add --apply to rename)")"
echo "Source:  $SOURCE"
echo "Archive: $ARCHIVE"
echo "Log:     $LOG"
echo

# 1. QuickTime videos in the source (Synology @eaDir / #recycle skipped)
find "$SOURCE" \( -name '@eaDir' -o -name '#recycle' -o -name '@Recycle' \) -prune -o \
     -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.3gp' \) \
     -print > "$WORK/videos.txt"
total=$(wc -l < "$WORK/videos.txt")
echo "Videos in source: $total"
[ "$total" -gt 0 ] || exit 0

# 2. Date of each video as stored (UTC) and converted to local time.
#    Same tags as manage_images.sh: CreateDate, else MediaCreateDate.
read_dates() {   # read_dates OUT [extra exiftool args] -> "path<TAB>CreateDate<TAB>MediaCreateDate"
    local out="$1"; shift
    "$EXIFTOOL" -q -q -m "$@" -T -d '%Y%m%d_%H%M%S' -FilePath -CreateDate -MediaCreateDate \
        -@ "$WORK/videos.txt" > "$out" 2>/dev/null
}
echo "Reading video dates..."
read_dates "$WORK/utc.txt"
read_dates "$WORK/local.txt" -api QuickTimeUTC
declare -A UTC_OF LOCAL_OF
while IFS=$'\t' read -r p a b; do UTC_OF["$p"]="$a"$'\t'"$b"; done < "$WORK/utc.txt"
while IFS=$'\t' read -r p a b; do LOCAL_OF["$p"]="$a"$'\t'"$b"; done < "$WORK/local.txt"

pick() {   # first valid date column
    local a b; IFS=$'\t' read -r a b <<< "$1"
    for v in "$a" "$b"; do
        [[ "$v" =~ ^[0-9]{8}_[0-9]{6}$ && "$v" != 00000000_* ]] && { echo "$v"; return; }
    done
}
day_dir() { echo "$ARCHIVE/${1:0:4}/${1:4:2}/${1:6:2}"; }

renamed=0; already=0; not_found=0; same_time=0; conflict=0; no_date=0
while IFS= read -r src; do
    utc=$(pick "${UTC_OF[$src]:-}"); loc=$(pick "${LOCAL_OF[$src]:-}")
    if [ -z "$utc" ] || [ -z "$loc" ]; then no_date=$((no_date+1)); continue; fi
    if [ "$utc" = "$loc" ]; then same_time=$((same_time+1)); continue; fi

    src_size=$(stat -c %s -- "$src" 2>/dev/null) || { not_found=$((not_found+1)); continue; }
    old_dir=$(day_dir "$utc"); new_dir=$(day_dir "$loc")
    src_md5=""
    found=""
    for cand in "$old_dir"/*"_${utc}"*; do
        [ -f "$cand" ] || continue
        [ "$(stat -c %s -- "$cand")" = "$src_size" ] || continue
        [ -n "$src_md5" ] || src_md5=$(md5sum -- "$src" | awk '{print $1}')
        [ "$(md5sum -- "$cand" | awk '{print $1}')" = "$src_md5" ] && { found="$cand"; break; }
    done

    if [ -z "$found" ]; then
        # maybe already renamed (earlier run) - nothing to do then
        if compgen -G "$new_dir/*_${loc}*" > /dev/null; then
            already=$((already+1))
        else
            not_found=$((not_found+1))
            echo "NOT FOUND: $src (expected $old_dir/*_${utc}*)" >> "$LOG"
        fi
        continue
    fi

    old_name=$(basename "$found")
    new_path="$new_dir/${old_name/_${utc}/_${loc}}"
    if [ -e "$new_path" ]; then
        conflict=$((conflict+1))
        if [ "$(md5sum -- "$new_path" | awk '{print $1}')" = "$src_md5" ]; then
            echo "DUPLICATE: $found (identical copy already at $new_path - left as is)" >> "$LOG"
        else
            echo "CONFLICT: $found -> $new_path (another file has this name - left as is)" >> "$LOG"
        fi
        continue
    fi

    if [ "$APPLY" = "yes" ]; then
        mkdir -p "$new_dir"
        if mv -n -- "$found" "$new_path" && [ -e "$new_path" ] && [ ! -e "$found" ]; then
            echo "RENAMED: $found -> $new_path" >> "$LOG"
            renamed=$((renamed+1))
        else
            echo "FAILED: $found -> $new_path" >> "$LOG"
            conflict=$((conflict+1))
        fi
    else
        echo "WOULD RENAME: $found -> $new_path" >> "$LOG"
        renamed=$((renamed+1))
    fi
done < "$WORK/videos.txt"

echo
echo "======================================"
if [ "$APPLY" = "yes" ]; then
    echo "Renamed:                      $renamed"
else
    echo "Would be renamed:             $renamed"
fi
echo "Already correct:              $already"
echo "Time needs no fix:           $same_time"
echo "No video date:                $no_date"
echo "Not found in archive:         $not_found"
echo "Skipped (name taken):         $conflict"
echo "======================================"
echo "Details: $LOG"
[ "$APPLY" = "yes" ] || echo "Nothing was changed. Run again with --apply to rename."
