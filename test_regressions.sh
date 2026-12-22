#!/bin/bash
# =============================================================================
# test_regressions.sh — fast correctness tests for manage_images.sh and
# remove_empty_dirs.sh
#
# Every test builds a tiny, isolated scenario in a temporary directory, runs
# the real script on it and checks the resulting files on disk. Each test
# checks one guarantee (no file lost, sources unchanged, correct dates...).
#
# Usage:
#   ./test_regressions.sh               # run all regression tests (~30 s)
#   ./test_regressions.sh --with-smoke  # also run test_manage_images.sh (~4 min)
#   ./test_regressions.sh --benchmark   # also run the performance benchmark
#   ./test_regressions.sh --all         # regression + smoke + benchmark
#   ./test_regressions.sh --bench-only  # benchmark only (skip regression tests)
#   ./test_regressions.sh --jobs=4      # run every test with manage_images.sh --jobs=4
#   ./test_regressions.sh --keep        # keep the temporary directory
#   ./test_regressions.sh -h            # help
#
# Benchmark options:
#   --bench-files=N      files in the benchmark corpus (default 200)
#   --bench-video-mb=M   size of each benchmark video in MB (default 1)
#   --min-rate=X         FAIL if full copy runs slower than X files/s
#   --bench-csv=FILE     append the results to FILE (to compare runs over time)
#   --bench-configs=LIST compare configurations, e.g. "single:1,batch:1,batch:4"
#                        (READ_MODE:JOBS; "default" = no extra options, for
#                        older script versions). Prints a comparison table.
#
# The benchmark generates a corpus (50% photos with EXIF, 30% photos dated
# only by filename, 20% videos), times dry-run analysis, copy, copy re-run
# (all duplicates), and move, checks their results, and prints an
# EFFICIENCY summary: files/s, ms per file, copy throughput, ExifTool startup
# share, and projected run times for 10 000 and 50 000 files.
#
# Exit codes:
#   0 — all assertions passed
#   1 — one or more assertions failed
#   2 — setup error (exiftool missing and could not be downloaded)
#
# Requirements: bash 4+, find, md5sum, base64, perl (for exiftool).
# ExifTool is taken from ./Image-ExifTool/ (auto-downloaded by
# manage_images.sh if missing).
# =============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANAGE="$SCRIPT_DIR/manage_images.sh"
CLEANUP="$SCRIPT_DIR/remove_empty_dirs.sh"
SMOKE="$SCRIPT_DIR/test_manage_images.sh"
EXIFTOOL="$SCRIPT_DIR/Image-ExifTool/exiftool"

KEEP="no"
WITH_SMOKE="no"
WITH_BENCH="no"
BENCH_FILES=200
BENCH_VIDEO_MB=1
MIN_RATE=""
BENCH_CSV=""
BENCH_CONFIGS=""
TEST_JOBS=""
BENCH_ONLY="no"
for arg in "$@"; do
    case "$arg" in
        --keep) KEEP="yes" ;;
        --with-smoke) WITH_SMOKE="yes" ;;
        --benchmark) WITH_BENCH="yes" ;;
        --all) WITH_SMOKE="yes"; WITH_BENCH="yes" ;;
        --bench-files=*) BENCH_FILES="${arg#*=}"; WITH_BENCH="yes" ;;
        --bench-video-mb=*) BENCH_VIDEO_MB="${arg#*=}"; WITH_BENCH="yes" ;;
        --min-rate=*) MIN_RATE="${arg#*=}"; WITH_BENCH="yes" ;;
        --bench-csv=*) BENCH_CSV="${arg#*=}"; WITH_BENCH="yes" ;;
        --bench-configs=*) BENCH_CONFIGS="${arg#*=}"; WITH_BENCH="yes" ;;
        --jobs=*) TEST_JOBS="${arg#*=}" ;;
        --bench-only) BENCH_ONLY="yes"; WITH_BENCH="yes" ;;
        -h|--help) sed -n '2,43p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg"; exit 2 ;;
    esac
done
if ! [[ "$BENCH_FILES" =~ ^[0-9]+$ ]] || [ "$BENCH_FILES" -lt 10 ]; then
    echo "--bench-files must be an integer >= 10"; exit 2
fi
if ! [[ "$BENCH_VIDEO_MB" =~ ^[0-9]+$ ]]; then
    echo "--bench-video-mb must be a non-negative integer"; exit 2
