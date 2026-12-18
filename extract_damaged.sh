#!/bin/bash
# extract_damaged.sh - move damaged photos/videos out of an archive
#
# Damage is detected by manage_images.sh (preview of ARCHIVE onto itself), so
# both scripts always agree on what counts as damaged. Each damaged file is
# moved to DAMAGED_DIR under the same relative path (outside the archive) and
# described in a report with its size, MD5 and kind of damage.
#
# Default is a preview (dry-run): nothing is moved. --apply moves the files.
# Nothing is ever deleted without a verified copy, nothing is overwritten.
#
# Putting files back (e.g. after a mistake) is done by manage_images.sh:
#   ./manage_images.sh --task=move --allow-damaged DAMAGED_DIR ARCHIVE

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANAGE="$SCRIPT_DIR/manage_images.sh"
LOG_DIR="${LOG_DIR:-.}"

usage() {
    cat <<EOF
Usage: $0 [--apply] [--jobs=N|auto] [--from-log=FILE] ARCHIVE DAMAGED_DIR

Scans the whole ARCHIVE for damaged files (detection by manage_images.sh) and
moves them to DAMAGED_DIR, keeping their relative path (YYYY/MM/DD/...).

  (default)        preview: list what would be moved, change nothing
  --apply          move the damaged files out of the archive
  --jobs=N|auto    parallel EXIF reading during the scan (default: auto)
  --from-log=FILE  skip the scan and use log_damaged_files.log of an earlier
                   manage_images.sh preview of ARCHIVE; files changed after
                   that log was written are left alone

DAMAGED_DIR must be outside ARCHIVE. Report: DAMAGED_DIR/extract_<date>.log
(--apply) or $LOG_DIR/logs/extract_damaged_<date>/report.log (preview).

Putting files back into the archive:
  $MANAGE --task=move --allow-damaged DAMAGED_DIR ARCHIVE
EOF
}

APPLY="no"; JOBS="auto"; FROM_LOG=""; POS=()
for arg in "$@"; do
    case "$arg" in
        --apply) APPLY="yes" ;;
        --jobs=*) JOBS="${arg#*=}" ;;
        --from-log=*) FROM_LOG="${arg#*=}" ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $arg" >&2; usage >&2; exit 1 ;;
        *) POS+=("$arg") ;;
    esac
done
[ ${#POS[@]} -eq 2 ] || { usage >&2; exit 1; }

[ -d "${POS[0]}" ] || { echo "Error: archive not found: ${POS[0]}" >&2; exit 1; }
ARCHIVE=$(cd "${POS[0]}" && pwd -P)
mkdir -p "${POS[1]}" 2>/dev/null || { echo "Error: cannot create ${POS[1]}" >&2; exit 1; }
DAMAGED=$(cd "${POS[1]}" && pwd -P)

case "$DAMAGED/" in "$ARCHIVE/"*) echo "Error: DAMAGED_DIR must be outside the archive" >&2; exit 1 ;; esac
case "$ARCHIVE/" in "$DAMAGED/"*) echo "Error: the archive must not be inside DAMAGED_DIR" >&2; exit 1 ;; esac
[ -f "$MANAGE" ] || { echo "Error: manage_images.sh not found next to this script" >&2; exit 1; }

STAMP=$(date +%Y_%m_%d_%H_%M_%S)
WORK_LOG="$LOG_DIR/logs/extract_damaged_$STAMP"
mkdir -p "$WORK_LOG" || exit 1
if [ "$APPLY" = "yes" ]; then REPORT="$DAMAGED/extract_$STAMP.log"; else REPORT="$WORK_LOG/report.log"; fi

echo "Mode:        $([ "$APPLY" = "yes" ] && echo "APPLY (damaged files are moved out)" || echo "preview (nothing is moved, add --apply)")"
echo "Archive:     $ARCHIVE"
echo "Damaged dir: $DAMAGED"
echo "Report:      $REPORT"
echo ""

# 1. Detection (by manage_images.sh) -----------------------------------------
if [ -n "$FROM_LOG" ]; then
    [ -f "$FROM_LOG" ] || { echo "Error: log not found: $FROM_LOG" >&2; exit 1; }
    DAMAGE_LIST="$FROM_LOG"
    echo "Using damage list: $FROM_LOG"