fi
if [ -n "$MIN_RATE" ] && ! [[ "$MIN_RATE" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "--min-rate must be a number (files per second)"; exit 2
fi
if [ -n "$BENCH_CSV" ]; then
    case "$BENCH_CSV" in /*) ;; *) BENCH_CSV="$PWD/$BENCH_CSV" ;; esac
fi

# -----------------------------------------------------------------------------
# Output and assertions
# -----------------------------------------------------------------------------
C_RESET="\033[0m"; C_GREEN="\033[32m"; C_RED="\033[31m"; C_CYAN="\033[36m"; C_BOLD="\033[1m"
PASSED=0
FAILED=0
FAILED_NAMES=()
CURRENT_TEST=""

section() { CURRENT_TEST="$1"; printf "\n${C_BOLD}== %s ==${C_RESET}\n" "$1"; }
pass()    { printf "${C_GREEN}[PASS]${C_RESET} %s\n" "$1"; PASSED=$((PASSED + 1)); }
fail()    { printf "${C_RED}[FAIL]${C_RESET} %s\n" "$1"; FAILED=$((FAILED + 1)); FAILED_NAMES+=("$CURRENT_TEST: $1"); }
info()    { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$1"; }

assert_eq() {      # actual expected description
    if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}
assert_exists() {  # path description
    if [ -e "$1" ]; then pass "$2"; else fail "$2 (missing: $1)"; fi
}
assert_missing() { # path description
    if [ ! -e "$1" ]; then pass "$2"; else fail "$2 (unexpected: $1)"; fi
}
count_files() {    # dir [find args...]
    local d="$1"; shift
    find "$d" -type f "$@" 2>/dev/null | wc -l
}

# -----------------------------------------------------------------------------
# Fixtures
# -----------------------------------------------------------------------------
# Minimal valid 1x1 JPEG; exiftool can read and write EXIF in it.
JPEG_B64="/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAABAAEDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAr/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AKpwB//Z"

# make_jpeg PATH [EXIF_DATE "YYYY:MM:DD HH:MM:SS"]
make_jpeg() {
    mkdir -p "$(dirname "$1")"
    printf '%s' "$JPEG_B64" | base64 -d > "$1"
    if [ -n "${2:-}" ]; then
        "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="$2" "$1" >/dev/null 2>&1
    fi
}

# make_jpeg_variant PATH N — valid JPEG with different content (distinct MD5)
make_jpeg_variant() {
    make_jpeg "$1"
    "$EXIFTOOL" -q -overwrite_original -ImageDescription="variant $2" "$1" >/dev/null 2>&1
}

# 32-bit big-endian integer as raw bytes
be32() { printf "\\x$(printf %02x $(( ($1 >> 24) & 255 )))\\x$(printf %02x $(( ($1 >> 16) & 255 )))\\x$(printf %02x $(( ($1 >> 8) & 255 )))\\x$(printf %02x $(( $1 & 255 )))"; }

# make_mp4 PATH UNIX_TIMESTAMP — minimal MP4 (ftyp + moov/mvhd) whose
# QuickTime CreateDate is the given moment (stored in UTC, as phones do).
# make_video PATH UNIX_TIMESTAMP WIDTH HEIGHT DURATION_S [PAD_BYTES]
# MP4 with mvhd + one track header (picture size), optionally followed by an
# mdat box of PAD_BYTES zero bytes (a "large" camera file).
make_video() {
    local path="$1" qt=$(( $2 + 2082844800 )) w="$3" h="$4" dur="$5" pad="${6:-0}"
    mkdir -p "$(dirname "$path")"
    {
        be32 20; printf 'ftypisom'; be32 512; printf 'isom'
        be32 216; printf 'moov'
        be32 108; printf 'mvhd'; be32 0; be32 "$qt"; be32 "$qt"; be32 1000; be32 $(( dur * 1000 ))
        be32 65536; printf '\x01\x00'; printf '\x00%.0s' $(seq 1 10)
        be32 65536; be32 0; be32 0; be32 0; be32 65536; be32 0; be32 0; be32 0; be32 1073741824
        printf '\x00%.0s' $(seq 1 24); be32 2
        be32 100; printf 'trak'
        be32 92; printf 'tkhd'; be32 3; be32 "$qt"; be32 "$qt"; be32 1; be32 0; be32 $(( dur * 1000 ))
        be32 0; be32 0; be32 0; be32 0
        be32 65536; be32 0; be32 0; be32 0; be32 65536; be32 0; be32 0; be32 0; be32 1073741824
        be32 $(( w * 65536 )); be32 $(( h * 65536 ))
        if [ "$pad" -gt 0 ]; then be32 $(( pad + 8 )); printf 'mdat'; head -c "$pad" /dev/zero; fi
    } > "$path"
}

# Fake ffmpeg for compress_videos.sh tests: writes a fresh small MP4 (no
# camera metadata, wrong creation time, as a real re-encode may) to the last
# argument. STUB_MODE: ok | fail | big | longer
make_ffmpeg_stub() {
    local stub="$1"
    {
        echo '#!/bin/bash'
        declare -f be32 make_video
        cat <<'STUB'
[ -n "${STUB_ARGS:-}" ] && echo "$*" >> "$STUB_ARGS"
in=""; prev=""; for a in "$@"; do [ "$prev" = "-i" ] && in="$a"; prev="$a"; done
out="${!#}"
case "${STUB_MODE:-ok}" in
    fail) echo "Error: stub failure" >&2; exit 1 ;;
    big) make_video "$out" 0 3840 2160 10 400000 ;;
    longer) make_video "$out" 0 3840 2160 20 1000 ;;
    *) make_video "$out" 0 3840 2160 10 1000 ;;
esac
STUB
    } > "$stub"
    chmod +x "$stub"
}

make_mp4() {
    local path="$1" qt_time=$(( $2 + 2082844800 ))   # QuickTime epoch = 1904
    mkdir -p "$(dirname "$path")"
    {
        be32 20; printf 'ftypisom'; be32 512; printf 'isom'
        be32 116; printf 'moov'
        be32 108; printf 'mvhd'
        be32 0                       # version + flags
        be32 "$qt_time"              # creation time
        be32 "$qt_time"              # modification time
        be32 1000; be32 1000         # timescale, duration
        be32 65536                   # rate 1.0
        printf '\x01\x00'            # volume 1.0
        printf '\x00%.0s' $(seq 1 10)                       # reserved
        be32 65536; be32 0; be32 0; be32 0; be32 65536; be32 0; be32 0; be32 0; be32 1073741824  # matrix
        printf '\x00%.0s' $(seq 1 24)                       # pre-defined
        be32 2                       # next track id
    } > "$path"
}

md5() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
exif_dto() { "$EXIFTOOL" -s3 -DateTimeOriginal "$1" 2>/dev/null; }

# Run manage_images.sh with logs kept inside the work dir.
# --jobs=N given to this test script is passed on to every run.
run_manage() {
    local extra=()
    [ -n "$TEST_JOBS" ] && extra=("--jobs=$TEST_JOBS")
    LOG_DIR="$WORK/logs" "$MANAGE" "${extra[@]}" "$@" > "$WORK/last_run.log" 2>&1
}

# Listing "relative-path md5" of every file below a directory (for comparing runs)
tree_signature() {
    (cd "$1" && find . -type f -exec md5sum {} + | awk '{print $2, $1}' | sort)
}
run_cleanup() { "$CLEANUP" "$@" > "$WORK/last_run.log" 2>&1; }

# -----------------------------------------------------------------------------
# Setup
# -----------------------------------------------------------------------------
# Some tests put stand-in programs (md5sum, ffmpeg) into the work directory. Where
# the temporary directory does not allow running programs (/tmp mounted noexec, e.g.
# on a Synology NAS), a directory next to this script is used instead.
can_run_programs() {
    local probe="$1/probe.sh" rc
    printf '#!/bin/bash\nexit 0\n' > "$probe" && chmod +x "$probe" && "$probe" 2>/dev/null; rc=$?
    rm -f "$probe"; return "$rc"
}
WORK="$(mktemp -d)"
if ! can_run_programs "$WORK"; then
    noexec_dir="$WORK"
    rm -rf "$WORK"
    WORK="$(mktemp -d "$SCRIPT_DIR/.test_work.XXXXXX")" || exit 2
    if ! can_run_programs "$WORK"; then
        rm -rf "$WORK"
        echo "Setup error: programs cannot be run from $noexec_dir or $SCRIPT_DIR; set TMPDIR to another directory" >&2
        exit 2
    fi
fi
cleanup_work() {
    if [ "$KEEP" = "yes" ]; then
        info "Work directory kept: $WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup_work EXIT

printf "${C_BOLD}Regression tests — photo-helpers-scripts${C_RESET}\n"
info "Work directory: $WORK"

if [ ! -x "$EXIFTOOL" ]; then
    info "ExifTool missing — letting manage_images.sh download it"
    mkdir -p "$WORK/bootstrap"
    LOG_DIR="$WORK/logs" "$MANAGE" "$WORK/bootstrap" "$WORK/bootstrap_out" >/dev/null 2>&1
fi
if [ ! -x "$EXIFTOOL" ] || ! "$EXIFTOOL" -ver >/dev/null 2>&1; then
    printf "${C_RED}Setup error:${C_RESET} exiftool not available at %s\n" "$EXIFTOOL"
    exit 2
fi
info "ExifTool $("$EXIFTOOL" -ver)"

# =============================================================================
# manage_images.sh
# =============================================================================

test_move_in_place() {
    section "move: source == target must not delete files"
    local d="$WORK/inplace"
    make_jpeg "$d/2023/10/15/IMG_20231015_143022.jpg" "2023:10:15 14:30:22"
    make_jpeg "$d/2023/10/16/IMG_20231016_090000.jpg"          # date from filename only
    make_jpeg "$d/unsorted/IMG_20220101_101010.jpg"

    run_manage --task=move "$d" "$d"
    run_manage --task=move "$d" "$d"                          # second run: everything in place

    assert_exists "$d/2023/10/15/IMG_20231015_143022.jpg" "file with EXIF date survives"
    assert_exists "$d/2023/10/16/IMG_20231016_090000.jpg" "file with filename date survives"
    assert_exists "$d/2022/01/01/IMG_20220101_101010.jpg" "unsorted file moved into place"
    assert_eq "$(count_files "$d" -name '*.jpg')" "3" "no file lost after two runs"
}

test_move_target_inside_source() {
    section "move: target nested inside source, re-run"
    local d="$WORK/nested"
    make_jpeg "$d/IMG_20230501_120000.jpg"
    run_manage --task=move "$d" "$d/sorted"
    make_jpeg "$d/IMG_20230502_120000.jpg"
    run_manage --task=move "$d" "$d/sorted"                   # rescans sorted/ as well

    assert_exists "$d/sorted/2023/05/01/IMG_20230501_120000.jpg" "file from first run still exists"
    assert_exists "$d/sorted/2023/05/02/IMG_20230502_120000.jpg" "file from second run moved"
    assert_eq "$(count_files "$d" -name '*.jpg')" "2" "no file lost"
}

test_dry_run_is_read_only() {
    section "dry-run: no file is modified or created"
    local d="$WORK/dryrun"
    make_jpeg "$d/src/IMG_20231015_143022.jpg"               # filename date → would be written to EXIF
    local before; before=$(md5 "$d/src/IMG_20231015_143022.jpg")
    local mtime_before; mtime_before=$(stat -c %Y "$d/src/IMG_20231015_143022.jpg")

    run_manage "$d/src" "$d/out"

    assert_eq "$(md5 "$d/src/IMG_20231015_143022.jpg")" "$before" "source content unchanged"
    assert_eq "$(stat -c %Y "$d/src/IMG_20231015_143022.jpg")" "$mtime_before" "source mtime unchanged"
    assert_missing "$d/out" "target directory not created"
}

test_copy_writes_exif_only_to_destination() {
    section "copy: filename date written to destination EXIF only"
    local d="$WORK/copy"
    make_jpeg "$d/src/IMG_20231015_143022.jpg"
    local before; before=$(md5 "$d/src/IMG_20231015_143022.jpg")

    run_manage --task=copy "$d/src" "$d/out"
    local dest="$d/out/2023/10/15/IMG_20231015_143022.jpg"

    assert_eq "$(md5 "$d/src/IMG_20231015_143022.jpg")" "$before" "source content unchanged"
    assert_exists "$dest" "copy created"
    assert_eq "$(exif_dto "$dest")" "2023:10:15 14:30:22" "destination has DateTimeOriginal"
    assert_eq "$(exif_dto "$d/src/IMG_20231015_143022.jpg")" "" "source has no DateTimeOriginal"

    run_manage --task=copy "$d/src" "$d/out"                  # re-run must detect the duplicate
    assert_eq "$(count_files "$d/out" -name '*.jpg')" "1" "re-run creates no _1 duplicate"
    assert_eq "$(count_files "$d/out" -name '.manage_images_staging*')" "0" "no staging leftovers"
}

test_move_with_filename_date() {
    section "move: filename date, source removed, EXIF in destination"
    local d="$WORK/move"
    make_jpeg "$d/src/IMG_20231015_143022.jpg"
    run_manage --task=move "$d/src" "$d/out"
    local dest="$d/out/2023/10/15/IMG_20231015_143022.jpg"

    assert_exists "$dest" "moved to dated folder"
    assert_missing "$d/src/IMG_20231015_143022.jpg" "source removed"
    assert_eq "$(exif_dto "$dest")" "2023:10:15 14:30:22" "destination has DateTimeOriginal"
}

test_duplicates_and_collisions() {
    section "duplicates (same MD5) and collisions (same name, other content)"
    local d="$WORK/dupes"
    make_jpeg "$d/src/a/photo.jpg" "2023:03:03 10:00:00"
    cp -p "$d/src/a/photo.jpg" "$d/src/b_copy.jpg"            # identical content
    make_jpeg_variant "$d/src/c/other.jpg" 2
    "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="2023:03:03 10:00:00" "$d/src/c/other.jpg"

    run_manage --task=move "$d/src" "$d/out"

    assert_exists "$d/out/2023/03/03/IMG_20230303_100000.jpg" "first file placed"
    assert_exists "$d/out/2023/03/03/IMG_20230303_100000_1.jpg" "different content gets _1 suffix"
    assert_eq "$(count_files "$d/out" -name '*.jpg')" "2" "identical copy not duplicated"
    assert_eq "$(count_files "$d/src" -name '*.jpg')" "0" "identical source removed in move mode"
}

test_date_validation() {
    section "date validation: impossible and future dates rejected"
    local d="$WORK/dates" next_year=$(( $(date +%Y) + 1 ))
    make_jpeg "$d/src/IMG_20231399_101010.jpg"               # month 13, day 99
    make_jpeg "$d/src/IMG_20230230_101010.jpg"               # 30 February
    make_jpeg "$d/src/IMG_20231015_256161.jpg"               # 25:61:61
    make_jpeg "$d/src/IMG_${next_year}0101_101010.jpg"       # future
    make_jpeg "$d/src/IMG_20240229_101010.jpg"               # valid leap day
    make_jpeg "$d/src/zero.jpg" "2023:00:00 00:00:00"        # camera "zero" date

    run_manage --task=copy --no-fallback-date "$d/src" "$d/out"

    assert_missing "$d/out/2023/13" "no 2023/13 folder"
    assert_missing "$d/out/2023/02/30" "no 2023/02/30 folder"
    assert_missing "$d/out/2023/00" "no 2023/00 folder"
    assert_missing "$d/out/$next_year" "no future year folder"
    assert_exists "$d/out/2024/02/29/IMG_20240229_101010.jpg" "29 Feb 2024 accepted"
    assert_eq "$(count_files "$d/out" -name '*.jpg')" "1" "only the valid file copied"
}

test_quoted_paths() {
    section "paths with apostrophes and spaces"
    local d="$WORK/Ola's photos/my album"
    make_jpeg "$d/IMG_20231015_101010.jpg"
    run_manage --task=copy "$d" "$WORK/quoted out"

    assert_exists "$WORK/quoted out/2023/10/15/IMG_20231015_101010.jpg" "file found and copied"
}

test_video_utc() {
    section "video: QuickTime UTC date converted to local time"
    local d="$WORK/video"
    # 2023-10-15 23:30:00 UTC = 2023-10-16 01:30:00 at UTC+2
    local ts; ts=$(date -u -d "2023-10-15 23:30:00" +%s)
    make_mp4 "$d/src/clip.mp4" "$ts"

    TZ="UTC-2" run_manage --task=copy --no-fallback-date "$d/src" "$d/out"

    assert_exists "$d/out/2023/10/16/VID_20231016_013000.mp4" "video dated in local time (UTC+2)"
}

test_source_tags() {
    section "--keepSourceTag: precise WhatsApp / Messenger matching"
    local d="$WORK/tags"
    make_jpeg "$d/src/Trip-WAles/IMG_20231015_101010.jpg"     # must NOT become WhatsApp
    make_jpeg "$d/src/IMG-20231016-WA0001.jpg"
    make_jpeg "$d/src/received_1234567890.jpeg" "2023:10:17 10:00:00"
    make_jpeg "$d/src/received_notes/IMG_20231018_101010.jpg" # folder name only → no tag

    run_manage --task=copy --keepSourceTag "$d/src" "$d/out"

    assert_exists "$d/out/2023/10/15/IMG_20231015_101010.jpg" "Trip-WAles folder: no tag"
    assert_exists "$d/out/2023/10/16/IMG_20231016_000000_WhatsApp.jpg" "-WA0001 file: WhatsApp tag"
    assert_exists "$d/out/2023/10/17/IMG_20231017_100000_Facebook.jpeg" "received_123... file: Facebook tag"
    assert_exists "$d/out/2023/10/18/IMG_20231018_101010.jpg" "received_ folder: no tag"
}

test_xmp_sidecars() {
    section "XMP sidecars travel with their photos"
    local d="$WORK/xmp"
    make_jpeg "$d/src/IMG_20231015_101010.jpg"
    echo '<x:xmpmeta xmlns:x="adobe:ns:meta/"/>' > "$d/src/IMG_20231015_101010.xmp"      # Lightroom style
    make_jpeg "$d/src/IMG_20231016_101010.jpg"
    echo '<x:xmpmeta xmlns:x="adobe:ns:meta/"/>' > "$d/src/IMG_20231016_101010.jpg.xmp"  # darktable style

    run_manage --task=move "$d/src" "$d/out"

    assert_exists "$d/out/2023/10/15/IMG_20231015_101010.xmp" "photo.xmp moved"
    assert_exists "$d/out/2023/10/16/IMG_20231016_101010.jpg.xmp" "photo.jpg.xmp moved"
    assert_eq "$(count_files "$d/src")" "0" "nothing left in source"
}

test_limit_after_ignore() {
    section "--limit counts files after --ignoreFile filtering"
    local d="$WORK/limit" i
    for i in 1 2 3; do
        make_jpeg "$d/src/SYNOPHOTO_THUMB_$i.jpg"
        make_jpeg "$d/src/IMG_2023101${i}_101010.jpg"
    done

    run_manage --task=copy --limit=3 "$d/src" "$d/out"

    assert_eq "$(count_files "$d/out" -name 'IMG_*.jpg')" "3" "3 real photos processed"
    assert_eq "$(count_files "$d/out" -name 'SYNOPHOTO_THUMB_*')" "0" "thumbnails ignored"
}

# A corpus that exercises name collisions, MD5 duplicates, filename dates,
# videos and many target folders — used to compare execution modes.
# -----------------------------------------------------------------------------
# Copy safety: unreadable files, copy verification, no overwrite, damaged files
# -----------------------------------------------------------------------------

test_unreadable_never_duplicate() {
    section "unreadable files are never treated as duplicates"
    if [ "$(id -u)" -eq 0 ]; then info "skipped: running as root (chmod 000 has no effect)"; return; fi
    local d="$WORK/unreadable"
    mkdir -p "$d/src"
    printf 'photo-A' > "$d/src/holiday.jpg"; touch -d '2023-10-15 10:10:10' "$d/src/holiday.jpg"
    run_manage --task=copy --allow-damaged "$d/src" "$d/out"
    local target; target=$(find "$d/out" -name '*.jpg' | head -1)
    # different photo, same date and name; both files unreadable
    printf 'OTHER-photo-B' > "$d/src/holiday.jpg"; touch -d '2023-10-15 10:10:10' "$d/src/holiday.jpg"
    chmod 000 "$d/src/holiday.jpg" "$target"
    run_manage --task=move --allow-damaged "$d/src" "$d/out"
    chmod 644 "$d/src/holiday.jpg" "$target" 2>/dev/null
    assert_exists "$d/src/holiday.jpg" "unreadable source is NOT deleted as a duplicate"
    assert_eq "$(cat "$d/src/holiday.jpg" 2>/dev/null)" "OTHER-photo-B" "source content intact"
    assert_eq "$(cat "$target")" "photo-A" "existing destination file intact"
}

test_copy_verification() {
    section "a copy that does not match the source is rejected (source kept)"
    local d="$WORK/verify" fake="$WORK/fakebin"
    mkdir -p "$fake"
    # md5sum that reports a wrong checksum for staged copies = simulated corrupted copy
    cat > "$fake/md5sum" <<'FAKE'
#!/bin/bash
# real checksums, except for staging files (= the copy came out different)
/usr/bin/md5sum "$@" | sed -E 's/^[0-9a-f]{32}(  .*\/\.manage_images_staging_)/00000000000000000000000000000000\1/'
exit "${PIPESTATUS[0]}"
FAKE
    chmod +x "$fake/md5sum"
    make_jpeg "$d/src/a.jpg" "2023:05:05 10:00:00"
    make_jpeg_variant "$d/src/b.jpg" 7; "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="2023:05:06 10:00:00" "$d/src/b.jpg"
    local before_a before_b; before_a=$(md5 "$d/src/a.jpg"); before_b=$(md5 "$d/src/b.jpg")
    PATH="$fake:$PATH" run_manage --task=copy "$d/src" "$d/out_copy"
    assert_eq "$(count_files "$d/out_copy")" "0" "copy: nothing placed when verification fails"
    # move to another file system (copy + delete): source must survive
    local other=""
    if [ -d /dev/shm ] && [ -w /dev/shm ]; then other=$(mktemp -d /dev/shm/mi_verify.XXXXXX); fi
    if [ -n "$other" ] && [ "$(stat -c %d "$d/src")" != "$(stat -c %d "$other")" ]; then
        PATH="$fake:$PATH" run_manage --task=move "$d/src" "$other/out"
        assert_eq "$(md5 "$d/src/a.jpg")" "$before_a" "move across file systems: source kept when verification fails"
        assert_eq "$(count_files "$other/out")" "0" "move across file systems: nothing placed"
        run_manage --task=move "$d/src" "$other/out"
        assert_eq "$(count_files "$d/src" -name '*.jpg')" "0" "move across file systems: sources removed after verified copy"
        assert_eq "$(md5 "$other/out/2023/05/06/IMG_20230506_100000.jpg")" "$before_b" "move across file systems: content identical"
    else
        info "move across file systems not tested (no second file system at /dev/shm)"
    fi
    [ -n "$other" ] && rm -rf "$other"
    assert_eq "$(find "$d" -name '.manage_images_staging_*' | wc -l)" "0" "no staging files left behind"
}

test_no_overwrite_primitives() {
    section "placing a file never overwrites an existing one"
    local d="$WORK/noclobber" lib="$WORK/noclobber/lib.sh"
    mkdir -p "$d"
    { echo 'STAGED_DONE=()'
      awk '/^flush_staged\(\) \{/,/^}/; /^place_noclobber\(\) \{/,/^}/; /^rename_noclobber\(\) \{/,/^}/' "$MANAGE"; } > "$lib"
    # shellcheck disable=SC1090
    . "$lib"
    printf 'new' > "$d/tmp1"; printf 'existing' > "$d/final"
    place_noclobber "$d/tmp1" "$d/final"; assert_eq "$?" "2" "place: reports existing name"
    assert_eq "$(cat "$d/final")" "existing" "place: existing file untouched"
    assert_exists "$d/tmp1" "place: staged file kept for the next name"
    place_noclobber "$d/tmp1" "$d/final_1"; assert_eq "$?" "0" "place: free name used"
    flush_staged
    assert_eq "$(cat "$d/final_1")" "new" "place: content correct"; assert_missing "$d/tmp1" "place: staged file gone"
    printf 'src' > "$d/src1"
    rename_noclobber "$d/src1" "$d/final"; assert_eq "$?" "2" "rename: reports existing name"
    assert_eq "$(cat "$d/final")" "existing" "rename: existing file untouched"
    assert_exists "$d/src1" "rename: source kept"
}

test_damaged_files_held_back() {
    section "damaged files stay in the source (--allow-damaged lets them through)"
    local d="$WORK/damaged" good="$WORK/damaged/good.jpg"
    make_jpeg "$good" "2023:07:07 07:07:07"
    mkdir -p "$d/src"
    cp -p "$good" "$d/src/ok.jpg"
    : > "$d/src/empty.jpg"
    printf 'not a picture %.0s' $(seq 1 200) > "$d/src/garbage.jpg"   # text, not a JPEG
    head -c 100 "$good" > "$d/src/truncated.jpg"
    run_manage --task=move "$d/src" "$d/out"
    assert_exists "$d/out/2023/07/07/IMG_20230707_070707.jpg" "good photo moved"
    assert_eq "$(count_files "$d/src" -name '*.jpg')" "3" "3 damaged files left in source"
    assert_eq "$(count_files "$d/out" -name '*.jpg')" "1" "no damaged file in the collection"
    assert_eq "$(cat "$WORK"/logs/logs/*/log_damaged_files.log 2>/dev/null | grep -c "$d/src")" "3" "damaged files listed in log_damaged_files.log"
    run_manage --task=copy --allow-damaged "$d/src" "$d/out2"
    assert_eq "$(count_files "$d/out2" -name '*.jpg')" "3" "--allow-damaged: damaged files processed"
}

test_benign_warnings() {
    section "harmless ExifTool warnings do not hold a file back (PrintIM, trailer, [minor])"
    local d="$WORK/benign" cfg="$WORK/benign/pim.cfg"
    mkdir -p "$d/src"
    # JPEG with a broken PrintIM block -> ExifTool: "Bad PrintIM size"
    cat > "$cfg" <<'CFG'
%Image::ExifTool::UserDefined = ( 'Image::ExifTool::Exif::Main' => { 0xc4a5 => { Name => 'RawPIM', Writable => 'undef', WriteGroup => 'IFD0', Binary => 1 } } );
1;
CFG
    { printf 'PrintIM\x000300\x00\x00\x00\xff'; head -c 16 /dev/zero; } > "$d/pim.bin"
    make_jpeg "$d/src/printim.jpg"
    "$EXIFTOOL" -config "$cfg" -q -overwrite_original "-RawPIM<=$d/pim.bin" \
        -DateTimeOriginal="2023:05:05 05:05:05" "$d/src/printim.jpg" >/dev/null 2>&1
    assert_eq "$("$EXIFTOOL" -s3 -Warning "$d/src/printim.jpg")" "Bad PrintIM size" "fixture reproduces 'Bad PrintIM size'"

    local t; t=$(date -u -d "2023-06-02 10:00:00" +%s)
    # complete video + unknown bytes after it -> "Unknown trailer with truncated '...' data"
    make_mp4 "$d/src/trailer.mp4" "$t"
    { be32 4096; printf '\x09\xc0\x00\x00'; head -c 100 /dev/zero; } >> "$d/src/trailer.mp4"
    # video whose media data is cut off -> "Unknown trailer with truncated 'mdat' data"
    make_mp4 "$d/src/trailer_mdat.mp4" "$((t + 60))"
    { be32 100000; printf 'mdat'; head -c 500 /dev/zero; } >> "$d/src/trailer_mdat.mp4"
    # video cut off inside the media data -> "Truncated 'mdat' data"
    make_mp4 "$d/cut_src.mp4" "$((t + 120))"
    { head -c 20 "$d/cut_src.mp4"; be32 100000; printf 'mdat'; head -c 300 /dev/zero; } > "$d/src/cut.mp4"

    run_manage --task=move "$d/src" "$d/out"
    assert_exists "$d/out/2023/05/05/IMG_20230505_050505.jpg" "photo with 'Bad PrintIM size' moved"
    assert_eq "$(count_files "$d/out" -name '*.mp4')" "1" "video with a harmless trailer moved"
    assert_eq "$(count_files "$d/src")" "2" "videos with cut-off media data stay in source"
    assert_exists "$d/src/trailer_mdat.mp4" "truncated 'mdat' trailer held back"
    assert_exists "$d/src/cut.mp4" "truncated 'mdat' data held back"

    # rules for warnings that have no simple fixture
    local fn="$WORK/benign/fn.sh"
    awk '/^is_benign_warning\(\) \{/,/^}/' "$SCRIPT_DIR/manage_images.sh" > "$fn"
    assert_eq "$(bash -c ". '$fn'; is_benign_warning '[minor] Bad offset for MakerNotes SpecialMode' && echo benign")" "benign" "[minor] warning is harmless"
    assert_eq "$(bash -c ". '$fn'; is_benign_warning 'Truncated '\''mdat'\'' data at offset 0x14' || echo damage")" "damage" "truncated media data is damage"
    assert_eq "$(bash -c ". '$fn'; is_benign_warning 'JPEG format error' || echo damage")" "damage" "format error is damage"
}