else
    echo "Scanning the archive with manage_images.sh (preview, changes nothing)..."
    LOG_DIR="$WORK_LOG/scan" bash "$MANAGE" --jobs="$JOBS" "$ARCHIVE" "$ARCHIVE" > "$WORK_LOG/scan.out" 2>&1
    DAMAGE_LIST=$(ls -t "$WORK_LOG"/scan/logs/*/log_damaged_files.log 2>/dev/null | head -1)
    if ! grep -q "Analysis completed" "$WORK_LOG/scan.out"; then
        echo "Error: the scan did not finish, see $WORK_LOG/scan.out" >&2; exit 1
    fi
fi
if [ -z "$DAMAGE_LIST" ] || [ ! -s "$DAMAGE_LIST" ]; then
    echo "No damaged files found."
    exit 0
fi

# 2. Extraction ----------------------------------------------------------------
is_video() { case "${1,,}" in *.mp4|*.mov|*.avi|*.3gp|*.m4v|*.mts|*.m2ts|*.mpg|*.mpeg|*.wmv|*.mkv) return 0 ;; esac; return 1; }

# free name in the damaged folder: name, name_1, name_2, ...
free_target() {
    local t="$1" base ext n=1
    [ -e "$t" ] || { echo "$t"; return; }
    base="${t%.*}"; ext="${t##*.}"; [ "$base" = "$t" ] && ext=""
    while :; do
        local c="${base}_$n${ext:+.$ext}"
        [ -e "$c" ] || { echo "$c"; return; }
        n=$((n + 1))
    done
}

{
    echo "# extract_damaged.sh $STAMP  mode: $([ "$APPLY" = "yes" ] && echo apply || echo preview)"
    echo "# archive: $ARCHIVE"
    echo "# damaged: $DAMAGED"
    echo "# fields: STATUS | kind | size | md5 | reason | archive path -> damaged path"
} > "$REPORT"

done_n=0; skipped_n=0; failed_n=0; bytes=0
: > "$WORK_LOG/reasons.tsv"
while IFS= read -r line; do
    [[ "$line" == "DAMAGED: "* ]] || continue
    rest="${line#DAMAGED: }"
    src="${rest%% : *}"; reason="${rest#* : }"
    case "$src" in "$ARCHIVE"/*) ;; *) continue ;; esac
    kind="photo"; is_video "$src" && kind="video"
    rel="${src#$ARCHIVE/}"
    if [ ! -f "$src" ]; then
        echo "SKIPPED | $kind | - | - | $reason | $src (no longer there)" >> "$REPORT"; skipped_n=$((skipped_n + 1)); continue
    fi
    if [ "$src" -nt "$DAMAGE_LIST" ]; then
        echo "SKIPPED | $kind | - | - | $reason | $src (changed after the scan: scan again)" >> "$REPORT"; skipped_n=$((skipped_n + 1)); continue
    fi
    size=$(stat -c %s -- "$src"); md5=$(md5sum -- "$src" 2>/dev/null | cut -d' ' -f1)
    [ -n "$md5" ] || md5="unreadable"
    short=$(printf '%s' "$reason" | sed 's/at offset 0x[0-9a-fA-F]*/at offset .../')

    if [ "$APPLY" != "yes" ]; then
        echo "WOULD EXTRACT | $kind | $size | $md5 | $reason | $src -> $DAMAGED/$rel" >> "$REPORT"
        printf '%s\t%s\t%s\n' "$kind" "$size" "$short" >> "$WORK_LOG/reasons.tsv"
        done_n=$((done_n + 1)); bytes=$((bytes + size)); continue
    fi

    mkdir -p "$DAMAGED/$(dirname "$rel")" || { echo "FAILED | $kind | $size | $md5 | $reason | $src (cannot create folder)" >> "$REPORT"; failed_n=$((failed_n + 1)); continue; }
    tmp="$DAMAGED/$(dirname "$rel")/.extract_tmp_$$"
    ok="no"
    if cp -p -- "$src" "$tmp" 2>/dev/null; then
        tmd5=$(md5sum -- "$tmp" 2>/dev/null | cut -d' ' -f1)
        if [ "$md5" != "unreadable" ] && [ "$tmd5" = "$md5" ]; then
            dst=$(free_target "$DAMAGED/$rel")
            # no-clobber placement: hard link fails if the name was taken meanwhile
            if ln -- "$tmp" "$dst" 2>/dev/null; then ok="yes"; fi
        fi
    fi
    rm -f -- "$tmp"
    if [ "$ok" = "yes" ] && rm -- "$src" 2>/dev/null; then
        echo "EXTRACTED | $kind | $size | $md5 | $reason | $src -> $dst" >> "$REPORT"
        printf '%s\t%s\t%s\n' "$kind" "$size" "$short" >> "$WORK_LOG/reasons.tsv"
        done_n=$((done_n + 1)); bytes=$((bytes + size))
    else
        [ "$ok" = "yes" ] && rm -f -- "$dst"   # source could not be removed: keep a single copy
        echo "FAILED | $kind | $size | $md5 | $reason | $src (copy not verified or source not removable - left in the archive)" >> "$REPORT"
        failed_n=$((failed_n + 1))
    fi
done < "$DAMAGE_LIST"

# 3. Summary -----------------------------------------------------------------
{
    echo ""
    echo "======================================"
    if [ "$APPLY" = "yes" ]; then echo "Extracted:   $done_n files"; else echo "Would extract: $done_n files"; fi
    awk -F'\t' '{ if ($1=="video") v++; else p++ } END { printf "  photos: %d, videos: %d\n", p+0, v+0 }' "$WORK_LOG/reasons.tsv"
    echo "  size:   $bytes bytes"
    [ "$skipped_n" -gt 0 ] && echo "Skipped:     $skipped_n files (gone or changed since the scan)"
    [ "$failed_n" -gt 0 ] && echo "Failed:      $failed_n files (left in the archive)"
    echo ""
    echo "By kind of damage:"
    cut -f3 "$WORK_LOG/reasons.tsv" | sort | uniq -c | sort -rn | sed 's/^ */  /'
    echo "======================================"
} | tee -a "$REPORT"
echo "Report: $REPORT"
if [ "$APPLY" = "yes" ]; then
    echo "To put files back into the archive:"
    echo "  $MANAGE --task=move --allow-damaged \"$DAMAGED\" \"$ARCHIVE\""
else
    echo "Nothing was moved. Run again with --apply to extract."
fi
[ "$failed_n" -eq 0 ]