test_rw2_raw() {
    section "Panasonic RAW (.RW2) is found and organized by its EXIF date"
    local d="$WORK/rw2" sample="$SCRIPT_DIR/Image-ExifTool/t/images/Panasonic.rw2"
    if [ ! -f "$sample" ]; then info "skipped: $sample not available"; return; fi
    mkdir -p "$d/src"; cp "$sample" "$d/src/P1000123.RW2"
    run_manage --task=move "$d/src" "$d/out"
    assert_exists "$d/out/2008/08/06/IMG_20080806_152156.rw2" ".RW2 moved to its EXIF date folder"
    assert_eq "$(count_files "$d/src")" "0" "nothing left in source"
}

test_video_time_zone_rule() {
    section "video time: UTC from phones converted, local time from cameras kept"
    local d="$WORK/vzone" t
    t=$(date -u -d "2014-07-11 11:14:20" +%s)
    # phone: stores UTC; file time (kept from the original) = the real moment
    make_mp4 "$d/src/phone.mp4" "$t"; touch -d "@$((t + 1))" "$d/src/phone.mp4"
    # local-time device without Make: file time = stored value read as local (UTC+2)
    make_mp4 "$d/src/oldphone.mp4" "$((t + 30))"; touch -d "@$((t + 30 - 7200 + 1))" "$d/src/oldphone.mp4"
    # camera maker known to store local time; file time gives no hint
    make_mp4 "$d/src/camera.mp4" "$((t + 60))"
    "$EXIFTOOL" -q -q -overwrite_original -Make=NIKON "$d/src/camera.mp4"
    touch -d "2026-01-01 12:00:00" "$d/src/camera.mp4"
    # no evidence at all (copied file): UTC, as the QuickTime spec says
    make_mp4 "$d/src/copied.mp4" "$((t + 120))"; touch -d "2026-01-01 12:00:00" "$d/src/copied.mp4"

    # phone backup whose file time is shifted by an hour (= stored value read as
    # local): the phone's own name VID_<local time> shows the value is UTC
    make_mp4 "$d/src/VID_20140711_131500.mp4" "$((t + 62))"; touch -d "@$((t + 62 - 7200))" "$d/src/VID_20140711_131500.mp4"
    # a name equal to the stored value (e.g. given by another tool) proves nothing
    make_mp4 "$d/src2/VID_20140711_111700.mp4" "$((t + 160))"; touch -d "@$((t + 160 - 7200 + 1))" "$d/src2/VID_20140711_111700.mp4"

    TZ="UTC-2" run_manage --task=copy "$d/src" "$d/out"
    assert_exists "$d/out/2014/07/11/VID_20140711_131522.mp4" "phone name with local time beats a shifted file time: UTC"
    TZ="UTC-2" run_manage --task=copy "$d/src2" "$d/out2"
    assert_exists "$d/out2/2014/07/11/VID_20140711_111700.mp4" "name equal to the stored value: file time decides (local)"
    assert_exists "$d/out/2014/07/11/VID_20140711_131420.mp4" "phone video: UTC converted to local"
    assert_exists "$d/out/2014/07/11/VID_20140711_111450.mp4" "file time shows local time: kept"
    assert_exists "$d/out/2014/07/11/VID_20140711_111520.mp4" "camera maker (NIKON): local time kept"
    assert_exists "$d/out/2014/07/11/VID_20140711_131620.mp4" "no evidence: UTC converted"
}

test_kept_copy_name_and_name_date() {
    section "duplicate log names the real kept copy; preview marks dates taken from file names"
    local d="$WORK/keptname" log rlog
    make_jpeg "$d/arch/2008/03/30/IMG_20080330_110306.JPG" "2008:03:30 11:03:06"
    cp -p "$d/arch/2008/03/30/IMG_20080330_110306.JPG" "$d/arch/2008/03/30/IMG_20080330_110306_6.JPG"
    make_jpeg "$d/arch/2026/03/30/IMG_20260330_183657_7.jpg"      # no EXIF date: date from the name

    run_manage "$d/arch" "$d/arch"
    log=$(ls -t "$WORK"/logs/logs/*/log_planned_changes.log 2>/dev/null | head -1)
    assert_eq "$(grep -c '^DATE FROM NAME \[photo\].*IMG_20260330_183657_7.jpg' "$log" 2>/dev/null)" "1" "preview lists the file whose date comes from its name"
    assert_eq "$(grep -c 'Date from file name:  1 files' "$WORK/last_run.log")" "1" "preview summary counts dates from file names"
    assert_eq "$(ls "$(dirname "$log")" | grep -c '\.names$')" "0" "no helper file left in the log folder"

    run_manage --task=move "$d/arch" "$d/arch"
    rlog=$(ls -t "$WORK"/logs/logs/*/log_removed_duplicates.log 2>/dev/null | head -1)
    assert_eq "$(grep -c 'IMG_20080330_110306_6.JPG (MD5 duplicate already exists: .*/IMG_20080330_110306.JPG)' "$rlog" 2>/dev/null)" "1" "removed-duplicate log names the kept copy as it is on disk"
    assert_exists "$d/arch/2008/03/30/IMG_20080330_110306.JPG" "kept copy is there"
}

test_damaged_in_summary() {
    section "copy/move summary reports damaged files separately, with reasons and the log"
    local d="$WORK/dmgsum"
    make_jpeg "$d/src/IMG_20200101_120000.jpg" "2020:01:01 12:00:00"
    mkdir -p "$d/src"; head -c 4096 /dev/zero > "$d/src/IMG_20200101_120001.jpg"
    : > "$d/src/VID_20200101_120002.mp4"
    run_manage --task=copy "$d/src" "$d/dst"
    assert_eq "$(grep -c 'Damaged (held back):  *2 files (1 photos, 1 videos)' "$WORK/last_run.log")" "1" "summary counts damaged photos and videos"
    assert_eq "$(grep -c '^  1 ExifTool error: Entire file is binary zeros' "$WORK/last_run.log")" "1" "summary shows the damage reason"
    assert_eq "$(grep -c '  Damaged files: .*log_damaged_files.log' "$WORK/last_run.log")" "1" "summary names the damaged-files log"
    assert_eq "$(grep -cE '^  Errors: +[0-9]+ files' "$WORK/last_run.log")" "0" "damaged files are not counted as other errors"
    assert_eq "$(grep -c 'IMG_20200101_120001.jpg : ExifTool error: Entire file is binary zeros$' "$WORK/last_run.log")" "1" "damaged example shows full path and reason"
    assert_eq "$(count_files "$d/dst")" "1" "only the good photo copied"
}

test_extract_damaged() {
    section "extract_damaged.sh: preview, extraction outside the archive, report, restore by manage_images.sh"
    local d="$WORK/extract" before rep
    mkdir -p "$d/arch/2021/06/07" "$d/arch/2016/06/07"
    head -c 4096 /dev/zero > "$d/arch/2021/06/07/IMG_20210607_211935.jpg"
    : > "$d/arch/2016/06/07/VID_20160607_193630.mp4"
    make_jpeg "$d/arch/2021/06/07/IMG_20210607_211935_916093.jpg" "2021:06:07 21:19:35"
    before=$(cd "$d/arch" && find . -type f | sort | md5sum)

    (cd "$WORK" && "$SCRIPT_DIR/extract_damaged.sh" "$d/arch" "$d/arch/dmg" > "$WORK/last_run.log" 2>&1)
    assert_eq "$?" "1" "damaged folder inside the archive is refused"

    (cd "$WORK" && "$SCRIPT_DIR/extract_damaged.sh" --jobs=1 "$d/arch" "$d/dmg" > "$WORK/last_run.log" 2>&1)
    assert_eq "$(cd "$d/arch" && find . -type f | sort | md5sum)" "$before" "preview moves nothing"
    assert_eq "$(grep -c 'Would extract: 2 files' "$WORK/last_run.log")" "1" "preview counts damaged files"
    assert_eq "$(count_files "$d/dmg")" "0" "preview puts nothing in the damaged folder"

    (cd "$WORK" && "$SCRIPT_DIR/extract_damaged.sh" --apply --jobs=1 "$d/arch" "$d/dmg" > "$WORK/last_run.log" 2>&1)
    assert_exists "$d/dmg/2021/06/07/IMG_20210607_211935.jpg" "zero-filled photo moved out, same relative path"
    assert_exists "$d/dmg/2016/06/07/VID_20160607_193630.mp4" "empty video moved out"
    assert_missing "$d/arch/2021/06/07/IMG_20210607_211935.jpg" "damaged photo gone from the archive"
    assert_exists "$d/arch/2021/06/07/IMG_20210607_211935_916093.jpg" "good photo stays"
    rep=$(ls "$d"/dmg/extract_*.log 2>/dev/null | head -1)
    assert_eq "$(grep -c '^EXTRACTED | photo | 4096 | 620f0b67a91f7f74151bc5be745b7110 | ExifTool error: Entire file is binary zeros' "$rep" 2>/dev/null)" "1" "report has size, MD5 and kind of damage"
    assert_eq "$(grep -c '1 Empty file (0 bytes)' "$rep" 2>/dev/null)" "1" "report summary by kind of damage"

    # an earlier damage list must not move a file that was replaced since
    mkdir -p "$d/arch2/2020/01/01"; head -c 100 /dev/zero > "$d/arch2/2020/01/01/IMG_20200101_120000.jpg"
    (cd "$WORK" && "$SCRIPT_DIR/extract_damaged.sh" --jobs=1 "$d/arch2" "$d/dmg2" > /dev/null 2>&1)
    local list; list=$(ls -t "$WORK"/logs/extract_damaged_*/scan/logs/*/log_damaged_files.log | head -1)
    sleep 1; make_jpeg "$d/arch2/2020/01/01/IMG_20200101_120000.jpg" "2020:01:01 12:00:00"
    (cd "$WORK" && "$SCRIPT_DIR/extract_damaged.sh" --apply --from-log="$list" "$d/arch2" "$d/dmg2" > "$WORK/last_run.log" 2>&1)
    assert_exists "$d/arch2/2020/01/01/IMG_20200101_120000.jpg" "file changed after the scan is left alone"
    assert_eq "$(grep -c 'Skipped: *1 files' "$WORK/last_run.log")" "1" "changed file reported as skipped"

    # putting back: the ordinary move with --allow-damaged
    run_manage --task=move --allow-damaged "$d/dmg" "$d/arch"
    assert_exists "$d/arch/2021/06/07/IMG_20210607_211935.jpg" "restore puts the photo back"
    assert_exists "$d/arch/2016/06/07/VID_20160607_193630.mp4" "restore puts the video back"
    assert_eq "$(find "$d/dmg" -type f ! -name 'extract_*.log' | wc -l)" "0" "nothing left to restore"
}

test_preview_plan() {
    section "preview (dry-run) lists every planned move and duplicate, changes nothing"
    local d="$WORK/plan" t log
    t=$(date -u -d "2014-07-11 11:14:20" +%s)
    # archive written by another tool: phone video named with UTC time
    make_mp4 "$d/arch/2014/07/11/VID_20140711_111420.mp4" "$t"
    touch -d "@$t" "$d/arch/2014/07/11/VID_20140711_111420.mp4"
    # a photo already in place and an identical second copy of it
    make_jpeg "$d/arch/2008/03/30/IMG_20080330_110306.jpg" "2008:03:30 11:03:06"
    cp -p "$d/arch/2008/03/30/IMG_20080330_110306.jpg" "$d/arch/2008/03/30/IMG_20080330_110306_5.jpg"
    local before; before=$(cd "$d/arch" && find . -type f | sort | md5sum)

    TZ="UTC-2" run_manage "$d/arch" "$d/arch"
    assert_eq "$(cd "$d/arch" && find . -type f | sort | md5sum)" "$before" "preview changes nothing"
    log=$(ls -t "$WORK"/logs/logs/*/log_planned_changes.log 2>/dev/null | head -1)
    assert_eq "$(grep -c '^MOVE \[video\].*VID_20140711_111420.mp4 -> .*/2014/07/11/VID_20140711_131420.mp4' "$log" 2>/dev/null)" "1" "planned rename of the UTC-named video listed"
    assert_eq "$(grep -c '^DUPLICATE \[photo\].*IMG_20080330_110306_5.jpg (identical file: .*IMG_20080330_110306.jpg)' "$log" 2>/dev/null)" "1" "identical duplicate listed with the file that stays"
    assert_eq "$(grep -c 'IMG_20080330_110306.jpg ->' "$log" 2>/dev/null)" "0" "file in place not listed"

    TZ="UTC-2" run_manage --task=move "$d/arch" "$d/arch"
    assert_exists "$d/arch/2014/07/11/VID_20140711_131420.mp4" "move does what the plan said (rename)"
    assert_missing "$d/arch/2008/03/30/IMG_20080330_110306_5.jpg" "move does what the plan said (duplicate removed)"
    assert_exists "$d/arch/2008/03/30/IMG_20080330_110306.jpg" "the identical copy stays"
}

test_lock_file() {
    section "lock: a running process blocks (also another user's), a dead one does not"
    local d="$WORK/lock" lock dead
    make_jpeg "$d/src/a.jpg" "2023:09:09 09:09:09"
    mkdir -p "$d/out"
    lock="/tmp/manage_images_output_$(printf '%s' "$(cd "$d/out" && pwd -P)" | md5sum | cut -d' ' -f1).lock"

    # PID 1 always runs and belongs to root: kill -0 has no permission for it
    printf '1\n2026-01-01 00:00:00\n' > "$lock"
    if run_manage --task=copy "$d/src" "$d/out"; then fail "second run refused"; else pass "second run refused"; fi
    assert_eq "$(grep -c 'Another instance is already running' "$WORK/last_run.log")" "1" "message names the running instance"
    assert_exists "$lock" "lock of the running instance kept"
    assert_eq "$(count_files "$d/out")" "0" "nothing copied while locked"

    sleep 0 & dead=$!; wait "$dead"
    printf '%s\n2026-01-01 00:00:00\n' "$dead" > "$lock"
    run_manage --task=copy "$d/src" "$d/out"
    assert_eq "$(count_files "$d/out")" "1" "stale lock removed, files copied"
    assert_missing "$lock" "lock removed at the end"
    rm -f "$lock"
}

test_staging_leftover() {
    section "leftover staging file of an interrupted run is ignored and removed"
    local d="$WORK/leftover"
    make_jpeg "$d/IMG_20231015_101010.jpg"
    mkdir -p "$d/2023/10/15"
    head -c 50 "$d/IMG_20231015_101010.jpg" > "$d/2023/10/15/.manage_images_staging_999_1.jpg"
    run_manage --task=move "$d" "$d"
    assert_eq "$(find "$d" -name '.manage_images_staging_*' | wc -l)" "0" "staging leftover removed"
    assert_eq "$(count_files "$d" -name '*.jpg')" "1" "leftover not processed as a photo"
    assert_exists "$d/2023/10/15/IMG_20231015_101010.jpg" "real photo placed"
}

test_pipe_in_names() {
    section "file and folder names with '|' are processed"
    local d="$WORK/pipe"
    make_jpeg "$d/src/a|b/IMG_20230808_080808 x|y.jpg"
    make_jpeg_variant "$d/src/c|d.jpg" 11; "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="2023:08:09 09:09:09" "$d/src/c|d.jpg"
    run_manage --task=move "$d/src" "$d/out"
    assert_exists "$d/out/2023/08/08/IMG_20230808_080808.jpg" "filename date from a name with '|'"
    assert_exists "$d/out/2023/08/09/IMG_20230809_090909.jpg" "EXIF date of a file with '|'"
    assert_eq "$(count_files "$d/src")" "0" "nothing left in source"
}

test_extension_case() {
    section ".JPG and .jpg are one name: lower-case extension, no duplicates"
    local d="$WORK/extcase"
    make_jpeg "$d/src/a/P1.JPG" "2023:09:09 09:09:09"
    mkdir -p "$d/src/b"; cp -p "$d/src/a/P1.JPG" "$d/src/b/p1.jpg"   # same photo, lower-case name
    make_jpeg_variant "$d/src/c/P2.JPG" 12; "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="2023:09:09 09:09:09" "$d/src/c/P2.JPG"
    run_manage --task=copy "$d/src" "$d/out"
    assert_exists "$d/out/2023/09/09/IMG_20230909_090909.jpg" "new file gets a lower-case extension"
    assert_exists "$d/out/2023/09/09/IMG_20230909_090909_1.jpg" "different photo, same second: _1"
    assert_eq "$(count_files "$d/out")" "2" "identical .JPG/.jpg pair stored once"

    # an older collection that already holds the photo as .JPG
    mkdir -p "$d/old/2023/09/09"
    cp -p "$d/src/a/P1.JPG" "$d/old/2023/09/09/IMG_20230909_090909.JPG"
    run_manage --task=copy "$d/src/a" "$d/old"
    run_manage --task=copy "$d/src/b" "$d/old"
    assert_eq "$(count_files "$d/old")" "1" "existing .JPG recognised as the same photo"
    run_manage --task=move "$d/old" "$d/old"
    assert_exists "$d/old/2023/09/09/IMG_20230909_090909.JPG" "in-place move leaves an existing .JPG untouched"
    assert_eq "$(count_files "$d/old")" "1" "in-place move: nothing lost or duplicated"
}

test_compress_videos() {
    section "compress_videos.sh: metadata kept, same archive name, nothing lost"
    local d="$WORK/compress" stub="$WORK/ffmpeg_stub" t
    local C="$SCRIPT_DIR/compress_videos.sh"
    make_ffmpeg_stub "$stub"
    t=$(date -u -d "2023-07-01 04:12:38" +%s)
    make_video "$d/src/DSC_0001.MOV" "$t" 3840 2160 10 300000
    "$EXIFTOOL" -q -overwrite_original -Make="NIKON CORPORATION" -Model="NIKON Z50_2" "$d/src/DSC_0001.MOV"
    touch -d "2023-07-01 08:00:00" "$d/src/DSC_0001.MOV"
    make_video "$d/src/sub/clip.mp4" "$t" 1920 1080 10 200000
    touch -d "2023-07-01 08:00:00" "$d/src/sub/clip.mp4"
    local want; want=$(LOG_DIR="$WORK/logs" "$MANAGE" --jobs=1 "$d/src" "$d/arch" 2>&1 | grep -o 'VID_[0-9_]*' | sort -u | head -1)

    # preview changes nothing
    local before; before=$(tree_signature "$d")
    LOG_DIR="$WORK/logs" "$C" --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$(tree_signature "$d")" "$before" "preview: nothing changed"
    assert_eq "$(grep -c 'WOULD COMPRESS' "$WORK/last_run.log")" "2" "preview lists both videos"

    LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_exists "$d/out/DSC_0001.mp4" "compressed camera video in output"
    assert_exists "$d/out/clip.mp4" "compressed phone video in output"
    assert_exists "$d/src/done/DSC_0001.MOV" "original kept in done/"
    assert_exists "$d/src/done/sub/clip.mp4" "original kept in done/ with its sub-folder"
    assert_eq "$("$EXIFTOOL" -s3 -Make "$d/out/DSC_0001.mp4")" "NIKON CORPORATION" "camera make copied from the original"
    assert_eq "$(md5 "$d/src/done/DSC_0001.MOV" | wc -c)" "33" "original readable in done/"
    local got; got=$(LOG_DIR="$WORK/logs" "$MANAGE" --jobs=1 "$d/out" "$d/arch" 2>&1 | grep -o 'VID_[0-9_]*' | sort -u | head -1)
    assert_eq "$got" "$want" "compressed video gets the same archive name ($want)"
    assert_missing "$d/src/.work" "work folder removed"

    # second run: done/ is not processed again
    LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$(count_files "$d/out")" "2" "second run: nothing new"

    section "compress_videos.sh: failures keep the original, no overwrite"
    make_video "$d/src/F1.MOV" "$t" 3840 2160 10 300000; touch -d "2023-07-01 08:00:00" "$d/src/F1.MOV"
    STUB_MODE=fail LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_exists "$d/src/failed/F1.MOV" "ffmpeg error: original moved to failed/"
    assert_missing "$d/out/F1.mp4" "ffmpeg error: no result in output"

    make_video "$d/src/L1.MOV" "$t" 3840 2160 10 300000; touch -d "2023-07-01 08:00:00" "$d/src/L1.MOV"
    STUB_MODE=longer LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_exists "$d/src/failed/L1.MOV" "different length: original moved to failed/"
    assert_missing "$d/out/L1.mp4" "different length: no result in output"

    make_video "$d/src/B1.MOV" "$t" 3840 2160 10 3000; touch -d "2023-07-01 08:00:00" "$d/src/B1.MOV"
    local b1; b1=$(md5 "$d/src/B1.MOV")
    STUB_MODE=big LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$(md5 "$d/out/B1.MOV")" "$b1" "no gain: original moved to output unchanged"

    make_video "$d/src/DSC_0001.MOV" "$t" 3840 2160 10 300000; touch -d "2023-07-01 08:00:00" "$d/src/DSC_0001.MOV"
    local first; first=$(md5 "$d/out/DSC_0001.mp4")
    LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$(md5 "$d/out/DSC_0001.mp4")" "$first" "existing result not overwritten"
    assert_exists "$d/out/DSC_0001_1.mp4" "second result gets _1"

    make_video "$d/src/Q1.MOV" "$t" 3840 2160 10 300000; touch -d "2023-07-01 08:00:00" "$d/src/Q1.MOV"
    STUB_ARGS="$WORK/stub_args" LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" --hw=qsv "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$(grep -c 'hevc_qsv' "$WORK/stub_args")" "1" "--hw=qsv uses the Quick Sync encoder"
    assert_exists "$d/out/Q1.mp4" "--hw=qsv result in output"
    LOG_DIR="$WORK/logs" "$C" --hw=bogus "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_eq "$?" "1" "unknown --hw value refused"

    make_video "$d/src/NEW.MOV" "$t" 3840 2160 10 300000
    LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$d/src" "$d/out" > "$WORK/last_run.log" 2>&1
    assert_exists "$d/src/NEW.MOV" "file changed in the last minutes (still copying) left alone"

    section "compress_videos.sh: COMPRESSED next to the source, quality levels"
    local e="$WORK/compress2"
    make_video "$e/IMPORTER/TO_COMPRESS/DSC_0002.MOV" "$t" 3840 2160 10 50000000
    touch -d "2023-07-01 08:00:00" "$e/IMPORTER/TO_COMPRESS/DSC_0002.MOV"
    LOG_DIR="$WORK/logs" "$C" --quality=standard "$e/IMPORTER/TO_COMPRESS" > "$WORK/last_run.log" 2>&1
    assert_missing "$e/IMPORTER/COMPRESSED" "preview does not create the output folder"
    assert_eq "$(grep -c '\-> 25 Mb/s' "$WORK/last_run.log")" "1" "4K at quality standard: 25 Mb/s"
    LOG_DIR="$WORK/logs" "$C" --bitrate=40 "$e/IMPORTER/TO_COMPRESS" > "$WORK/last_run.log" 2>&1
    assert_eq "$(grep -c '\-> 40 Mb/s' "$WORK/last_run.log")" "1" "--bitrate=40: 40 Mb/s"
    LOG_DIR="$WORK/logs" "$C" --quality=best "$e/IMPORTER/TO_COMPRESS" > "$WORK/last_run.log" 2>&1
    assert_eq "$?" "1" "unknown --quality refused"
    LOG_DIR="$WORK/logs" "$C" --apply --ffmpeg="$stub" "$e/IMPORTER/TO_COMPRESS" > "$WORK/last_run.log" 2>&1
    assert_exists "$e/IMPORTER/COMPRESSED/DSC_0002.mp4" "default output: COMPRESSED next to the source"
    assert_exists "$e/IMPORTER/TO_COMPRESS/done/DSC_0002.MOV" "original in TO_COMPRESS/done"
    assert_eq "$(stat -c %Y "$e/IMPORTER/COMPRESSED/DSC_0002.mp4")" "$(stat -c %Y "$e/IMPORTER/TO_COMPRESS/done/DSC_0002.MOV")" "file date copied from the original"
}

build_mode_corpus() {
    local d="$1" i
    for i in 1 2 3 4 5 6 7 8; do
        make_jpeg "$d/cam/DSC_$i.jpg" "2023:0$(( i % 3 + 1 )):1$i 10:00:00"
        make_jpeg "$d/phone/IMG_2023050${i}_12000$i.jpg"
    done
    make_jpeg_variant "$d/cam2/DSC_1.jpg" 1                         # same date as cam/DSC_1 → _1
    "$EXIFTOOL" -q -overwrite_original -DateTimeOriginal="2023:02:11 10:00:00" "$d/cam2/DSC_1.jpg"
    cp -p "$d/cam/DSC_2.jpg" "$d/cam2/DSC_2_copy.jpg"               # MD5 duplicate
    cp -p "$d/phone/IMG_20230501_120001.jpg" "$d/cam2/IMG_20230501_120001.jpg"  # duplicate, filename-dated
    make_mp4 "$d/video/clip.mp4" "$(date -u -d "2023-06-01 10:00:00" +%s)"
    echo '<x:xmpmeta xmlns:x="adobe:ns:meta/"/>' > "$d/phone/IMG_20230501_120001.xmp"
}

test_parallel_matches_sequential() {
    section "--jobs=N and --exif-read: identical results to a sequential run"
    local d="$WORK/modes"
    build_mode_corpus "$d/src"

    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=1 --exif-read=single --task=copy "$d/src" "$d/out_seq" >/dev/null 2>&1
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=1 --exif-read=batch  --task=copy "$d/src" "$d/out_batch" >/dev/null 2>&1
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=4 --exif-read=batch  --task=copy "$d/src" "$d/out_par" >/dev/null 2>&1

    local ref; ref=$(tree_signature "$d/out_seq")
    assert_eq "$(printf '%s\n' "$ref" | grep -c '\.jpg')" "17" "sequential reference run produced 17 photos"
    assert_eq "$(tree_signature "$d/out_batch")" "$ref" "batch EXIF read = single read (names and content)"
    assert_eq "$(tree_signature "$d/out_par")" "$ref" "--jobs=4 = sequential (names and content)"

    # Re-run in parallel: everything must be detected as duplicates
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=4 --task=copy "$d/src" "$d/out_par" >/dev/null 2>&1
    assert_eq "$(tree_signature "$d/out_par")" "$ref" "--jobs=4 re-run adds no duplicates"

    # Parallel move in place twice: nothing may be lost
    cp -a "$d/src" "$d/inplace"
    local before; before=$(count_files "$d/inplace" -name '*.jpg')
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=4 --task=move "$d/inplace" "$d/inplace" >/dev/null 2>&1
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=4 --task=move "$d/inplace" "$d/inplace" >/dev/null 2>&1
    assert_eq "$(count_files "$d/inplace" -name '*.jpg')" "$(( before - 2 ))" "--jobs=4 in-place move: only the 2 MD5 duplicates removed"
    assert_eq "$(count_files "$d/inplace" -name '.manage_images_staging*')" "0" "no staging leftovers"
}

test_jobs_validation() {
    section "--jobs / --exif-read validation"
    local d="$WORK/jobsval"; mkdir -p "$d"
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=0 "$d" "$d/out" >/dev/null 2>&1
    assert_eq "$?" "1" "--jobs=0 rejected"
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=abc "$d" "$d/out" >/dev/null 2>&1
    assert_eq "$?" "1" "--jobs=abc rejected"
    LOG_DIR="$WORK/logs" "$MANAGE" --exif-read=fast "$d" "$d/out" >/dev/null 2>&1
    assert_eq "$?" "1" "--exif-read=fast rejected"
    LOG_DIR="$WORK/logs" "$MANAGE" --jobs=auto "$d" "$d/out" >/dev/null 2>&1
    assert_eq "$?" "0" "--jobs=auto accepted"
}

# =============================================================================
# remove_empty_dirs.sh
# =============================================================================

build_cleanup_tree() {
    local r="$1"
    make_jpeg "$r/Wakacje/.picasaoriginals/IMG_0001.jpg"        # Picasa originals
    mkdir -p "$r/Kosz/#recycle"; echo x > "$r/Kosz/#recycle/old.jpg"
    mkdir -p "$r/NAS/@Recycle";  echo x > "$r/NAS/@Recycle/old.mp4"
    mkdir -p "$r/Dokumenty";     echo x > "$r/Dokumenty/umowa.pdf"
    mkdir -p "$r/Edycje";        echo x > "$r/Edycje/IMG_1.xmp"
    mkdir -p "$r/Zdjecia";       make_jpeg "$r/Zdjecia/IMG_2.jpg"
    mkdir -p "$r/Smieci/@eaDir/IMG_3.jpg"
    touch "$r/Smieci/Thumbs.db" "$r/Smieci/.DS_Store" "$r/Smieci/.picasa.ini" "$r/Smieci/@eaDir/IMG_3.jpg/SYNOPHOTO_THUMB_S.jpg"
    mkdir -p "$r/Pusty/a/b" "$r/Ola's/x"
}

test_cleanup_protects_data() {
    section "remove_empty_dirs --delete: protects originals, trash and documents"
    local r="$WORK/cleanup"
    build_cleanup_tree "$r"

    run_cleanup --delete "$r"

    assert_exists "$r/Wakacje/.picasaoriginals/IMG_0001.jpg" "Picasa original kept"
    assert_exists "$r/Kosz/#recycle/old.jpg" "#recycle content kept"
    assert_exists "$r/NAS/@Recycle/old.mp4" "@Recycle content kept"
    assert_exists "$r/Dokumenty/umowa.pdf" "folder with a document kept"
    assert_exists "$r/Edycje/IMG_1.xmp" "folder with an XMP sidecar kept"
    assert_exists "$r/Zdjecia/IMG_2.jpg" "folder with a photo kept"
    assert_missing "$r/Smieci" "junk-only folder (Thumbs.db, @eaDir) deleted"
    assert_missing "$r/Pusty" "nested empty folders deleted"
    assert_missing "$r/Ola's" "empty folder with apostrophe deleted"
    assert_exists "$r" "root directory kept"
}

test_cleanup_dry_run() {
    section "remove_empty_dirs default (dry-run): deletes nothing"
    local r="$WORK/cleanup_dry"
    build_cleanup_tree "$r"
    local before; before=$(find "$r" | wc -l)

    run_cleanup "$r"

    assert_eq "$(find "$r" | wc -l)" "$before" "tree unchanged"
}

test_cleanup_trailing_slash_and_depth() {
    section "remove_empty_dirs: trailing slash and --min-depth"
    local r="$WORK/cleanup_depth"
    mkdir -p "$r/top1" "$r/top2/sub"

    run_cleanup --delete --min-depth=2 "$r/"

    assert_exists "$r/top1" "depth-1 folder kept with --min-depth=2"
    assert_missing "$r/top2/sub" "depth-2 folder deleted (path given with trailing slash)"
}

# =============================================================================
# Benchmark
# =============================================================================

now_ms() { date +%s%3N; }
calc()   { awk "BEGIN { printf \"$1\", $2 }"; }       # calc FORMAT EXPRESSION

# Human-readable duration from milliseconds
fmt_dur() {
    local ms="$1" s=$(( $1 / 1000 ))
    if [ "$s" -ge 3600 ]; then
        printf "%d h %02d min" $(( s / 3600 )) $(( s % 3600 / 60 ))
    elif [ "$s" -ge 60 ]; then
        printf "%d min %02d s" $(( s / 60 )) $(( s % 60 ))
    else
        calc "%.1f s" "$ms / 1000"
    fi
}

# Results filled by run_benchmark, printed in the EFFICIENCY summary
BENCH_DONE="no"
BENCH_N=0; BENCH_BYTES=0; BENCH_N_EXIF=0; BENCH_N_FNAME=0; BENCH_N_VID=0
BENCH_ANALYSIS_MS=0; BENCH_COPY_MS=0; BENCH_RERUN_MS=0; BENCH_MOVE_MS=0
BENCH_EXIFTOOL_MS=0; BENCH_GEN_MS=0; BENCH_IO_MS=0
SMOKE_RUN_S=""; SMOKE_FILES=""

# generate_bench_corpus DIR N VIDEO_MB
# All files have distinct content (no accidental MD5 duplicates) and dates
# spread over many days, so the run creates a realistic folder tree.
generate_bench_corpus() {
    local dir="$1" n="$2" mb="$3"
    BENCH_N_VID=$(( n / 5 ))
    BENCH_N_FNAME=$(( n * 3 / 10 ))
    BENCH_N_EXIF=$(( n - BENCH_N_VID - BENCH_N_FNAME ))
    mkdir -p "$dir/camera" "$dir/phone" "$dir/video"

    local base="$WORK/bench_base.jpg" args="$WORK/bench_args.txt"
    make_jpeg "$base"
    : > "$args"
    local t0 i ts f
    t0=$(date -d "2020-01-01 08:00:00" +%s)

    # Photos with EXIF DateTimeOriginal (camera-style names)
    for ((i = 1; i <= BENCH_N_EXIF; i++)); do
        ts=$(( t0 + i * 7 * 3600 + 17 ))
        f=$(printf "%s/camera/DSC_%05d.jpg" "$dir" "$i")
        cp "$base" "$f"
        printf -- '-q\n-overwrite_original\n-DateTimeOriginal=%s\n%s\n-execute\n' \
            "$(date -d "@$ts" "+%Y:%m:%d %H:%M:%S")" "$f" >> "$args"
    done
    # Photos dated only by filename (EXIF gets written during copy/move)
    for ((i = 1; i <= BENCH_N_FNAME; i++)); do
        ts=$(( t0 + i * 11 * 3600 + 29 ))
        f="$dir/phone/IMG_$(date -d "@$ts" "+%Y%m%d_%H%M%S").jpg"
        cp "$base" "$f"
        printf -- '-q\n-overwrite_original\n-ImageDescription=bench %d\n%s\n-execute\n' "$i" "$f" >> "$args"
    done
    # One exiftool process for all photos (-execute separates the commands)
    "$EXIFTOOL" -@ "$args" >/dev/null 2>&1

    # Videos: QuickTime CreateDate + an mdat payload of the requested size
    local bytes=$(( mb * 1024 * 1024 ))
    for ((i = 1; i <= BENCH_N_VID; i++)); do
        f=$(printf "%s/video/clip_%05d.mp4" "$dir" "$i")
        make_mp4 "$f" $(( t0 + i * 13 * 3600 ))
        if [ "$bytes" -gt 0 ]; then
            { be32 $(( bytes + 8 )); printf 'mdat'; head -c "$bytes" /dev/zero; } >> "$f"
        fi
    done
}

# bench_run VAR_NAME manage_images.sh-args...  → stores elapsed ms in VAR_NAME
bench_run() {
    local var="$1"; shift
    local t; t=$(now_ms)
    run_manage "$@"
    printf -v "$var" '%d' $(( $(now_ms) - t ))
}

run_benchmark() {
    section "benchmark: $BENCH_FILES files (videos ${BENCH_VIDEO_MB} MB each)"
    local b="$WORK/bench" t
    BENCH_N="$BENCH_FILES"

    info "Generating corpus..."
    t=$(now_ms)
    generate_bench_corpus "$b/src" "$BENCH_N" "$BENCH_VIDEO_MB"
    BENCH_GEN_MS=$(( $(now_ms) - t ))
    BENCH_BYTES=$(du -sb "$b/src" | cut -f1)
    assert_eq "$(count_files "$b/src")" "$BENCH_N" "corpus generated ($BENCH_N_EXIF EXIF photos, $BENCH_N_FNAME filename-dated, $BENCH_N_VID videos)"

    # ExifTool startup cost: the fixed price paid once per analyzed file
    info "Measuring ExifTool startup..."
    t=$(now_ms)
    for _ in 1 2 3 4 5; do "$EXIFTOOL" -ver >/dev/null 2>&1; done
    BENCH_EXIFTOOL_MS=$(( ($(now_ms) - t) / 5 ))

    # Raw disk cost of the same data: copy + MD5 of every file, no ExifTool
    info "Measuring raw copy + MD5 speed..."
    t=$(now_ms)
    cp -a "$b/src" "$b/io_probe" && find "$b/io_probe" -type f -exec md5sum {} + >/dev/null
    BENCH_IO_MS=$(( $(now_ms) - t ))
    [ "$BENCH_IO_MS" -lt 1 ] && BENCH_IO_MS=1
    rm -rf "$b/io_probe"

    info "Phase 1/4: analysis (dry-run)..."
    bench_run BENCH_ANALYSIS_MS "$b/src" "$b/out_dry"
    assert_missing "$b/out_dry" "dry-run created nothing"

    info "Phase 2/4: copy..."
    bench_run BENCH_COPY_MS --task=copy "$b/src" "$b/out"
    assert_eq "$(count_files "$b/out")" "$BENCH_N" "copy placed all $BENCH_N files"

    info "Phase 3/4: copy re-run (all duplicates)..."
    bench_run BENCH_RERUN_MS --task=copy "$b/src" "$b/out"
    assert_eq "$(count_files "$b/out")" "$BENCH_N" "re-run added no duplicates"

    info "Phase 4/4: move..."
    cp -a "$b/src" "$b/src_move"
    bench_run BENCH_MOVE_MS --task=move "$b/src_move" "$b/out_move"
    assert_eq "$(count_files "$b/out_move")" "$BENCH_N" "move placed all $BENCH_N files"
    assert_eq "$(count_files "$b/src_move")" "0" "move emptied the source"

    if [ -n "$MIN_RATE" ]; then
        local rate; rate=$(calc "%.2f" "$BENCH_N * 1000 / $BENCH_COPY_MS")
        if awk "BEGIN { exit !($rate >= $MIN_RATE) }"; then
            pass "copy rate $rate files/s >= required $MIN_RATE files/s"
        else
            fail "copy rate $rate files/s < required $MIN_RATE files/s"
        fi
    fi

    rm -rf "$b"   # the corpus can be large; free the space right away
    BENCH_DONE="yes"

    if [ -n "$BENCH_CSV" ]; then
        [ -s "$BENCH_CSV" ] || echo "timestamp,files,video_mb,corpus_mb,analysis_ms,copy_ms,rerun_ms,move_ms,exiftool_startup_ms,disk_io_ms,copy_files_per_s,copy_mb_per_s" > "$BENCH_CSV"
        echo "$(date '+%Y-%m-%d %H:%M:%S'),$BENCH_N,$BENCH_VIDEO_MB,$(calc "%.1f" "$BENCH_BYTES / 1048576"),$BENCH_ANALYSIS_MS,$BENCH_COPY_MS,$BENCH_RERUN_MS,$BENCH_MOVE_MS,$BENCH_EXIFTOOL_MS,$BENCH_IO_MS,$(calc "%.2f" "$BENCH_N * 1000 / $BENCH_COPY_MS"),$(calc "%.2f" "$BENCH_BYTES / 1048576 * 1000 / $BENCH_COPY_MS")" >> "$BENCH_CSV"
        info "Results appended to $BENCH_CSV"
    fi
}

# ---- Configuration comparison (--bench-configs) ----------------------------
MATRIX_ROWS=()

# config_args CONFIG → manage_images.sh options in CONFIG_ARGS
config_args() {
    CONFIG_ARGS=()
    [ "$1" = "default" ] && return 0
    CONFIG_ARGS=("--exif-read=${1%%:*}" "--jobs=${1##*:}")
}

run_benchmark_matrix() {
    section "benchmark: comparing configurations on $BENCH_FILES files"
    local b="$WORK/bench" t cfg i=0 ref="" sig an cp same
    BENCH_N="$BENCH_FILES"
    info "Generating corpus..."
    t=$(now_ms)
    generate_bench_corpus "$b/src" "$BENCH_N" "$BENCH_VIDEO_MB"
    BENCH_GEN_MS=$(( $(now_ms) - t ))
    BENCH_BYTES=$(du -sb "$b/src" | cut -f1)
    assert_eq "$(count_files "$b/src")" "$BENCH_N" "corpus generated ($BENCH_N_EXIF EXIF photos, $BENCH_N_FNAME filename-dated, $BENCH_N_VID videos)"

    IFS=',' read -ra cfgs <<< "$BENCH_CONFIGS"
    for cfg in "${cfgs[@]}"; do
        i=$((i + 1))
        config_args "$cfg"
        info "Config $i/${#cfgs[@]}: $cfg — analysis (dry-run)..."
        bench_run an "${CONFIG_ARGS[@]}" "$b/src" "$b/out_dry_$i"
        info "Config $i/${#cfgs[@]}: $cfg — copy..."
        bench_run cp "${CONFIG_ARGS[@]}" --task=copy "$b/src" "$b/out_$i"
        assert_eq "$(count_files "$b/out_$i")" "$BENCH_N" "[$cfg] copy placed all $BENCH_N files"
        sig=$(tree_signature "$b/out_$i" | md5sum | cut -d' ' -f1)
        if [ -z "$ref" ]; then ref="$sig"; same="reference"
        elif [ "$sig" = "$ref" ]; then same="yes"; pass "[$cfg] output identical to the first configuration"
        else same="NO"; fail "[$cfg] output differs from the first configuration"
        fi
        rm -rf "$b/out_$i" "$b/out_dry_$i"
        MATRIX_ROWS+=("$cfg|$an|$cp|$same")
    done

    if [ -n "$MIN_RATE" ]; then
        local last="${MATRIX_ROWS[-1]}" last_cp rate
        last_cp=$(echo "$last" | cut -d'|' -f3)
        rate=$(calc "%.2f" "$BENCH_N * 1000 / $last_cp")
        if awk "BEGIN { exit !($rate >= $MIN_RATE) }"; then
            pass "copy rate of the last configuration $rate files/s >= required $MIN_RATE"
        else
            fail "copy rate of the last configuration $rate files/s < required $MIN_RATE"
        fi
    fi
    if [ -n "$BENCH_CSV" ]; then
        [ -s "$BENCH_CSV" ] || echo "timestamp,config,files,video_mb,corpus_mb,analysis_ms,copy_ms,copy_files_per_s,identical" > "$BENCH_CSV"
        local row c a k sm
        for row in "${MATRIX_ROWS[@]}"; do
            IFS='|' read -r c a k sm <<< "$row"
            echo "$(date '+%Y-%m-%d %H:%M:%S'),$c,$BENCH_N,$BENCH_VIDEO_MB,$(calc "%.1f" "$BENCH_BYTES / 1048576"),$a,$k,$(calc "%.2f" "$BENCH_N * 1000 / $k"),$sm" >> "$BENCH_CSV"
        done
        info "Results appended to $BENCH_CSV"
    fi
    rm -rf "$b"
}

print_matrix() {
    [ "${#MATRIX_ROWS[@]}" -gt 0 ] || return 0
    local n="$BENCH_N" base_an base_cp row cfg an cp same
    printf "\n${C_BOLD}===== EFFICIENCY: CONFIGURATION COMPARISON =====${C_RESET}\n"
    printf "Corpus: %d files (%d EXIF photos, %d filename-dated, %d videos), %s MB, CPU cores: %s\n\n" \
        "$n" "$BENCH_N_EXIF" "$BENCH_N_FNAME" "$BENCH_N_VID" "$(calc "%.1f" "$BENCH_BYTES / 1048576")" "$(nproc 2>/dev/null || echo '?')"
    printf "  %-16s %11s %9s %11s %9s %9s %9s %10s\n" "Config" "Analysis" "files/s" "Copy" "files/s" "ms/file" "Speedup" "Identical"
    printf "  %-16s %11s %9s %11s %9s %9s %9s %10s\n" "----------------" "-----------" "---------" "-----------" "---------" "---------" "---------" "----------"
    IFS='|' read -r cfg base_an base_cp same <<< "${MATRIX_ROWS[0]}"
    for row in "${MATRIX_ROWS[@]}"; do
        IFS='|' read -r cfg an cp same <<< "$row"
        printf "  %-16s %11s %9s %11s %9s %9s %8sx %10s\n" "$cfg" "$(fmt_dur "$an")" "$(calc "%.1f" "$n * 1000 / $an")" \
            "$(fmt_dur "$cp")" "$(calc "%.1f" "$n * 1000 / $cp")" "$(calc "%.1f" "$cp / $n")" \
            "$(calc "%.1f" "$base_cp / $cp")" "$same"
    done
    echo ""
    echo "Config = EXIF read mode : parallel jobs (\"default\" = script defaults)."
    echo "Speedup = copy time of the first configuration / copy time of this one."
    echo "Identical = output tree (names + MD5) equal to the first configuration."
    IFS='|' read -r cfg an cp same <<< "${MATRIX_ROWS[-1]}"
    echo ""
    echo "Projection for copy mode with \"$cfg\":"
    local k
    for k in 1000 10000 50000; do
        printf "  %6d files ≈ %s\n" "$k" "$(fmt_dur $(( cp * k / n )))"
    done
}

# One row of the phase table: NAME MS FILES
bench_row() {
    local name="$1" ms="$2" n="$3"
    [ "$ms" -lt 1 ] && ms=1
    printf "  %-32s %12s %10s %10s\n" "$name" "$(fmt_dur "$ms")" \
        "$(calc "%.1f" "$n * 1000 / $ms")" "$(calc "%.0f" "$ms / $n")"
}

print_efficiency() {
    [ "$BENCH_DONE" = "yes" ] || [ -n "$SMOKE_RUN_S" ] || return 0

    printf "\n${C_BOLD}===== EFFICIENCY =====${C_RESET}\n"
    if [ "$BENCH_DONE" = "yes" ]; then
        local n="$BENCH_N" mb
        mb=$(calc "%.1f" "$BENCH_BYTES / 1048576")
        printf "Corpus: %d files (%d EXIF photos, %d filename-dated, %d videos), %s MB, generated in %s\n\n" \
            "$n" "$BENCH_N_EXIF" "$BENCH_N_FNAME" "$BENCH_N_VID" "$mb" "$(fmt_dur "$BENCH_GEN_MS")"
        printf "  %-32s %12s %10s %10s\n" "Phase" "Time" "Files/s" "ms/file"
        printf "  %-32s %12s %10s %10s\n" "--------------------------------" "------------" "----------" "----------"
        bench_row "Analysis only (dry-run)" "$BENCH_ANALYSIS_MS" "$n"
        bench_row "Copy (analysis + copy)" "$BENCH_COPY_MS" "$n"
        bench_row "Copy re-run (all duplicates)" "$BENCH_RERUN_MS" "$n"
        bench_row "Move (analysis + move)" "$BENCH_MOVE_MS" "$n"

        local per_file_analysis=$(( BENCH_ANALYSIS_MS / n ))
        local copy_extra=$(( (BENCH_COPY_MS - BENCH_ANALYSIS_MS) / n ))
        [ "$copy_extra" -lt 0 ] && copy_extra=0
        local share; share=$(calc "%.0f" "$BENCH_EXIFTOOL_MS * 100 / ($per_file_analysis > 0 ? $per_file_analysis : 1)")
        [ "$share" -gt 100 ] && share=100

        echo ""
        echo "Where the time goes:"
        printf "  ExifTool startup:          %4d ms per call (one call per analyzed file)\n" "$BENCH_EXIFTOOL_MS"
        printf "  Analysis cost:             %4d ms per file → ~%d%% is ExifTool startup\n" "$per_file_analysis" "$share"
        printf "  Copy work on top:          %4d ms per file (cp, MD5, EXIF write for %d filename-dated)\n" "$copy_extra" "$BENCH_N_FNAME"
        printf "  Disk (cp + MD5 only):      %s MB/s (%s for the whole corpus)\n" \
            "$(calc "%.1f" "$BENCH_BYTES / 1048576 * 1000 / $BENCH_IO_MS")" "$(fmt_dur "$BENCH_IO_MS")"
        printf "  Data rate of a full copy:  %s MB/s (limited by per-file work, not by the disk)\n" \
            "$(calc "%.1f" "$BENCH_BYTES / 1048576 * 1000 / ($BENCH_COPY_MS > 0 ? $BENCH_COPY_MS : 1)")"

        echo ""
        echo "Projection for copy mode (same machine, same mix of files):"
        local k
        for k in 1000 10000 50000; do
            printf "  %6d files ≈ %s\n" "$k" "$(fmt_dur $(( BENCH_COPY_MS * k / n )))"
        done
        if [ "$share" -ge 50 ]; then
            echo ""
            echo "Note: ExifTool startup dominates. Keeping one ExifTool process alive"
            echo "      (-stay_open) would remove most of this cost."
        fi
        local ms_per_mb; ms_per_mb=$(calc "%.0f" "$BENCH_IO_MS * 1048576 / ($BENCH_BYTES > 0 ? $BENCH_BYTES : 1)")
        echo "Note: benchmark photos are tiny (~1 KB). Each real photo adds disk time:"
        echo "      ~${ms_per_mb} ms per MB here (a 5 MB photo ≈ $(( ms_per_mb * 5 )) ms on top of the figures above)."
    fi
    if [ -n "$SMOKE_RUN_S" ]; then
        echo ""
        printf "Smoke test: manage_images.sh --task=move on %s files took %s s → %s files/s\n" \
            "$SMOKE_FILES" "$SMOKE_RUN_S" "$(calc "%.1f" "$SMOKE_FILES / ($SMOKE_RUN_S > 0 ? $SMOKE_RUN_S : 1)")"
    fi
}

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------
START=$(date +%s)

if [ "$BENCH_ONLY" != "yes" ]; then
test_move_in_place
test_move_target_inside_source
test_dry_run_is_read_only
test_copy_writes_exif_only_to_destination
test_move_with_filename_date
test_duplicates_and_collisions
test_date_validation
test_quoted_paths
test_video_utc
test_source_tags
test_xmp_sidecars
test_limit_after_ignore
test_unreadable_never_duplicate
test_copy_verification
test_no_overwrite_primitives
test_damaged_files_held_back
test_benign_warnings
test_rw2_raw
test_video_time_zone_rule
test_preview_plan
test_kept_copy_name_and_name_date
test_damaged_in_summary
test_extract_damaged
test_compress_videos
test_lock_file
test_staging_leftover
test_pipe_in_names
test_extension_case
test_parallel_matches_sequential
test_jobs_validation
test_cleanup_protects_data
test_cleanup_dry_run
test_cleanup_trailing_slash_and_depth
fi

REGRESSION_S=$(( $(date +%s) - START ))

SMOKE_RESULT="skipped (use --with-smoke)"
if [ "$WITH_SMOKE" = "yes" ]; then
    section "integration smoke test (test_manage_images.sh)"
    "$SMOKE" 2>&1 | tee "$WORK/smoke.log"
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then
        pass "test_manage_images.sh"
        SMOKE_RESULT="passed"
    else
        fail "test_manage_images.sh (see its output above)"
        SMOKE_RESULT="FAILED"
    fi
    SMOKE_RUN_S=$(sed -n 's/.*Run time (manage_images.sh): \([0-9]*\)s.*/\1/p' "$WORK/smoke.log" | tail -1)
    SMOKE_FILES=$(sed -n 's/.*Generated images: \([0-9]*\), videos: \([0-9]*\).*/\1 \2/p' "$WORK/smoke.log" | tail -1 | awk '{print $1 + $2}')
    [ -n "$SMOKE_FILES" ] || SMOKE_RUN_S=""
fi

BENCH_RESULT="skipped (use --benchmark)"
if [ "$WITH_BENCH" = "yes" ]; then
    if [ -n "$BENCH_CONFIGS" ]; then
        run_benchmark_matrix
        BENCH_RESULT="done ($BENCH_N files, ${#MATRIX_ROWS[@]} configurations)"
    else
        run_benchmark
        BENCH_RESULT="done ($BENCH_N files)"
    fi
fi

print_efficiency
print_matrix

printf "\n${C_BOLD}===== SUMMARY =====${C_RESET}\n"
printf "Assertions: %d passed, %d failed (total %d s, regression tests %d s)\n" \
    "$PASSED" "$FAILED" "$(( $(date +%s) - START ))" "$REGRESSION_S"
printf "Smoke test: %s\n" "$SMOKE_RESULT"
printf "Benchmark:  %s\n" "$BENCH_RESULT"
if [ "$FAILED" -gt 0 ]; then
    printf "${C_RED}Failed:${C_RESET}\n"
    for n in "${FAILED_NAMES[@]}"; do printf "  - %s\n" "$n"; done
    exit 1
fi
printf "${C_GREEN}${C_BOLD}OK — all regression tests passed${C_RESET}\n"
exit 0
