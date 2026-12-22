#!/bin/bash

# Script for managing and organizing image and video files
# Uses exiftool for metadata analysis

# ====================================
# CONFIGURATION - Base Paths
# ====================================

# Get script directory (where this script is located)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Log directory (where debug logs will be saved)
# Can be overridden by setting LOG_DIR environment variable
LOG_DIR="${LOG_DIR:-.}"

# Create log directory if it doesn't exist
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR="."

# Lock file (prevents multiple simultaneous runs against the same target directory)
# Use a hash of the canonical destination directory so runs targeting different output
# directories can execute concurrently without colliding.
LOCK_FILE=""

# ====================================
# CONFIGURATION
# ====================================

# Path to exiftool (relative to script directory)
EXIFTOOL="$SCRIPT_DIR/Image-ExifTool/exiftool"

# Image file extensions
IMAGE_EXTENSIONS="jpg jpeg png gif bmp tiff tif raw cr2 nef arw rw2 dng heic heif webp"

# Video file extensions
VIDEO_EXTENSIONS="mp4 mov avi mkv wmv flv webm m4v mpg mpeg 3gp mts m2ts"

# File path patterns to ignore (substring match against full path)
# Can be extended at runtime via --ignoreFile=Pattern1,Pattern2
# Default built-in ignore patterns skip Synology photo cache thumbnails.
IGNORE_FILE_PATTERNS=("SYNOPHOTO_THUMB_")

# Known source types for --keepSourceTag.
# Format: "path_pattern:TagLabel" — if the full file path contains path_pattern,
# the TagLabel is appended to the generated filename.
# Format: "re:REGEX:TagLabel" — REGEX (bash ERE, no ':' allowed) is matched
# against the file NAME only. Used for short markers such as WhatsApp's
# "-WA0001" that would otherwise match unrelated paths (e.g. "Trip-WAles/").
# Patterns are checked in order; first match wins.
# Add or remove entries to customise which sources get labelled.
SOURCE_TAG_RULES=(
    "Screenshot_:Screenshot"
    "screenshot_:Screenshot"
    "Screenshots/:Screenshot"
    "re:-WA[0-9]{4}:WhatsApp"
    "WhatsApp:WhatsApp"
    "Whatsapp:WhatsApp"
    "whatsapp:WhatsApp"
    "Signal/:Signal"
    "signal-:Signal"
    "Telegram:Telegram"
    "telegram:Telegram"
    "Messenger:Messenger"
    "messenger:Messenger"
    "Viber:Viber"
    "viber:Viber"
    "FB_IMG_:Facebook"
    "FB_VID_:Facebook"
    "re:^received_[0-9]+:Facebook"
    "Facebook:Facebook"
    "facebook:Facebook"
    "Wiadomości/:Wiadomosci"
    "Wiadomosci/:Wiadomosci"
    "Messages/:Wiadomosci"
    "MmsCamera:Wiadomosci"
    "Paint_:Paint"
    "paint_:Paint"
)

# Whether to append source tag to generated filename (set by --keepSourceTag)
KEEP_SOURCE_TAG="no"

# Number of parallel workers (--jobs=N | --jobs=auto). 1 = sequential.
# Default "auto" = number of logical CPUs reported by nproc (capped at 64).
JOBS="auto"
JOBS_LABEL=""

# How EXIF is read (--exif-read=batch|single):
#   batch  — one exiftool process per chunk of files (fast, default)
#   single — one exiftool process per file (old behaviour, slow)
EXIF_READ_MODE="batch"

# Damaged-file check (--allow-damaged turns it off): files that ExifTool cannot
# read or reports as broken (empty, unreadable, format error, truncated) are
# left in the source and listed in log_damaged_files.log instead of being
# copied/moved into the collection.
CHECK_DAMAGED="yes"
# ExifTool warnings that mean the file itself is broken (case-insensitive ERE)
DAMAGE_WARNING_RE='format error|truncat|corrupt|missing .*(eoi|data)|error reading|bad .*(offset|size|length)'

# Warnings that match the pattern above but do NOT mean the photo or video is
# broken - the picture/video data is intact:
#   [minor] ...                  ExifTool marks the warning itself as minor
#   ... PrintIM ...              Epson Print Image Matching block (print
#                                settings in EXIF) with a bad size
#   Unknown trailer with ...     extra bytes after the video data; still
#                                damage when the trailer is a cut-off 'mdat'
#                                (media data), i.e. the video is incomplete
is_benign_warning() {
    local w="${1,,}"
    [[ "$w" == "[minor]"* ]] && return 0
    [[ "$w" == *printim* ]] && return 0
    [[ "$w" == "unknown trailer"* && "$w" != *"'mdat'"* ]] && return 0
    return 1
}

# Field separator of the internal work files (analysis results, status).
# ASCII "unit separator" (0x1F): unlike "|" it does not occur in file names.
SEP=$'\x1f'

# Directory cleaned of leftover staging files when the script exits
CLEANUP_DIR=""
STAGING_PREFIX=".manage_images_staging_"

# Latest date accepted as valid (now + 1 day tolerance for clock/timezone skew).
# Computed once; validate_date compares against it as a fixed-width string.
MAX_VALID_DATE="$(date -d '+1 day' '+%Y-%m-%d %H:%M:%S')"

# Directories to skip (Picasa, Synology NAS, etc.)
EXCLUDE_DIRS=(
    "@eaDir"
    ".picasaoriginals" 
    "Picasa"
    ".thumbnails"
    "#recycle"
    "@Recycle"
    ".synology"
    "@tmp"
    ".DS_Store"
    "Thumbs.db"
    "desktop.ini"
    "ehthumbs.db"
)

canonicalize_path() {
    local path="$1"

    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$path" 2>/dev/null || printf '%s' "$path"
    elif command -v readlink >/dev/null 2>&1; then
        readlink -f "$path" 2>/dev/null || printf '%s' "$path"
    else
        if [ -d "$path" ]; then
            (cd "$path" 2>/dev/null && pwd)
        else
            local dir
            dir=$(dirname "$path")
            local base
            base=$(basename "$path")
            if [ -d "$dir" ]; then
                (cd "$dir" 2>/dev/null && printf '%s/%s' "$(pwd)" "$base")
            else
                printf '%s' "$path"
            fi
        fi
    fi
}

set_lock_file() {
    local output_dir="$1"
    local canonical_output
    canonical_output=$(canonicalize_path "$output_dir")
    local lock_hash
    lock_hash=$(printf '%s' "$canonical_output" | md5sum | cut -d' ' -f1)
    LOCK_FILE="/tmp/manage_images_output_${lock_hash}.lock"
}

# Is the process running, whoever owns it? kill -0 alone also fails for a live
# process of another user (no permission), so /proc and ps are asked as well.
pid_running() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$1" 2>/dev/null || [ -d "/proc/$1" ] || ps -p "$1" >/dev/null 2>&1
}

# ====================================
# FUNCTIONS
# ====================================

# Display help
show_help() {
    cat << EOF
Usage: $0 [OPTIONS] <source_directory> <target_directory>

Script manages and organizes image and video files based on EXIF metadata.
Analyzes files in the source directory and optionally copies/moves them to target directory
organized by date (YYYY/MM/DD structure).

DOCUMENTATION:
    README.md           Quick start guide and overview
    DETAILS.md          Comprehensive technical documentation

ARGUMENTS:
    source_directory    Directory with photos/videos to process
    target_directory    Target directory for organized files

OPTIONS:
    -h, --help              Display this help
    --limit=N               Analyze only first N files (default: all)
    --task=ACTION           Action to perform: copy, move (default: dry-run)
    --no-fallback-date      Don't use system date as fallback (files without EXIF = NONE)
    --min-year=YYYY         Minimum year for EXIF dates (default: 1990)
    --ignoreFile=P1,P2      Skip files whose path contains any of the given substrings
                            (comma-separated, e.g. Screenshot_,Paint_)
    --jobs=N|auto           Number of parallel workers (default: auto = number of
                            logical CPUs, incl. Hyper-Threading). Analysis is split
                            into N chunks; copy/move work is split by target folder,
                            so workers never write into the same folder. Results are
                            identical to --jobs=1. Use --jobs=1 to keep the machine
                            free for other work (e.g. a NAS serving files).
    --exif-read=MODE        batch (default): one exiftool process reads many files
                            single: one exiftool process per file (old, slow)
    --allow-damaged         Do not hold back files that ExifTool reports as damaged
                            (empty, unreadable, format error, truncated). By default
                            such files stay in the source and are listed in
                            log_damaged_files.log.
    --keepSourceTag         Append a label to the filename for known source types.
                            Only files matching a defined rule receive a tag —
                            unrecognised files stay plain (IMG_.../VID_...).
                            Built-in types: Screenshot, WhatsApp, Signal, Telegram,
                                            Messenger, Viber, Facebook, Wiadomosci, Paint
                            Patterns are matched against the FULL path (filename + dirs).
                            Examples:
                              Screenshot_20230709-113040.png  → IMG_20230709_113040_990_Screenshot.png
                              signal-2023-10-15-143022.jpg    → IMG_20231015_143022_Signal.jpg
                              IMG-20231015-WA0001.jpg         → IMG_20231015_000000_WhatsApp.jpg
                              WhatsApp-2023-10-15-143022.jpg  → IMG_20231015_143022_WhatsApp.jpg
                              FB_IMG_1697376732123.jpg        → IMG_20231015_143022_Facebook.jpg
                              Facebook/IMG_20231015.jpg       → IMG_20231015_000000_Facebook.jpg
                              Messages/photo.jpg              → IMG_20231015_000000_Wiadomosci.jpg
                              IMG_20231003_191232.jpg         → IMG_20231003_191232.jpg  (no tag)

ENVIRONMENT VARIABLES:
    LOG_DIR                 Directory for log files (default: current directory)
                            Example: LOG_DIR=/tmp/photo_logs $0 ./src ./res

SCRIPT PATHS (automatic - work from any directory):
    Script location         Auto-detected: $(dirname "${BASH_SOURCE[0]}")
    ExifTool              Auto-located: ./Image-ExifTool/exiftool (relative to script)
    Log directory         Configurable via LOG_DIR env variable

HOW TO RUN FROM DIFFERENT DIRECTORIES:

  1. Run from script directory (simplest):
     cd /path/to/script
     ./manage_images.sh ./src ./dest

  2. Run from any directory with full paths:
     /path/to/script/manage_images.sh /home/user/photos /home/user/organized

  3. Run from any directory with custom log location:
     LOG_DIR=/var/log/photos /path/to/script/manage_images.sh ./src ./dest

  4. Run with all options from different directory:
     LOG_DIR=/tmp/logs /path/to/script/manage_images.sh \
       --task=copy --limit=1000 --min-year=2015 \
       /mnt/nas/photos /home/user/organized_photos

WORK MODES:
    dry-run             Analysis only, no copying (default)
    copy                Copy files to target directory
    move                Move files to target directory

EXAMPLES:
    # Analysis only (dry-run)
    $0 ./src ./res
    
    # Analysis with custom log directory
    LOG_DIR=/var/log/photo_org $0 ./src ./res
    
    # Analysis with limit
    $0 --limit=10 ./src ./res
    
    # Copying files
    $0 --task=copy ./src ./res
    
    # Moving with limit and minimum year 2000
    $0 --task=move --limit=100 --min-year=2000 ./src ./res
    
    # Skip screenshots and Paint files
    $0 --task=copy --ignoreFile=Screenshot_,Paint_ ./src ./res
    
    # Preserve source label in filename (Screenshot, Signal, WA, etc.)
    $0 --task=copy --keepSourceTag ./src ./res
    
    # Full path, only EXIF > 2010, logs to /tmp
    LOG_DIR=/tmp $0 --task=copy --min-year=2010 /home/user/photos /home/user/output

SUPPORTED EXTENSIONS:
    Images: $IMAGE_EXTENSIONS
    Video:  $VIDEO_EXTENSIONS

SKIPPED DIRECTORIES:
    $(printf '%s, ' "${EXCLUDE_DIRS[@]}" | sed 's/, $//')

SKIPPED FILE PATTERNS (--ignoreFile):
    $([ ${#IGNORE_FILE_PATTERNS[@]} -gt 0 ] && printf '%s, ' "${IGNORE_FILE_PATTERNS[@]}" | sed 's/, $//' || echo "(none)")

EOF
}

# Check if file path matches any of the ignore patterns
# Returns 0 (true) if the file should be ignored, 1 (false) otherwise
should_ignore_file() {
    local file="$1"
    for pattern in "${IGNORE_FILE_PATTERNS[@]}"; do
        if [[ "$file" == *"$pattern"* ]]; then
            return 0
        fi
    done
    return 1
}

# Extract a source tag by matching the full file path against SOURCE_TAG_RULES.
# Returns the TagLabel of the first matching rule, or empty string if no rule matches.
# Only files whose path contains a known pattern receive a tag — all others stay plain.
#
# Examples (with default rules):
#   .../Screenshots/Screenshot_20230709-113040.png  → "Screenshot"
#   .../signal-2023-10-15-143022.jpg                → "Signal"
#   .../IMG-20231015-WA0001.jpg                     → "WhatsApp"
#   .../WhatsApp/IMG_20231015_143022.jpg             → "WhatsApp"
#   .../IMG_20231003_191232.jpg                     → "" (no rule matches → no tag)
#
extract_source_tag() {
    local file="$1"
    local name="${file##*/}"
    for rule in "${SOURCE_TAG_RULES[@]}"; do
        local tag="${rule##*:}"
        if [[ "$rule" == re:* ]]; then
            local body="${rule#re:}"
            local regex="${body%:*}"
            if [[ "$name" =~ $regex ]]; then
                echo "$tag"
                return 0
            fi
            continue
        fi
        local pattern="${rule%%:*}"
        if [[ "$file" == *"$pattern"* ]]; then
            echo "$tag"
            return 0
        fi
    done
    # No rule matched — return empty (no tag appended)
}

# Build find(1) argument arrays (no eval: paths with quotes or spaces are safe).
#   FIND_PRUNE_ARGS : \( -path '*/dir1' -o -path '*/dir2' ... \) -prune
#   FIND_EXT_ARGS   : \( -iname '*.ext1' -o -iname '*.ext2' ... \)
build_find_args() {
    FIND_PRUNE_ARGS=("(")
    local first=1
    for dir in "${EXCLUDE_DIRS[@]}"; do
        [ "$first" -eq 1 ] || FIND_PRUNE_ARGS+=("-o")
        FIND_PRUNE_ARGS+=("-path" "*/$dir")
        first=0
    done
    FIND_PRUNE_ARGS+=(")" "-prune")

    FIND_EXT_ARGS=("(")
    first=1
    for ext in $IMAGE_EXTENSIONS $VIDEO_EXTENSIONS; do
        [ "$first" -eq 1 ] || FIND_EXT_ARGS+=("-o")
        FIND_EXT_ARGS+=("-iname" "*.$ext")
        first=0
    done
    FIND_EXT_ARGS+=(")")
}

# Fetch a URL into a file with curl or wget (follows redirects).
fetch_url() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "$out" "$url" 2>/dev/null
    else
        wget -q -O "$out" "$url" 2>/dev/null
    fi
}

# Print the SHA-256 of a file (sha256sum, shasum or openssl).
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    fi
}

# Check a downloaded file against its line in exiftool.org/checksums.txt:
#   SHA2-256(Image-ExifTool-13.69.tar.gz)= 6426f7...
# Returns 0 only when both hashes are known and equal.
verify_exiftool_checksum() {
    local file="$1" name="$2" url="$3" sums="$4"
    local expected actual
    if ! fetch_url "$url" "$sums" || [ ! -s "$sums" ]; then
        echo "Error: cannot download the checksum list ($url)."
        return 1
    fi
    expected=$(grep -F "SHA2-256(${name})=" "$sums" | head -1 | awk '{print $NF}' | tr 'A-F' 'a-f')
    if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        echo "Error: no SHA-256 for $name in the checksum list."
        return 1
    fi
    actual=$(sha256_of "$file")
    if [ -z "$actual" ]; then
        echo "Error: no SHA-256 tool (sha256sum, shasum or openssl) to verify the download."
        return 1
    fi
    if [ "$actual" != "$expected" ]; then
        echo "Error: SHA-256 mismatch for $name — the download was not installed."
        echo "       expected $expected"
        echo "       got      $actual"
        return 1
    fi
    echo "  SHA-256 verified: $actual"
}

# Download the latest ExifTool release from exiftool.org and install it
# into "$SCRIPT_DIR/Image-ExifTool". Returns 0 on success, 1 on any failure.
#
# Triggered automatically by check_exiftool() when the bundled binary is
# missing. Set NO_AUTO_DOWNLOAD=1 in the environment to disable.
download_exiftool() {
    local target_dir="$SCRIPT_DIR/Image-ExifTool"
    local base_url="https://exiftool.org"

    if [ "${NO_AUTO_DOWNLOAD:-0}" = "1" ]; then
        echo "Auto-download disabled (NO_AUTO_DOWNLOAD=1)."
        return 1
    fi

    echo "ExifTool not found at: $EXIFTOOL"
    echo "Attempting to download the latest release from $base_url ..."

    # Need curl or wget, plus tar
    local fetcher=""
    if command -v curl >/dev/null 2>&1; then
        fetcher="curl"
    elif command -v wget >/dev/null 2>&1; then
        fetcher="wget"
    else
        echo "Error: neither 'curl' nor 'wget' is available — cannot download ExifTool."
        echo "       Install it manually: https://exiftool.org/install.html"
        return 1
    fi
    if ! command -v tar >/dev/null 2>&1; then
        echo "Error: 'tar' is not available — cannot extract ExifTool archive."
        return 1
    fi

    # Resolve latest version from the well-known endpoint
    local version=""
    if [ "$fetcher" = "curl" ]; then
        version=$(curl -fsSL "$base_url/ver.txt" 2>/dev/null | tr -d '[:space:]')
    else
        version=$(wget -qO- "$base_url/ver.txt" 2>/dev/null | tr -d '[:space:]')
    fi
    # Guard against an HTML error page or anything that is not a version number
    if ! [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]]; then
        version=""
    fi
    if [ -z "$version" ]; then
        echo "Error: could not determine latest ExifTool version (no response from $base_url/ver.txt)."
        return 1
    fi
    echo "  Latest version: $version"

    # Download into a temporary directory and only commit on full success
    local tmpdir
    tmpdir=$(mktemp -d 2>/dev/null) || {
        echo "Error: cannot create temporary directory for download."
        return 1
    }
    local tarball="$tmpdir/exiftool.tar.gz"
    # exiftool.org links its release archives to SourceForge; the direct
    # exiftool.org URL is tried first and SourceForge is the fallback.
    local urls=(
        "$base_url/Image-ExifTool-${version}.tar.gz"
        "https://sourceforge.net/projects/exiftool/files/Image-ExifTool-${version}.tar.gz/download"
    )
    local downloaded="no"
    local url
    for url in "${urls[@]}"; do
        echo "  Downloading: $url"
        if fetch_url "$url" "$tarball" && [ -s "$tarball" ]; then
            downloaded="yes"
            break
        fi
        echo "  ...not available, trying next source"
    done
    if [ "$downloaded" != "yes" ]; then
        echo "Error: download failed."
        rm -rf "$tmpdir"
        return 1
    fi

    # Verify the archive against the SHA-256 published by exiftool.org
    if ! verify_exiftool_checksum "$tarball" "Image-ExifTool-${version}.tar.gz" \
            "$base_url/checksums.txt" "$tmpdir/checksums.txt"; then
        echo "       Install it manually: https://exiftool.org/install.html"
        rm -rf "$tmpdir"
        return 1
    fi

    echo "  Extracting..."
    if ! tar -xzf "$tarball" -C "$tmpdir" 2>/dev/null; then
        echo "Error: extraction failed (archive may be corrupt)."
        rm -rf "$tmpdir"
        return 1
    fi

    # Locate the extracted Image-ExifTool-XX.XX/ directory
    local extracted
    extracted=$(find "$tmpdir" -maxdepth 1 -type d -name 'Image-ExifTool-*' 2>/dev/null | head -1)
    if [ -z "$extracted" ] || [ ! -f "$extracted/exiftool" ]; then
        echo "Error: extracted archive does not contain the expected 'exiftool' script."
        rm -rf "$tmpdir"
        return 1
    fi

    # Install: replace any pre-existing Image-ExifTool/ directory atomically-ish
    if [ -d "$target_dir" ]; then
        rm -rf "$target_dir" || {
            echo "Error: cannot remove existing $target_dir (check permissions)."
            rm -rf "$tmpdir"
            return 1
        }
    fi
    if ! mv "$extracted" "$target_dir" 2>/dev/null; then
        echo "Error: cannot install ExifTool to $target_dir (check permissions)."
        rm -rf "$tmpdir"
        return 1
    fi
    chmod +x "$target_dir/exiftool" 2>/dev/null
    rm -rf "$tmpdir"

    # Verify the install actually runs
    if [ ! -x "$target_dir/exiftool" ] || ! "$target_dir/exiftool" -ver >/dev/null 2>&1; then
        echo "Error: ExifTool installed but does not execute (Perl missing or layout invalid)."
        return 1
    fi

    echo "ExifTool $version installed to: $target_dir"
    echo ""
    return 0
}

# Check if exiftool exists; auto-download the latest release if it does not.
check_exiftool() {
    if [ ! -f "$EXIFTOOL" ]; then
        if ! download_exiftool; then
            echo "Error: exiftool not found at $EXIFTOOL and auto-download failed."
            exit 1
        fi
    fi

    # Show exiftool version
    local version
    version=$("$EXIFTOOL" -ver 2>/dev/null)
    if [ -z "$version" ]; then
        echo "Error: $EXIFTOOL is present but cannot execute (Perl missing?)."
        exit 1
    fi
    echo "ExifTool version: $version"
    echo ""
}

# Check if source directory exists
check_source_dir() {
    local src_dir="$1"
    
    if [ ! -d "$src_dir" ]; then
        echo "Error: Source directory '$src_dir' does not exist"
        exit 1
    fi
}

# Calculate MD5 of file
get_file_md5() {
    local sum
    sum=$(md5sum -- "$1" 2>/dev/null) || return 0
    sum="${sum%%[[:space:]]*}"
    printf '%s\n' "${sum#\\}"
}

# Generate unique filename if file already exists
#
#   $1 target_path   proposed destination
#   $2 content_file  file whose content is compared (MD5) against existing files
#                    (the source itself, or a staged copy with EXIF already written)
#   $3 source_file   the original source file (defaults to $2); used to detect
#                    that the "existing" file IS the source (same inode)
#   $4 content_md5   optional, already computed MD5 of $2
#
# Prints one of:
#   <path>  free destination path
#   UNREADABLE  the content checksum could not be computed
#   SKIP    an identical copy (same MD5) already exists at the destination
#   SAME    the source file itself already sits at the destination; it must
#           be left alone (never deleted as a "duplicate" of itself)
generate_unique_path() {
    local target_path="$1"
    local content_file="$2"
    local source_file="${3:-$2}"
    local source_md5="${4:-}"

    local dir="${target_path%/*}" filename="${target_path##*/}"
    local name="${filename%.*}" ext="${filename##*.}"
    local src_ext="${source_file##*.}"

    # For every candidate name (name, name_1, name_2, ...) the file may already
    # exist with the extension in another case (IMG_x.JPG from an older run or
    # camera): all those variants count as the same name.
    local counter=0 base v w found existing_md5 checked
    while :; do
        if [ "$counter" -eq 0 ]; then base="${dir}/${name}"; else base="${dir}/${name}_${counter}"; fi
        found=0
        checked=()
        for v in "${base}.${ext}" "${base}.${ext^^}" "${base}.${src_ext}"; do
            [ -f "$v" ] || continue
            # skip a variant already seen (same name, or the same file on a
            # case-insensitive file system)
            for w in "${checked[@]}"; do [ "$v" -ef "$w" ] && continue 2; done
            checked+=("$v")
            found=1

            # The source is already at the destination (source dir == target
            # dir, or target dir nested inside source dir on a re-run)
            if [ "$source_file" -ef "$v" ]; then
                echo "SAME"
                return 0
            fi

            # Compare content. An empty checksum means the file could not be
            # read: it is NEVER treated as equal (that would delete a source
            # as a false duplicate).
            [ -z "$source_md5" ] && source_md5=$(get_file_md5 "$content_file")
            if [ -z "$source_md5" ]; then
                echo "UNREADABLE"
                return 0
            fi
            existing_md5=$(get_file_md5 "$v")
            if [ -n "$existing_md5" ] && [ "$source_md5" = "$existing_md5" ]; then
                echo "SKIP${SEP}$v"
                return 0
            fi
        done
        if [ "$found" -eq 0 ]; then
            echo "${base}.${ext}"
            return 0
        fi
        counter=$((counter + 1))
    done
}

# Check if file is video
is_video_file() {
    local ext="${1##*.}"
    ext="${ext,,}"
    [[ " $VIDEO_EXTENSIONS " == *" $ext "* ]]
}

# Extract all relevant EXIF date/subsec tags in a SINGLE exiftool invocation.
#
# Rationale: exiftool is a Perl script with significant startup cost (~0.3 s).
# Issuing 8 separate calls per file (one per tag) was the dominant bottleneck;
# batching them into one call cuts EXIF analysis time by roughly 8x.
#
# The function sets the following global variables (read by analyze_exif_dates):
#   EXIF_DATETIME_ORIGINAL, EXIF_SUBSEC_ORIG,
#   EXIF_CREATE_DATE,       EXIF_SUBSEC_DIG,    EXIF_SUBSEC_TIME,
#   EXIF_MEDIA_CREATE,      EXIF_TRACK_CREATE,  EXIF_MODIFY_DATE
#
# Output format from exiftool -T is tab-separated, with '-' as the missing-value
# marker. The order of fields in the output matches the order of -TAG arguments
# on the command line, so positional parsing via `read` is safe.
#
# The fallback hierarchy that consumes these values (DateTimeOriginal →
# CreateDate → MediaCreateDate → TrackCreateDate → ModifyDate → filename →
# XMP → directory path → FileModifyDate) is implemented in process_exif_data.
# Arguments shared by single-file and batch reads.
# -T  : tab-separated single-line output, '-' for missing tags
# -d  : format applied to date tags only (SubSec tags are unaffected)
# Video (QuickTime) dates are read as stored and converted by
# adjust_video_times: UTC -> local time unless the file shows that the device
# wrote local time (see there).
EXIF_READ_ARGS=(-T -d "%Y:%m:%d %H:%M:%S")
# Error/Warning come last: ExifTool's own report about a broken file.
# FileModifyDate/Make: evidence for the video time zone (adjust_video_times).
EXIF_DATE_TAGS=(-DateTimeOriginal -SubSecTimeOriginal
    -CreateDate -SubSecTimeDigitized -SubSecTime
    -MediaCreateDate -TrackCreateDate -ModifyDate
    -Error -Warning -MIMEType -FileModifyDate -Make)

# Camera makers whose videos store LOCAL time in QuickTime dates (phones
# store UTC as the QuickTime spec says). Case-insensitive ERE on Make.
LOCAL_TIME_MAKERS_RE='nikon|canon|sony|panasonic|olympus|om digital|fujifilm|pentax|ricoh|casio|kodak|leica|sigma|minolta'

# epoch_of "YYYY:MM:DD HH:MM:SS" [utc] -> seconds since 1970 (REPLY), "" if invalid
epoch_of() {
    local v="$1"
    REPLY=$(date -d "${v:0:4}-${v:5:2}-${v:8:2} ${v:11:8}${2:+ UTC}" +%s 2>/dev/null)
}

# adjust_video_times FILE — for videos, turn the QuickTime dates in the EXIF_*
# globals into local time. QuickTime stores UTC by the spec (phones do), but
# many cameras store local time. The stored value is kept as local time when:
#   - Make is a camera maker known to store local time, or
#   - the file's own modification time (kept from the original) matches the
#     stored value read as local time, and not the value read as UTC.
# Otherwise it is converted from UTC. Sets VIDEO_TIME_ZONE to UTC/local/"".
adjust_video_times() {
    VIDEO_TIME_ZONE=""
    is_video_file "$1" || return 0
    local raw="${EXIF_CREATE_DATE:-${EXIF_MEDIA_CREATE:-$EXIF_TRACK_CREATE}}"
    [[ "$raw" =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2} ]] || return 0
    [[ "$raw" == 0000* ]] && return 0

    VIDEO_TIME_ZONE="UTC"
    # A file name with the recording time (VID_YYYYMMDD_HHMMSS, given by the
    # phone in local time) that matches the stored value converted from UTC is
    # the strongest evidence: UTC, whatever the file's modification time says
    # (phone backups can carry a modification time shifted by an hour).
    local name="${1##*/}" name_utc=0
    if [[ "$name" =~ (^|[^0-9])((19|20)[0-9]{2})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})([^0-9]|$) ]]; then
        local n ru rl
        epoch_of "${BASH_REMATCH[2]}:${BASH_REMATCH[4]}:${BASH_REMATCH[5]} ${BASH_REMATCH[6]}:${BASH_REMATCH[7]}:${BASH_REMATCH[8]}"; n="$REPLY"
        epoch_of "$raw" utc; ru="$REPLY"
        epoch_of "$raw"; rl="$REPLY"
        if [ -n "$n" ] && [ -n "$ru" ] && [ -n "$rl" ]; then
            local du=$(( n - ru )) dl=$(( n - rl ))
            du=${du#-}; dl=${dl#-}
            [ "$du" -le 600 ] && [ "$dl" -gt 600 ] && name_utc=1
        fi
    fi
    if [ "$name_utc" = 1 ]; then
        :
    elif [ -n "$EXIF_MAKE" ] && [[ "${EXIF_MAKE,,}" =~ $LOCAL_TIME_MAKERS_RE ]]; then
        VIDEO_TIME_ZONE="local"
    elif [[ "$EXIF_FILE_MODIFY" =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2} ]]; then
        local m rl ru dl du
        epoch_of "$EXIF_FILE_MODIFY"; m="$REPLY"
        epoch_of "$raw"; rl="$REPLY"
        epoch_of "$raw" utc; ru="$REPLY"
        if [ -n "$m" ] && [ -n "$rl" ] && [ -n "$ru" ]; then
            dl=$(( m - rl )); dl=${dl#-}
            du=$(( m - ru )); du=${du#-}
            if [ "$dl" -le 600 ] && [ "$du" -gt 600 ]; then VIDEO_TIME_ZONE="local"; fi
        fi
    fi
    [ "$VIDEO_TIME_ZONE" = "UTC" ] || return 0

    local var v
    for var in EXIF_CREATE_DATE EXIF_MEDIA_CREATE EXIF_TRACK_CREATE EXIF_MODIFY_DATE; do
        v="${!var}"
        [[ "$v" =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2} ]] || continue
        [[ "$v" == 0000* ]] && continue
        v=$(date -d "${v:0:4}-${v:5:2}-${v:8:2} ${v:11:8} UTC" +"%Y:%m:%d %H:%M:%S" 2>/dev/null) || continue
        [ -n "$v" ] && printf -v "$var" '%s' "$v"
    done
}

# Parse one tab-separated line of EXIF_DATE_TAGS into EXIF_* globals.
# EXIF_ROW_FOUND=no when ExifTool returned nothing for the file (unreadable).
set_exif_from_line() {
    EXIF_ROW_FOUND="yes"
    [ -z "$1" ] && EXIF_ROW_FOUND="no"
    IFS=$'\t' read -r \
        EXIF_DATETIME_ORIGINAL EXIF_SUBSEC_ORIG \
        EXIF_CREATE_DATE EXIF_SUBSEC_DIG EXIF_SUBSEC_TIME \
        EXIF_MEDIA_CREATE EXIF_TRACK_CREATE EXIF_MODIFY_DATE \
        EXIF_ERROR EXIF_WARNING EXIF_MIME EXIF_FILE_MODIFY EXIF_MAKE \
        <<< "$1"
    [ "$EXIF_ERROR"   = "-" ] && EXIF_ERROR=""
    [ "$EXIF_WARNING" = "-" ] && EXIF_WARNING=""
    [ "$EXIF_MIME"    = "-" ] && EXIF_MIME=""
    [ "$EXIF_FILE_MODIFY" = "-" ] && EXIF_FILE_MODIFY=""
    [ "$EXIF_MAKE"    = "-" ] && EXIF_MAKE=""

    # Normalize exiftool's missing-value marker '-' to empty string so that
    # downstream `[ -n "$x" ]` checks behave correctly.
    [ "$EXIF_DATETIME_ORIGINAL" = "-" ] && EXIF_DATETIME_ORIGINAL=""
    [ "$EXIF_SUBSEC_ORIG"       = "-" ] && EXIF_SUBSEC_ORIG=""
    [ "$EXIF_CREATE_DATE"       = "-" ] && EXIF_CREATE_DATE=""
    [ "$EXIF_SUBSEC_DIG"        = "-" ] && EXIF_SUBSEC_DIG=""
    [ "$EXIF_SUBSEC_TIME"       = "-" ] && EXIF_SUBSEC_TIME=""
    [ "$EXIF_MEDIA_CREATE"      = "-" ] && EXIF_MEDIA_CREATE=""
    [ "$EXIF_TRACK_CREATE"      = "-" ] && EXIF_TRACK_CREATE=""
    [ "$EXIF_MODIFY_DATE"       = "-" ] && EXIF_MODIFY_DATE=""
    return 0
}

# Single-file mode (--exif-read=single): one exiftool process per file.
extract_exif_dates() {
    local exif_line
    exif_line=$("$EXIFTOOL" "${EXIF_READ_ARGS[@]}" "${EXIF_DATE_TAGS[@]}" "$1" 2>/dev/null)
    set_exif_from_line "$exif_line"
}

# detect_damage FILE — uses the EXIF_* globals of FILE. Returns 0 and sets
# DAMAGE_REASON when the file must not go into the collection.
detect_damage() {
    local file="$1"
    DAMAGE_REASON=""
    if [ ! -r "$file" ]; then
        DAMAGE_REASON="Unreadable (no read access or I/O error)"
    elif [ ! -s "$file" ]; then
        DAMAGE_REASON="Empty file (0 bytes)"
    elif [ "$EXIF_ROW_FOUND" != "yes" ]; then
        DAMAGE_REASON="ExifTool could not read the file"
    elif [ -n "$EXIF_ERROR" ]; then
        DAMAGE_REASON="ExifTool error: $EXIF_ERROR"
    elif [ -n "$EXIF_WARNING" ] && [[ "${EXIF_WARNING,,}" =~ $DAMAGE_WARNING_RE ]] \
         && ! is_benign_warning "$EXIF_WARNING"; then
        DAMAGE_REASON="ExifTool warning: $EXIF_WARNING"
    elif [ -n "$EXIF_MIME" ] && [[ "$EXIF_MIME" != image/* && "$EXIF_MIME" != video/* ]]; then
        # e.g. a broken ".jpg" whose bytes look like MP3 or text
        DAMAGE_REASON="Not a photo or video (content detected as $EXIF_MIME)"
    fi
    DAMAGE_REASON="${DAMAGE_REASON//$SEP/ }"
    [ -n "$DAMAGE_REASON" ]
}

# Path as passed to exiftool in an argfile: relative paths get a "./" prefix
# so a name starting with '-' or '#' is never read as an option/comment.
# Repeated slashes are collapsed so lookups match exiftool's Directory value.
# Result in REPLY (no subshell).
exif_key() {
    local p="$1"
    case "$p" in /*|./*|../*) ;; *) p="./$p" ;; esac
    while [[ "$p" == *//* ]]; do p="${p//\/\//\/}"; done
    REPLY="$p"
}

# analyze_chunk LIST OUT OUTPUT_DIR USE_FALLBACK MIN_YEAR REJECTED_LOG LOG_SUBDIR SHOW_PROGRESS
# Analyzes the files in LIST and writes result lines to OUT (same order).
# --exif-read=batch (default): ONE exiftool process reads all files of the
# chunk, which removes the per-file Perl startup cost (~0.1-0.3 s per file).
analyze_chunk() {
    local list="$1" out="$2" output_dir="$3" use_fallback="$4" min_year="$5"
    local rejected_log="$6" log_subdir="$7" show_progress="$8"
    local total
    total=$(wc -l < "$list")
    : > "$out"
    [ "$total" -eq 0 ] && return 0

    local -A exif_map=()
    local line
    if [ "$EXIF_READ_MODE" = "batch" ]; then
        local args tsv dir rest name
        args=$(mktemp); tsv=$(mktemp)
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            exif_key "$line"; printf '%s\n' "$REPLY"
        done < "$list" > "$args"
        "$EXIFTOOL" "${EXIF_READ_ARGS[@]}" -Directory -FileName "${EXIF_DATE_TAGS[@]}" -@ "$args" > "$tsv" 2>/dev/null
        while IFS= read -r line; do
            dir="${line%%$'\t'*}"; rest="${line#*$'\t'}"
            name="${rest%%$'\t'*}"; rest="${rest#*$'\t'}"
            if [ "$dir" = "/" ]; then exif_key "/$name"; else exif_key "$dir/$name"; fi
            exif_map["$REPLY"]="$rest"
        done < "$tsv"
        rm -f "$args" "$tsv"
    fi

    local current=0 last_percent=-1 percent file
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        current=$((current + 1))
        if [ "$show_progress" = "yes" ]; then
            percent=$((current * 100 / total))
            # Show progress only when percentage changes
            if [ "$percent" -ne "$last_percent" ]; then
                printf "\rProcessing: %d/%d (%d%%)" "$current" "$total" "$percent"
                last_percent="$percent"
            fi
        fi

        if [ "$EXIF_READ_MODE" = "batch" ]; then
            exif_key "$file"
            set_exif_from_line "${exif_map[$REPLY]-}"
        else
            extract_exif_dates "$file"
        fi

        # Damaged / unreadable files are held back (left in the source)
        if [ "$CHECK_DAMAGED" = "yes" ] && detect_damage "$file"; then
            echo "$file${SEP}$DAMAGE_REASON${SEP}DAMAGED${SEP}${SEP}" >> "$out"
            echo "DAMAGED: $file : $DAMAGE_REASON" >> "$log_subdir/log_damaged_files.log"
            continue
        fi

        adjust_video_times "$file"
        process_exif_data "$file" "$EXIF_DATETIME_ORIGINAL" "$EXIF_SUBSEC_ORIG" \
            "$EXIF_CREATE_DATE" "$EXIF_SUBSEC_DIG" "$EXIF_SUBSEC_TIME" \
            "$EXIF_MEDIA_CREATE" "$EXIF_TRACK_CREATE" "$EXIF_MODIFY_DATE" \
            "$output_dir" "$out" "$use_fallback" "$min_year" "$rejected_log" "$log_subdir"
    done < "$list"
}

# Generate proposed new path for file
generate_new_path() {
    local file="$1"
    local date="$2"
    local output_dir="$3"
    
    if [ -z "$date" ]; then
        echo "[NO DATE - cannot generate path]"
        return
    fi
    
    # Remove trailing slash from output_dir
    output_dir="${output_dir%/}"
    
    # Parse date: 2006-12-25 11:30:31 or 2006-12-25 11:30:31.123
    # (pure bash parameter expansion — no subprocesses per file)
    local date_part="${date%% *}"
    local time_part="${date#* }"
    time_part="${time_part%% *}"
    local year="${date_part%%-*}"
    local month="${date_part#*-}"; month="${month%%-*}"
    local day="${date_part##*-}"
    
    # Check if there are milliseconds (format: HH:MM:SS.sss)
    local time="${time_part%%.*}"; time="${time//:/}"
    local subsec=""
    [[ "$time_part" == *.* ]] && subsec="${time_part#*.}"
    
    # Determine prefix (IMG or VID)
    local prefix="IMG"
    if is_video_file "$file"; then
        prefix="VID"
    fi
    
    # Get extension, always lower case (IMG_x.JPG and IMG_x.jpg are one name,
    # so the same photo is never stored twice with differently cased extensions)
    local ext="${file##*.}"
    ext="${ext,,}"
    
    # Optional source tag (e.g. "Screenshot", "Signal", "WA")
    local tag=""
    if [ "$KEEP_SOURCE_TAG" = "yes" ]; then
        tag=$(extract_source_tag "$file")
    fi
    
    # Generate new name: PREFIX_YYYYMMDD_HHMMSS[_sss][_Tag].ext
    local new_filename
    local tag_suffix=""
    [ -n "$tag" ] && tag_suffix="_${tag}"
    if [ -n "$subsec" ]; then
        local subsec_padded="$subsec"
        while [ "${#subsec_padded}" -lt 3 ]; do subsec_padded+="0"; done
        new_filename="${prefix}_${year}${month}${day}_${time}_${subsec_padded}${tag_suffix}.${ext}"
    else
        new_filename="${prefix}_${year}${month}${day}_${time}${tag_suffix}.${ext}"
    fi
    
    # Generate full path: output_dir/YYYY/MM/DD/filename
    local new_path="${output_dir}/${year}/${month}/${day}/${new_filename}"
    
    echo "$new_path"
}

# Process files in source directory
scan_files() {
    local src_dir="$1"
    local output_dir="$2"
    local limit="$3"
    local task="$4"
    
    echo "======================================"
    echo "Processing files"
    echo "======================================"
    echo "Script location:   $SCRIPT_DIR"
    echo "ExifTool path:     $EXIFTOOL"
    echo "Log directory:     $LOG_DIR"
    echo "Source directory:  $src_dir"
    echo "Target directory:  $output_dir"
    if [ -n "$limit" ]; then
        echo "File limit:        $limit"
    fi
    if [ -n "$task" ]; then
        echo "Mode:              $task"
    else
        echo "Mode:              dry-run (analysis only)"
    fi
    if [ ${#IGNORE_FILE_PATTERNS[@]} -gt 0 ]; then
        echo "Ignore patterns:   $(IFS=', '; echo "${IGNORE_FILE_PATTERNS[*]}")"
    fi
    if [ "$KEEP_SOURCE_TAG" = "yes" ]; then
        echo "Keep source tag:   yes (source label appended to filename)"
    fi
    echo "Parallel jobs:     $JOBS${JOBS_LABEL}"
    echo "EXIF read mode:    $EXIF_READ_MODE"
    echo "Damaged files:     $([ "$CHECK_DAMAGED" = "yes" ] && echo "held back (log_damaged_files.log)" || echo "processed (--allow-damaged)")"
    echo ""
    echo "Documentation: See README.md and DETAILS.md in script directory for more information"
    echo ""
    
    # Prepare find arguments (exclusions + extensions)
    build_find_args

    # Find all files
    echo "Searching for files..."
    local temp_found=$(mktemp)
    local temp_file=$(mktemp)
    local temp_file_limited=$(mktemp)
    find "$src_dir" "${FIND_PRUNE_ARGS[@]}" -o -type f ! -name "${STAGING_PREFIX}*" "${FIND_EXT_ARGS[@]}" -print > "$temp_found"

    # Drop files matching ignore patterns BEFORE applying --limit, so that
    # --limit=N really analyzes N files.
    local ignored_log="$LOG_SUBDIR/log_ignored_files.log"
    rm -f "$ignored_log"
    local ignored_count=0
    local f
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        if should_ignore_file "$f"; then
            echo "IGNORED: $f" >> "$ignored_log"
            ignored_count=$((ignored_count + 1))
        else
            printf '%s\n' "$f"
        fi
    done < "$temp_found" > "$temp_file"
    rm -f "$temp_found"

    # Count all files
    local total_found=$(wc -l < "$temp_file")
    echo "Files found: $((total_found + ignored_count))"
    if [ "$ignored_count" -gt 0 ]; then
        echo "Ignored:           $ignored_count files (pattern match, details in $ignored_log)"
    fi
    
    # Apply limit if set
    local file_count
    if [ -n "$limit" ] && [ "$limit" -gt 0 ] && [ "$total_found" -gt "$limit" ]; then
        head -n "$limit" "$temp_file" > "$temp_file_limited"
        file_count="$limit"
        echo "Limited to:        $limit files"
    else
        cp "$temp_file" "$temp_file_limited"
        file_count="$total_found"
    fi
    
    # Analyze EXIF for selected files
    local temp_exif=$(mktemp)
    local use_fallback="yes"
    [ "$5" = "no-fallback" ] && use_fallback="no"
    local min_year="${6:-1990}"
    analyze_exif_dates "$temp_file_limited" "$temp_exif" "$output_dir" "$use_fallback" "$min_year" "$LOG_SUBDIR"
    
    # Process files (if task is set)
    if [ -n "$task" ] && [ "$task" != "dry-run" ]; then
        local files_to_process=$(grep -c "${SEP}OK${SEP}" "$temp_exif")
        echo ""
        if [ "$file_count" -gt 0 ]; then
            echo "Files to process: $files_to_process of $file_count analyzed ($(awk "BEGIN {printf \"%.1f\", $files_to_process * 100 / $file_count}")%)"
        else
            echo "Files to process: 0 (no files found)"
        fi
        process_files "$temp_exif" "$task" "$LOG_SUBDIR"
    else
        process_files "$temp_exif" plan "$LOG_SUBDIR"
    fi
    
    # Statistics
    display_statistics "$temp_file_limited" "$file_count" "$temp_exif" "$total_found"
    
    # Cleanup
    rm -f "$temp_file" "$temp_file_limited" "$temp_exif"
}

# Analyzes EXIF dates for all files.
# With --jobs=N > 1 the list is split into N contiguous chunks analyzed in
# parallel; results are concatenated in the original order, so the output is
# identical to a sequential run. Analysis only reads files, so it is safe to
# parallelize.
analyze_exif_dates() {
    local file_list="$1"
    local output_file="$2"
    local output_dir="$3"
    local use_fallback="$4"
    local min_year="${5:-1990}"
    local log_subdir="${6:-.}"
    local total
    total=$(wc -l < "$file_list")

    local jobs="$JOBS"
    [ "$total" -lt "$jobs" ] && jobs="$total"
    [ "$jobs" -lt 1 ] && jobs=1

    echo ""
    echo "Analyzing EXIF data (read mode: $EXIF_READ_MODE, jobs: $jobs)..."

    : > "$output_file"

    # File with rejected dates
    local rejected_log="$log_subdir/log_rejected_dates.log"
    rm -f "$rejected_log"

    if [ "$jobs" -eq 1 ]; then
        analyze_chunk "$file_list" "$output_file" "$output_dir" "$use_fallback" \
            "$min_year" "$rejected_log" "$log_subdir" yes
    else
        local work
        work=$(mktemp -d)
        awk -v n="$jobs" -v total="$total" -v dir="$work" \
            '{ print > sprintf("%s/chunk_%03d", dir, int((NR - 1) * n / total)) }' "$file_list"
        local pids=() c
        for c in "$work"/chunk_*; do
            analyze_chunk "$c" "$c.out" "$output_dir" "$use_fallback" \
                "$min_year" "$rejected_log" "$log_subdir" no &
            pids+=($!)
        done
        wait_with_progress "$total" "$work" 'chunk_*.out' "${pids[@]}"
        cat "$work"/chunk_*.out > "$output_file"
        rm -rf "$work"
    fi

    # Damaged files
    local damaged_count
    damaged_count=$(grep -cF "${SEP}DAMAGED${SEP}" "$output_file")
    if [ "$damaged_count" -gt 0 ]; then
        echo ""
        echo "Warning: $damaged_count damaged/unreadable files will NOT be copied or moved (details in $log_subdir/log_damaged_files.log)"
    fi

    # Show information about rejected dates
    if [ -f "$rejected_log" ]; then
        local rejected_count
        rejected_count=$(grep -vc '^WARNING:' "$rejected_log")
        if [ "$rejected_count" -gt 0 ]; then
            echo ""
            echo "Warning: $rejected_count files without any date (details in $rejected_log)"
        fi
    fi

    echo ""
}

# Parse date from filename (e.g., IMG_20130410_094342.jpg → 2013-04-10 09:43:42)
#
# Supported patterns (in order of precedence):
#  1. FB_IMG_/FB_VID_ unix timestamp — Facebook shared media (`FB_IMG_1697376732123.jpg`)
#  2. YYYYMMDD_HHMMSS  — Android/Samsung (IMG_, VID_, PXL_, MVIMG_, PANO_, etc.)
#  3. YYYYMMDD.HHMMSS  — dot-separated time (`IMG_20231015.143022.jpg`)
#  4. YYYYMMDD-HHMMSS  — Android screenshots (Screenshot_YYYYMMDD-HHMMSS)
#  5. YYYY-MM-DD_HH-MM-SS — some export tools
#  6. YYYY-MM-DD-HH-MM-SS — DYTCamera and other apps (e.g., 2024-11-21-19-21-29)
#  7. YYYY-MM-DD-HHMMSS   — Signal messenger
#  8. YYYYMMDD (date only) — WhatsApp (IMG-YYYYMMDD-WAxxxx), day-resolution fallback
#
parse_date_from_filename() {
    local filename="$1"
    local basename="${filename##*/}"
    
    local year month day hour min sec
    
    # Pattern 1: FB_IMG_/FB_VID_ unix timestamp (10 or 13 digits)
    # Covers: FB_IMG_1697376732123.jpg, FB_VID_1697376732.mp4
    if [[ "$basename" =~ FB_(IMG|VID)_([0-9]{10,13}) ]]; then
        local ts="${BASH_REMATCH[2]}"
        local seconds="${ts:0:10}"
        local millis="000"
        if [ "${#ts}" -eq 13 ]; then
            millis="${ts:10:3}"
        fi
        local parsed_date
        parsed_date=$(date -d "@$seconds" "+%Y-%m-%d %H:%M:%S" 2>/dev/null)
        if [ -n "$parsed_date" ]; then
            if [ "$millis" != "000" ]; then
                echo "${parsed_date}.${millis}"
            else
                echo "$parsed_date"
            fi
            return 0
        fi
    fi

    # Pattern 2: ...YYYYMMDD_HHMMSS... (underscore separator)
    # Covers: IMG_, VID_, PXL_, MVIMG_, PANO_, Screenshot_, bare YYYYMMDD_HHMMSS, etc.
    if [[ "$basename" =~ ([0-9]{8})_([0-9]{6}) ]]; then
        local date_part="${BASH_REMATCH[1]}"
        local time_part="${BASH_REMATCH[2]}"
        year="${date_part:0:4}"; month="${date_part:4:2}"; day="${date_part:6:2}"
        hour="${time_part:0:2}"; min="${time_part:2:2}"; sec="${time_part:4:2}"
        echo "${year}-${month}-${day} ${hour}:${min}:${sec}"
        return 0
    fi

    # Pattern 3: ...YYYYMMDD.HHMMSS... (dot separator)
    # Covers: IMG_20231015.143022.jpg
    if [[ "$basename" =~ ([0-9]{8})\.([0-9]{6}) ]]; then
        local date_part="${BASH_REMATCH[1]}"
        local time_part="${BASH_REMATCH[2]}"
        year="${date_part:0:4}"; month="${date_part:4:2}"; day="${date_part:6:2}"
        hour="${time_part:0:2}"; min="${time_part:2:2}"; sec="${time_part:4:2}"
        echo "${year}-${month}-${day} ${hour}:${min}:${sec}"
        return 0
    fi
    
    # Pattern 4: ...YYYYMMDD-HHMMSS... (dash separator)
    # Covers: Screenshot_YYYYMMDD-HHMMSS (Android), some cameras
    if [[ "$basename" =~ ([0-9]{8})-([0-9]{6}) ]]; then
        local date_part="${BASH_REMATCH[1]}"
        local time_part="${BASH_REMATCH[2]}"
        year="${date_part:0:4}"; month="${date_part:4:2}"; day="${date_part:6:2}"
        hour="${time_part:0:2}"; min="${time_part:2:2}"; sec="${time_part:4:2}"
        echo "${year}-${month}-${day} ${hour}:${min}:${sec}"
        return 0
    fi
    
    # Pattern 5: YYYY-MM-DD_HH-MM-SS (dashes in both date and time parts)
    # Covers: photo_2023-10-15_14-30-22.jpg
    if [[ "$basename" =~ ([0-9]{4})-([0-9]{2})-([0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2}) ]]; then
        echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
        return 0
    fi
    
    # Pattern 6: YYYY-MM-DD-HH-MM-SS (dashes everywhere, DYTCamera format)
    # Covers: 2024-11-21-19-21-29, 2025-07-04-19-01-50-b09d0, etc.
    if [[ "$basename" =~ ([0-9]{4})-([0-9]{2})-([0-9]{2})-([0-9]{2})-([0-9]{2})-([0-9]{2}) ]]; then
        echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
        return 0
    fi
    
    # Pattern 7: YYYY-MM-DD-HHMMSS (Signal: signal-2023-10-15-143022001.jpg)
    if [[ "$basename" =~ ([0-9]{4})-([0-9]{2})-([0-9]{2})-([0-9]{6}) ]]; then
        local time_part="${BASH_REMATCH[4]}"
        hour="${time_part:0:2}"; min="${time_part:2:2}"; sec="${time_part:4:2}"
        echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${hour}:${min}:${sec}"
        return 0
    fi
    
    # Pattern 8: YYYYMMDD date-only (WhatsApp: IMG-20231015-WA0001.jpg)
    # Time is set to 00:00:00 — only day-level precision.
    #
    # IMPORTANT: the 8-digit sequence MUST be bounded by non-digits (start of
    # string / end of string / any non-digit character). Without this anchor,
    # a filename like "IMG_20231015143022.jpg" (14 contiguous digits, no
    # separators) would incorrectly match its first 8 digits and lose the time
    # part. Anchoring forces such concatenated strings to fall through, which
    # is correct: we have no reliable way to know where the date ends and the
    # time begins in an unseparated digit run.
    if [[ "$basename" =~ (^|[^0-9])([0-9]{8})($|[^0-9]) ]]; then
        local date_part="${BASH_REMATCH[2]}"
        year="${date_part:0:4}"; month="${date_part:4:2}"; day="${date_part:6:2}"
        # Basic sanity: month 01-12, day 01-31
        if [[ "$month" =~ ^(0[1-9]|1[0-2])$ ]] && [[ "$day" =~ ^(0[1-9]|[12][0-9]|3[01])$ ]]; then
            echo "${year}-${month}-${day} 00:00:00"
            return 0
        fi
    fi
    
    return 1
}

# Write date to EXIF tags (makes future processing more reliable)
write_exif_date() {
    local file="$1"
    local date="$2"
    local source="$3"
    local exif_log="${4:-./log_exif_updates.log}"
    local label="${5:-$file}"   # path shown in the log (file may be a staged temp copy)

    # Convert date format: 2013-04-10 09:43:42 → 2013:04:10 09:43:42
    local exif_date="$date"
    if [[ "$date" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})(.*)$ ]]; then
        exif_date="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}:${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    fi

    # Write DateTimeOriginal and CreateDate tags
    # Use the auto-detected $EXIFTOOL path so the script works from any cwd.
    # -P keeps the file modification time unchanged.
    local ok="no"
    if exif_server_run -P -overwrite_original "-DateTimeOriginal=$exif_date" "-CreateDate=$exif_date" "$file"; then
        [[ "$EXIF_SRV_OUT" == *"1 image files updated"* ]] && ok="yes"
    elif "$EXIFTOOL" -P -DateTimeOriginal="$exif_date" -CreateDate="$exif_date" -overwrite_original "$file" >/dev/null 2>&1; then
        ok="yes"
    fi
    if [ "$ok" = "yes" ]; then
        echo "[SUCCESS] $label : Added DateTimeOriginal=$exif_date (parsed from $source)" >> "$exif_log"
        return 0
    else
        echo "[FAILED] $label : Could not write DateTimeOriginal=$exif_date" >> "$exif_log"
        return 1
    fi
}

# Validate date - check if correct and not suspiciously old
validate_date() {
    local date="$1"
    local min_year="${2:-1990}"  # Default 1990

    # Check if date exists
    [ -z "$date" ] && return 1

    # Check date format (YYYY-MM-DD HH:MM:SS)
    if ! [[ "$date" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})[[:space:]]([0-9]{2}):([0-9]{2}):([0-9]{2}) ]]; then
        return 1
    fi

    # 10# forces base 10 (otherwise "08"/"09" would be read as invalid octal)
    local year=$((10#${BASH_REMATCH[1]}))
    local month=$((10#${BASH_REMATCH[2]}))
    local day=$((10#${BASH_REMATCH[3]}))
    local hour=$((10#${BASH_REMATCH[4]}))
    local minute=$((10#${BASH_REMATCH[5]}))
    local second=$((10#${BASH_REMATCH[6]}))

    # Reject dates before minimum year (e.g. 1990, 2000)
    # Common wrong dates: 1970-01-01, 1980-01-01 (camera reset)
    if [ "$year" -lt "$min_year" ]; then
        return 1
    fi

    # Reject impossible calendar values (e.g. 2023:00:00 from some cameras,
    # or 20231399 parsed from a filename) — they would create 2023/13/99/
    if [ "$month" -lt 1 ] || [ "$month" -gt 12 ] || [ "$day" -lt 1 ] || \
       [ "$hour" -gt 23 ] || [ "$minute" -gt 59 ] || [ "$second" -gt 60 ]; then
        return 1
    fi
    local days_in_month=(0 31 28 31 30 31 30 31 31 30 31 30 31)
    local max_day="${days_in_month[$month]}"
    if [ "$month" -eq 2 ] && { [ $((year % 4)) -eq 0 ] && { [ $((year % 100)) -ne 0 ] || [ $((year % 400)) -eq 0 ]; }; }; then
        max_day=29
    fi
    if [ "$day" -gt "$max_day" ]; then
        return 1
    fi

    # Reject dates in the future (1 day of tolerance for clock/timezone skew).
    # Plain string comparison works because the format is fixed-width.
    if [[ "${date:0:19}" > "$MAX_VALID_DATE" ]]; then
        return 1
    fi

    return 0
}

# exif_to_iso VAR_NAME — "2012:02:04 19:20:30" → "2012-02-04 19:20:30" in place
exif_to_iso() {
    local -n _d="$1"
    if [[ "$_d" =~ ^([0-9]{4}):([0-9]{2}):([0-9]{2})(.*)$ ]]; then
        _d="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    fi
}

# Helper function for processing EXIF data of single file
process_exif_data() {
    local full_path="$1"
    local datetime_original="$2"
    local subsec_orig="$3"
    local create_date="$4"
    local subsec_dig="$5"
    local subsec_time="$6"
    local media_create="$7"
    local track_create="$8"
    local modify_date="$9"
    local output_dir="${10}"
    local output_file="${11}"
    local use_fallback="${12}"
    local min_year="${13:-1990}"
    local rejected_log="${14}"
    local log_subdir="${15:-.}"
    
    # Normalize dates from EXIF format (2012:02:04 19:20:30) to ISO (2012-02-04 19:20:30)
    exif_to_iso datetime_original
    exif_to_iso create_date
    exif_to_iso media_create
    exif_to_iso track_create
    exif_to_iso modify_date
    
    # Select best date (fallback hierarchy) with validation
    local date=""
    local date_source=""
    local subsec_val=""
    local rejected_reason=""
    
    if validate_date "$datetime_original" "$min_year"; then
        date="$datetime_original"
        subsec_val="$subsec_orig"
        date_source="DateTimeOriginal"
    elif [ -n "$datetime_original" ]; then
        rejected_reason="DateTimeOriginal rejected: $datetime_original (failed validation, min_year=$min_year)"
    fi
    
    if [ -z "$date" ] && validate_date "$create_date" "$min_year"; then
        date="$create_date"
        subsec_val="$subsec_dig"
        [ -z "$subsec_val" ] && subsec_val="$subsec_time"
        date_source="CreateDate"
    elif [ -z "$date" ] && [ -n "$create_date" ]; then
        [ -z "$rejected_reason" ] && rejected_reason="CreateDate rejected: $create_date (failed validation, min_year=$min_year)"
    fi
    
    if [ -z "$date" ] && validate_date "$media_create" "$min_year"; then
        date="$media_create"
        date_source="MediaCreateDate"
    elif [ -z "$date" ] && [ -n "$media_create" ]; then
        [ -z "$rejected_reason" ] && rejected_reason="MediaCreateDate rejected: $media_create (failed validation, min_year=$min_year)"
    fi
    
    if [ -z "$date" ] && validate_date "$track_create" "$min_year"; then
        date="$track_create"
        date_source="TrackCreateDate"
    elif [ -z "$date" ] && [ -n "$track_create" ]; then
        [ -z "$rejected_reason" ] && rejected_reason="TrackCreateDate rejected: $track_create (failed validation, min_year=$min_year)"
    fi
    
    if [ -z "$date" ] && validate_date "$modify_date" "$min_year"; then
        date="$modify_date"
        subsec_val="$subsec_time"
        date_source="ModifyDate"
    elif [ -z "$date" ] && [ -n "$modify_date" ]; then
        [ -z "$rejected_reason" ] && rejected_reason="ModifyDate rejected: $modify_date (failed validation, min_year=$min_year)"
    fi
    
    # Try to parse date from filename (before FileModifyDate fallback)
    if [ -z "$date" ]; then
        local parsed_date=$(parse_date_from_filename "$full_path")
        if [ -n "$parsed_date" ] && validate_date "$parsed_date" "$min_year"; then
            date="$parsed_date"
            date_source="Filename"
            # The parsed date is written to EXIF later by process_files, into
            # the DESTINATION copy only — never into the source file and never
            # in dry-run mode.
        fi
    fi
    
    # Try XMP sidecar file (Adobe/Lightroom/Darktable metadata)
    # XMP file has same name as photo but .xmp extension
    if [ -z "$date" ]; then
        local xmp_file="${full_path%.*}.xmp"
        [ ! -f "$xmp_file" ] && xmp_file="${full_path%.*}.XMP"
        if [ -f "$xmp_file" ]; then
            local xmp_date
            xmp_date=$(grep -o 'xmp:CreateDate="[^"]*"' "$xmp_file" 2>/dev/null | head -1 | cut -d'"' -f2)
            [ -z "$xmp_date" ] && xmp_date=$(grep -o 'xmp:MetadataDate="[^"]*"' "$xmp_file" 2>/dev/null | head -1 | cut -d'"' -f2)
            [ -z "$xmp_date" ] && xmp_date=$(grep -o 'photoshop:DateCreated>[^<]*' "$xmp_file" 2>/dev/null | head -1 | cut -d'>' -f2)
            # XMP date format: 2023-10-15T14:30:22 → normalize to 2023-10-15 14:30:22
            xmp_date=$(echo "$xmp_date" | sed 's/T/ /' | cut -c1-19)
            if [ -n "$xmp_date" ] && validate_date "$xmp_date" "$min_year"; then
                date="$xmp_date"
                date_source="XMP"
            fi
        fi
    fi
    
    # Try directory-based date (last resort before FileModifyDate)
    # If path contains YYYY/MM/DD structure, extract it
    if [ -z "$date" ]; then
        local dir_date
        dir_date=$(echo "$full_path" | grep -o '[0-9]\{4\}/[0-9]\{2\}/[0-9]\{2\}' | tail -1)
        if [ -n "$dir_date" ]; then
            dir_date=$(echo "$dir_date" | tr '/' '-')
            dir_date="$dir_date 00:00:00"
            if validate_date "$dir_date" "$min_year"; then
                date="$dir_date"
                date_source="DirectoryPath"
            fi
        fi
    fi
    
    # Fallback to system date (only if enabled)
    # WARNING: FileModifyDate can be unreliable (changes with copy/move operations)
    if [ -z "$date" ] && [ "$use_fallback" = "yes" ]; then
        local file_date=$(stat -c "%y" "$full_path" 2>/dev/null | cut -d'.' -f1)
        if [ -n "$file_date" ]; then
            # Validate FileModifyDate too (warn if suspiciously recent)
            if validate_date "$file_date" "$min_year"; then
                date="$file_date"
                date_source="FileModifyDate"
                
                # Warn if FileModifyDate is very recent (within last 30 days)
                local current_epoch=$(date +%s)
                local file_epoch=$(date -d "$file_date" +%s 2>/dev/null)
                local days_diff=$(( (current_epoch - file_epoch) / 86400 ))
                
                if [ "$days_diff" -lt 30 ]; then
                    [ -n "$rejected_log" ] && echo "WARNING: $full_path : Using recent FileModifyDate=$file_date (${days_diff}d old) - may be incorrect if file was recently copied/modified" >> "$rejected_log"
                fi
            elif [ -n "$rejected_log" ]; then
                rejected_reason="FileModifyDate rejected: $file_date (failed validation, min_year=$min_year)"
            fi
        fi
    fi
    
    # Save to log ONLY if no date even after fallback
    if [ -z "$date" ] && [ -n "$rejected_log" ]; then
        if [ -n "$rejected_reason" ]; then
            echo "$full_path : $rejected_reason (no fallback)" >> "$rejected_log"
        else
            echo "$full_path : No data at all (EXIF and system)" >> "$rejected_log"
        fi
    fi
    
    # Add milliseconds if present
    if [ -n "$subsec_val" ]; then
        date="${date}.${subsec_val}"
    fi
    
    # Generate new path
    if [ -n "$date" ]; then
        local new_path=$(generate_new_path "$full_path" "$date" "$output_dir")
        # video QuickTime date: show which time zone rule was applied
        case "$date_source" in
            CreateDate|MediaCreateDate|TrackCreateDate|ModifyDate)
                [ -n "${VIDEO_TIME_ZONE:-}" ] && date_source="$date_source ($VIDEO_TIME_ZONE)" ;;
        esac
        echo "$full_path${SEP}$date${SEP}OK${SEP}$new_path${SEP}$date_source" >> "$output_file"
    else
        echo "$full_path${SEP}${SEP}NONE${SEP}${SEP}" >> "$output_file"
    fi
}

# Copy/move an XMP sidecar along with its media file.
# Supports both naming styles: photo.xmp (Lightroom) and photo.jpg.xmp (darktable).
# An existing sidecar at the destination is never overwritten.
transfer_sidecar() {
    local source_file="$1" final_path="$2" task="$3" log="$4"
    local src_side dst_side
    for src_side in "${source_file%.*}.xmp" "${source_file%.*}.XMP" "${source_file}.xmp" "${source_file}.XMP"; do
        [ -f "$src_side" ] || continue
        case "$src_side" in
            "${source_file}".xmp|"${source_file}".XMP) dst_side="${final_path}.${src_side##*.}" ;;
            *)                                          dst_side="${final_path%.*}.${src_side##*.}" ;;
        esac
        if [ -e "$dst_side" ]; then
            echo "SIDECAR KEPT: $src_side (destination $dst_side already exists)" >> "$log"
            continue
        fi
        if [ "$task" = "move" ]; then
            mv -n -- "$src_side" "$dst_side" 2>/dev/null; [ ! -e "$src_side" ] && echo "SIDECAR MOVED: $src_side -> $dst_side" >> "$log"
        else
            cp -pn -- "$src_side" "$dst_side" 2>/dev/null; [ -e "$dst_side" ] && echo "SIDECAR COPIED: $src_side -> $dst_side" >> "$log"
        fi
    done
}

# place_noclobber TMP FINAL — give a staged file its final name WITHOUT ever
# overwriting an existing file. A hard link is atomic and fails if FINAL
# exists; on file systems without hard links "mv -n" is used.
# Returns 0 = placed, 2 = FINAL already exists (choose another name), 1 = error.
# After a successful hard link the staging name is queued in STAGED_DONE and
# removed in batches by flush_staged (fewer processes; the data is already
# safe under its final name).
STAGED_DONE=()
flush_staged() {
    [ "${#STAGED_DONE[@]}" -gt 0 ] && rm -f -- "${STAGED_DONE[@]}"
    STAGED_DONE=()
}
place_noclobber() {
    local tmp="$1" final="$2"
    if ln -- "$tmp" "$final" 2>/dev/null; then
        STAGED_DONE+=("$tmp")
        [ "${#STAGED_DONE[@]}" -ge 200 ] && flush_staged
        return 0
    fi
    [ -e "$final" ] && return 2
    mv -n -- "$tmp" "$final" 2>/dev/null
    if [ ! -e "$tmp" ] && [ -e "$final" ]; then return 0; fi
    [ -e "$final" ] && return 2
    return 1
}

# rename_noclobber SRC FINAL — same file system move (a rename: the data is not
# rewritten) that never overwrites FINAL. Return codes as place_noclobber.
rename_noclobber() {
    local src="$1" final="$2"
    [ -e "$final" ] && return 2
    mv -n -- "$src" "$final" 2>/dev/null
    if [ ! -e "$src" ] && [ -e "$final" ]; then return 0; fi
    [ -e "$final" ] && return 2
    return 1
}

# same_filesystem A_FILE B_DIR — true if a rename from A to B is possible
same_filesystem() {
    local devs
    devs=$(stat -c %d -- "$1" "$2" 2>/dev/null) || return 1
    [ "${devs%%$'\n'*}" = "${devs##*$'\n'}" ]
}

# Persistent ExifTool process (-stay_open) used for EXIF writes, so the ~0.1 s
# Perl startup is paid once per worker instead of once per written file.
exif_server_start() {
    [ -n "${EXIF_SRV_PID:-}" ] && return 0
    coproc EXIFSRV { exec "$EXIFTOOL" -stay_open True -@ - 2>&1; }
    EXIF_SRV_PID="${EXIFSRV_PID:-}"
}

# exif_server_run ARGS... — run one ExifTool command; output in EXIF_SRV_OUT.
# Returns 1 if the server is not running (caller falls back to a direct call).
exif_server_run() {
    [ -n "${EXIF_SRV_PID:-}" ] && [ -n "${EXIFSRV[1]:-}" ] || return 1
    local a line
    { for a in "$@"; do printf '%s\n' "$a"; done; printf -- '-execute\n'; } 1>&"${EXIFSRV[1]}" 2>/dev/null || return 1
    EXIF_SRV_OUT=""
    while IFS= read -r line <&"${EXIFSRV[0]}"; do
        [ "$line" = "{ready}" ] && return 0
        EXIF_SRV_OUT+="$line"$'\n'
    done
    EXIF_SRV_PID=""   # server died
    return 1
}

exif_server_stop() {
    [ -n "${EXIF_SRV_PID:-}" ] || return 0
    [ -n "${EXIFSRV[1]:-}" ] && printf -- '-stay_open\nFalse\n' 1>&"${EXIFSRV[1]}" 2>/dev/null
    wait "$EXIF_SRV_PID" 2>/dev/null
    EXIF_SRV_PID=""
}

# wait_with_progress TOTAL DIR GLOB PID... — wait for background workers while
# showing progress (number of result lines written so far into DIR/GLOB).
wait_with_progress() {
    local total="$1" dir="$2" glob="$3"; shift 3
    local pids=("$@") p alive done_count rc=0
    [ "$total" -lt 1 ] && total=1
    while :; do
        alive=0
        for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && alive=1; done
        # shellcheck disable=SC2086
        done_count=$(cat "$dir"/$glob 2>/dev/null | wc -l)
        printf "\rProcessing: %d/%d (%d%%) [%d parallel jobs]" "$done_count" "$total" $((done_count * 100 / total)) "${#pids[@]}"
        [ "$alive" -eq 0 ] && break
        sleep 0.5
    done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    return $rc
}

# process_chunk EXIF_DATA TASK LOG_SUBDIR STATUS_FILE SHOW_PROGRESS
# Copies/moves the files listed in EXIF_DATA and writes one status line per
# file to STATUS_FILE: COPIED, MOVED, SKIPPED (identical MD5), IN_PLACE, FAILED.
# Workers running in parallel always get disjoint sets of target directories,
# so two workers never write into the same folder (no name-collision races).
process_chunk() {
    local exif_data="$1" task="$2" log_subdir="$3" status_file="$4" show_progress="$5"
    local skipped_log="$log_subdir/log_skipped_files.log"
    local processed_log="$log_subdir/log_processed_files.log"
    local failed_log="$log_subdir/log_failed_files.log"
    local removed_log="$log_subdir/log_removed_duplicates.log"
    local exif_log="$log_subdir/log_exif_updates.log"
    local plan_log="$log_subdir/log_planned_changes.log"
    local total current=0 last_percent=-1 percent kind
    local -A planned=()
    total=$(wc -l < "$exif_data")
    [ "$total" -eq 0 ] && total=1
    : > "$status_file"

    local source_file date status new_path date_source
    while IFS="$SEP" read -r source_file date status new_path date_source; do
        current=$((current + 1))
        if [ "$show_progress" = "yes" ]; then
            percent=$((current * 100 / total))
            # Show progress only when percentage changes
            if [ "$percent" -ne "$last_percent" ]; then
                printf "\rProcessing: %d/%d (%d%%)" "$current" "$total" "$percent"
                last_percent="$percent"
            fi
        fi

        kind="photo"; is_video_file "$source_file" && kind="video"

        # Damaged/unreadable files stay in the source (reason in the date field)
        if [ "$status" = "DAMAGED" ]; then
            echo "$source_file${SEP}FAILED${SEP}Damaged: $date${SEP}$kind${SEP}damaged" >> "$status_file"
            echo "FAILED: $source_file (damaged, left in place: $date)" >> "$failed_log"
            continue
        fi

        # Skip files without date
        if [ "$status" != "OK" ]; then
            echo "$source_file${SEP}FAILED${SEP}No EXIF date${SEP}$kind${SEP}nodate" >> "$status_file"
            echo "FAILED: $source_file (No EXIF date)" >> "$failed_log"
            continue
        fi

        # Preview (dry-run): decide what WOULD happen, change nothing
        if [ "$task" = "plan" ]; then
            local fp dup note=""
            if [ "$source_file" -ef "$new_path" ]; then
                fp="SAME"
            else
                fp=$(generate_unique_path "$new_path" "$source_file" "$source_file" "")
            fi
            if [[ "$fp" == SKIP${SEP}* ]]; then dup="${fp#SKIP$SEP}"; fp="SKIP"; fi
            # A date taken from the file name is written to EXIF of the placed
            # file first, so the real run decides only afterwards: the file can
            # then turn out identical to one already in the target.
            if [ "$date_source" = "Filename" ] && [ "$fp" != "UNREADABLE" ]; then
                echo "$source_file${SEP}EXIF_FROM_NAME" >> "${plan_log}.names"
                echo "DATE FROM NAME [$kind]: $source_file (date $date written to EXIF; the result may then be identical to a file in the target and count as a duplicate)" >> "$plan_log"
            fi
            case "$fp" in
                SAME)
                    echo "$source_file${SEP}IN_PLACE${SEP}${SEP}$kind" >> "$status_file" ;;
                SKIP)
                    echo "$source_file${SEP}DUPLICATE${SEP}$dup${SEP}$kind" >> "$status_file"
                    echo "DUPLICATE [$kind]: $source_file (identical file: $dup)" >> "$plan_log" ;;
                UNREADABLE)
                    echo "$source_file${SEP}FAILED${SEP}Cannot read file${SEP}$kind${SEP}unreadable" >> "$status_file"
                    echo "UNREADABLE [$kind]: $source_file" >> "$plan_log" ;;
                *)
                    [ -n "${planned[$fp]+x}" ] && note=" (this name is also planned for another file: it gets the next free number)"
                    planned["$fp"]=1
                    echo "$source_file${SEP}PLANNED${SEP}$fp${SEP}$kind" >> "$status_file"
                    echo "MOVE [$kind] [$date_source]: $source_file -> $fp$note" >> "$plan_log" ;;
            esac
            continue
        fi

        # Create target directory
        local target_dir="${new_path%/*}"
        if ! mkdir -p "$target_dir" 2>/dev/null; then
            echo "$source_file${SEP}FAILED${SEP}Cannot create directory: $target_dir" >> "$status_file"
            echo "FAILED: $source_file (Cannot create directory: $target_dir)" >> "$failed_log"
            continue
        fi

        # The source already sits exactly at its destination (e.g. source dir ==
        # target dir): nothing to do, and it must NOT be treated as a duplicate.
        if [ "$source_file" -ef "$new_path" ]; then
            echo "$source_file${SEP}IN_PLACE${SEP}Already in place" >> "$status_file"
            echo "SKIPPED: $source_file (already in place)" >> "$skipped_log"
            continue
        fi

        # Every copy is first written to a staging file next to its destination
        # and verified (MD5 equal to the source) before it gets its final name;
        # a move removes the source only after that. Only a "move" within one
        # file system skips staging: it is a rename, the data is not rewritten.
        # A date parsed from the filename is written into EXIF of the staged
        # copy only, so the source is never modified and the duplicate check
        # compares like with like.
        local staged="" content_md5="" sums src_md5 stg_md5
        if [ "$task" = "move" ] && [ "$date_source" != "Filename" ] && same_filesystem "$source_file" "$target_dir"; then
            :   # plain rename, no staging; the checksum is computed only if needed
        else
            staged="${target_dir}/${STAGING_PREFIX}${BASHPID}_${current}.${source_file##*.}"
            if ! cp -p -- "$source_file" "$staged" 2>/dev/null; then
                rm -f -- "$staged"
                echo "$source_file${SEP}FAILED${SEP}Copy error" >> "$status_file"
                echo "FAILED: $source_file (Copy error - source kept)" >> "$failed_log"
                continue
            fi
            # One md5sum call for both files
            sums=$(md5sum -- "$source_file" "$staged" 2>/dev/null)
            # (md5sum prefixes a line with "\" when the name has a backslash)
            src_md5="${sums%%[[:space:]]*}"; src_md5="${src_md5#\\}"
            stg_md5="${sums#*$'\n'}"; stg_md5="${stg_md5%%[[:space:]]*}"; stg_md5="${stg_md5#\\}"
            if [ -z "$sums" ] || [ "$sums" = "${sums#*$'\n'}" ] || [ -z "$src_md5" ] || [ "$src_md5" != "$stg_md5" ]; then
                rm -f -- "$staged"
                echo "$source_file${SEP}FAILED${SEP}Copy verification failed (checksum mismatch or unreadable)" >> "$status_file"
                echo "FAILED: $source_file (copy verification failed: checksum mismatch or unreadable - source kept)" >> "$failed_log"
                continue
            fi
            content_md5="$src_md5"
            if [ "$date_source" = "Filename" ]; then
                exif_server_start
                write_exif_date "$staged" "$date" "filename" "$exif_log" "$source_file"
                content_md5=$(get_file_md5 "$staged")
                if [ -z "$content_md5" ]; then
                    rm -f -- "$staged"
                    echo "$source_file${SEP}FAILED${SEP}Cannot read staged copy after EXIF write" >> "$status_file"
                    echo "FAILED: $source_file (cannot read staged copy after EXIF write - source kept)" >> "$failed_log"
                    continue
                fi
            fi
        fi

        # Choose a free name (or detect an identical copy) and place the file
        # without overwriting anything. If the chosen name gets taken in the
        # meantime, the next free name is chosen.
        local final_path="" dup_path="$new_path" op_ok="no" attempt rc
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
            final_path=$(generate_unique_path "$new_path" "${staged:-$source_file}" "$source_file" "$content_md5")
            if [[ "$final_path" == SKIP${SEP}* ]]; then dup_path="${final_path#SKIP$SEP}"; final_path="SKIP"; fi
            case "$final_path" in SAME|SKIP|UNREADABLE) break ;; esac
            if [ -n "$staged" ]; then
                place_noclobber "$staged" "$final_path"; rc=$?
            else
                rename_noclobber "$source_file" "$final_path"; rc=$?
            fi
            if [ "$rc" -eq 0 ]; then op_ok="yes"; break; fi
            [ "$rc" -eq 2 ] && continue
            break
        done

        if [ "$final_path" = "UNREADABLE" ]; then
            [ -n "$staged" ] && rm -f -- "$staged"
            echo "$source_file${SEP}FAILED${SEP}Cannot read file (checksum failed)" >> "$status_file"
            echo "FAILED: $source_file (checksum failed - left in place)" >> "$failed_log"
            continue
        fi

        if [ "$final_path" = "SAME" ]; then
            [ -n "$staged" ] && rm -f -- "$staged"
            echo "$source_file${SEP}IN_PLACE${SEP}Already in place" >> "$status_file"
            echo "SKIPPED: $source_file (already in place)" >> "$skipped_log"
            continue
        fi

        if [ "$final_path" = "SKIP" ]; then
            [ -n "$staged" ] && rm -f -- "$staged"
            echo "$source_file${SEP}SKIPPED${SEP}File already exists (identical MD5)" >> "$status_file"
            echo "SKIPPED: $source_file -> $dup_path (identical MD5)" >> "$skipped_log"

            # In move mode remove source (duplicate already exists in target location).
            # generate_unique_path guarantees the existing copy is a different
            # file whose readable content has the same MD5.
            if [ "$task" = "move" ]; then
                if rm -- "$source_file" 2>/dev/null; then
                    echo "REMOVED: $source_file (MD5 duplicate already exists: $dup_path)" >> "$removed_log"
                else
                    echo "FAILED to remove: $source_file" >> "$removed_log"
                fi
            fi
            continue
        fi

        if [ "$op_ok" != "yes" ]; then
            [ -n "$staged" ] && rm -f -- "$staged"
        elif [ "$task" = "move" ] && [ -n "$staged" ]; then
            # The verified copy is in place: only now remove the source
            if ! rm -- "$source_file" 2>/dev/null; then
                echo "WARNING: $source_file copied to $final_path but could not be removed from source" >> "$failed_log"
            fi
        fi

        if [ "$op_ok" = "yes" ]; then
            transfer_sidecar "$source_file" "$final_path" "$task" "$processed_log"
            if [ "$task" = "copy" ]; then
                echo "$source_file${SEP}COPIED${SEP}$final_path" >> "$status_file"
                echo "COPIED: [$date_source] $date : $source_file -> $final_path" >> "$processed_log"
            else
                echo "$source_file${SEP}MOVED${SEP}$final_path" >> "$status_file"
                echo "MOVED: [$date_source] $date : $source_file -> $final_path" >> "$processed_log"
            fi
        else
            local op_name="Copy"
            [ "$task" = "move" ] && op_name="Move"
            echo "$source_file${SEP}FAILED${SEP}$op_name error" >> "$status_file"
            echo "FAILED: $source_file ($op_name error)" >> "$failed_log"
        fi
    done < "$exif_data"

    flush_staged
    exif_server_stop
}

# show_plan_summary STATUS_FILE PLAN_LOG — counts of the preview, photos and
# videos separately: what --task=move / --task=copy would do.
show_plan_summary() {
    local status_file="$1" plan_log="$2"
    echo ""
    echo ""
    echo "======================================"
    echo "PLANNED CHANGES (preview - nothing was changed)"
    echo "======================================"
    awk -F"$SEP" '
        { k = ($4 == "video") ? "v" : "p"
          s = $2; if (s == "FAILED") s = ($5 != "" ? $5 : "unreadable")
          c[s, k]++; t[k]++ }
        function row(label, s, note) {
            printf "  %-30s %8d %8d%s\n", label, c[s,"p"]+0, c[s,"v"]+0, note }
        END {
            printf "  %-30s %8s %8s\n", "", "photos", "videos"
            row("Move / rename:", "PLANNED", "")
            row("Duplicate of a file in target:", "DUPLICATE", "   move: source deleted, copy: skipped")
            row("Already in place:", "IN_PLACE", "   untouched")
            row("Damaged (held back):", "damaged", "   untouched")
            row("No date (left alone):", "nodate", "   untouched")
            row("Unreadable:", "unreadable", "   untouched")
            printf "  %-30s %8d %8d\n", "Total:", t["p"]+0, t["v"]+0
        }' "$status_file"
    echo "======================================"
    if [ -s "${plan_log}.names" ]; then
        echo "Date from file name:  $(wc -l < "${plan_log}.names") files get the date written to EXIF first;"
        echo "                      some may then match a file in the target and count as duplicates."
        rm -f -- "${plan_log}.names"
    fi
    if [ -s "$plan_log" ]; then
        echo "Every planned move and duplicate: $plan_log"
        echo "Examples (first 5):"
        head -5 "$plan_log" | sed 's/^/  /'
    else
        echo "Nothing would be moved or removed."
    fi
    echo "Nothing was changed. Run again with --task=move or --task=copy to apply."
}

# Process files (copy or move), sequentially or with $JOBS parallel workers
process_files() {
    local exif_data="$1"
    local task="$2"
    local log_subdir="${3:-.}"
    local total
    total=$(wc -l < "$exif_data")
    local with_date
    with_date=$(grep -cF "${SEP}OK${SEP}" "$exif_data")
    [ "$total" -eq 0 ] && total=1

    echo ""
    if [ "$task" = "copy" ]; then
        echo "Copying files..."
    elif [ "$task" = "move" ]; then
        echo "Moving files..."
    elif [ "$task" = "plan" ]; then
        echo "Planning changes (preview - nothing is changed)..."
    else
        return 0
    fi

    # Debug log files (workers append to them; each line is written atomically)
    local skipped_log="$log_subdir/log_skipped_files.log"
    local processed_log="$log_subdir/log_processed_files.log"
    local failed_log="$log_subdir/log_failed_files.log"
    local removed_log="$log_subdir/log_removed_duplicates.log"
    local exif_log="$log_subdir/log_exif_updates.log"
    rm -f "$skipped_log" "$processed_log" "$failed_log" "$removed_log" "$exif_log"
    rm -f "$log_subdir/log_planned_changes.log" "$log_subdir/log_planned_changes.log.names"

    local status_file
    status_file=$(mktemp)

    local jobs="$JOBS"
    [ "$with_date" -lt "$jobs" ] && jobs="$with_date"
    [ "$jobs" -lt 1 ] && jobs=1

    if [ "$jobs" -eq 1 ]; then
        process_chunk "$exif_data" "$task" "$log_subdir" "$status_file" yes
    else
        # Split the work by TARGET DIRECTORY: every file going to the same
        # YYYY/MM/DD folder is handled by the same worker, in the original order.
        # A new folder goes to the worker with the fewest files so far.
        local work
        work=$(mktemp -d)
        awk -F"$SEP" -v n="$jobs" -v dir="$work" '
            {
                d = $4; sub(/\/[^\/]*$/, "", d)
                if ($3 != "OK") w = 0
                else if (d in assign) w = assign[d]
                else {
                    w = 0
                    for (i = 1; i < n; i++) if (load[i] < load[w]) w = i
                    assign[d] = w
                }
                load[w]++
                print > sprintf("%s/proc_%03d", dir, w)
            }' "$exif_data"
        local pids=() c
        for c in "$work"/proc_*; do
            process_chunk "$c" "$task" "$log_subdir" "$c.status" no &
            pids+=($!)
        done
        wait_with_progress "$total" "$work" 'proc_*.status' "${pids[@]}"
        cat "$work"/proc_*.status > "$status_file"
        rm -rf "$work"
    fi

    if [ "$task" = "plan" ]; then
        show_plan_summary "$status_file" "$log_subdir/log_planned_changes.log"
        rm -f "$status_file"
        return 0
    fi

    local copied moved skipped in_place removed failed
    copied=$(grep -cF "${SEP}COPIED${SEP}" "$status_file")
    moved=$(grep -cF "${SEP}MOVED${SEP}" "$status_file")
    skipped=$(grep -cF "${SEP}SKIPPED${SEP}" "$status_file")
    in_place=$(grep -cF "${SEP}IN_PLACE${SEP}" "$status_file")
    failed=$(grep -cF "${SEP}FAILED${SEP}" "$status_file")
    removed=0
    [ -f "$removed_log" ] && removed=$(grep -c "^REMOVED:" "$removed_log")

    echo ""
    echo ""
    echo "======================================"
    echo "OPERATION SUMMARY"
    echo "======================================"
    printf "Files with valid date: %5d of %d (ready for operation)\n" "$with_date" "$(wc -l < "$exif_data")"
    if [ "$jobs" -gt 1 ]; then
        printf "Parallel jobs:         %5d\n" "$jobs"
    fi
    echo ""
    if [ $copied -gt 0 ]; then
        printf "  Copied:           %5d files (%.1f%%)\n" "$copied" "$(awk "BEGIN {printf \"%.1f\", $copied * 100 / $total}")"
    fi
    if [ $moved -gt 0 ]; then
        printf "  Moved:         %5d files (%.1f%%)\n" "$moved" "$(awk "BEGIN {printf \"%.1f\", $moved * 100 / $total}")"
    fi
    if [ $skipped -gt 0 ]; then
        printf "  Skipped:            %5d files (%.1f%%) - identical MD5\n" "$skipped" "$(awk "BEGIN {printf \"%.1f\", $skipped * 100 / $total}")"
    fi
    if [ $in_place -gt 0 ]; then
        printf "  Already in place:     %5d files (%.1f%%) - left untouched\n" "$in_place" "$(awk "BEGIN {printf \"%.1f\", $in_place * 100 / $total}")"
    fi
    if [ $removed -gt 0 ]; then
        printf "  Removed duplicates:   %5d files (%.1f%%) - sources deleted\n" "$removed" "$(awk "BEGIN {printf \"%.1f\", $removed * 100 / $total}")"
    fi
    # Failed files by kind: damaged (held back in the source), no date, other errors
    local damaged_p damaged_v nodate other
    damaged_p=$(awk -F"$SEP" '$2=="FAILED" && $5=="damaged" && $4!="video"' "$status_file" | wc -l)
    damaged_v=$(awk -F"$SEP" '$2=="FAILED" && $5=="damaged" && $4=="video"' "$status_file" | wc -l)
    nodate=$(awk -F"$SEP" '$2=="FAILED" && $5=="nodate"' "$status_file" | wc -l)
    other=$((failed - damaged_p - damaged_v - nodate))
    if [ $((damaged_p + damaged_v)) -gt 0 ]; then
        printf "  Damaged (held back):  %5d files (%d photos, %d videos) - NOT copied/moved, left in source\n" \
            "$((damaged_p + damaged_v))" "$damaged_p" "$damaged_v"
    fi
    if [ $nodate -gt 0 ]; then
        printf "  No date:              %5d files - left in source\n" "$nodate"
    fi
    if [ $other -gt 0 ]; then
        printf "  Errors:               %5d files (%.1f%%)\n" "$other" "$(awk "BEGIN {printf \"%.1f\", $other * 100 / $total}")"
    fi
    echo "====================================="
    local damaged_log="$log_subdir/log_damaged_files.log"
    if [ $((damaged_p + damaged_v)) -gt 0 ] && [ -s "$damaged_log" ]; then
        echo ""
        echo "Damaged files by reason (full list: $damaged_log):"
        sed 's/^DAMAGED: .* : //; s/at offset 0x[0-9a-fA-F]*/at offset .../' "$damaged_log" \
            | sort | uniq -c | sort -rn | head -8 | sed 's/^ */  /'
    fi
    
    # Information about log files - only show if any logs were created
    local has_logs=0
    [ -f "$skipped_log" ] && has_logs=1
    [ -f "$removed_log" ] && has_logs=1
    [ -f "$processed_log" ] && has_logs=1
    [ -f "$failed_log" ] && has_logs=1
    
    if [ $has_logs -eq 1 ]; then
        echo ""
        echo "Log files:"
        [ -f "$skipped_log" ] && echo "  Skipped files:      $skipped_log"
        [ -f "$removed_log" ] && echo "  Removed duplicates: $removed_log"
        [ -f "$processed_log" ] && echo "  Processed files:    $processed_log"
        [ -f "$failed_log" ] && echo "  Errors:             $failed_log"
        [ -s "$log_subdir/log_damaged_files.log" ] && echo "  Damaged files:      $log_subdir/log_damaged_files.log"
        [ -f "$log_subdir/log_ignored_files.log" ] && echo "  Ignored (pattern):  $log_subdir/log_ignored_files.log"
    fi
    
    # Show examples
    if [ $skipped -gt 0 ]; then
        echo ""
        echo "Examples of skipped files (first 5):"
        grep -F "${SEP}SKIPPED${SEP}" "$status_file" | head -5 | while IFS="$SEP" read -r file status reason; do
            printf "  %s\n" "$file"
        done
    fi
    
    if [ $((damaged_p + damaged_v)) -gt 0 ]; then
        echo ""
        echo "Damaged files (first 5):"
        awk -F"$SEP" '$2=="FAILED" && $5=="damaged"' "$status_file" | head -5 | while IFS="$SEP" read -r file status reason _rest; do
            printf "  %s : %s\n" "$file" "${reason#Damaged: }"
        done
    fi

    if [ $((nodate + other)) -gt 0 ]; then
        echo ""
        echo "Error examples (first 5):"
        awk -F"$SEP" '$2=="FAILED" && $5!="damaged"' "$status_file" | head -5 | while IFS="$SEP" read -r file status reason _rest; do
            printf "  %-30s : %s\n" "${file##*/}" "$reason"
        done
    fi
    
    rm -f "$status_file"
}

# Display statistics of found files
display_statistics() {
    local file_list="$1"
    local total_count="$2"
    local exif_data="$3"
    local total_found="${4:-$total_count}"
    
    echo ""
    echo "======================================"
    echo "STATISTICS"
    echo "======================================"
    if [ "$total_found" != "$total_count" ]; then
        local not_analyzed=$((total_found - total_count))
        echo "Total found:       $total_found files"
        echo "Analyzed:          $total_count files"
        echo "Not analyzed:      $not_analyzed files ($(awk "BEGIN {printf \"%.1f\", $not_analyzed * 100 / $total_found}")%)"
    else
        echo "Total files:       $total_count"
    fi
    echo ""
    
    if [ $total_count -eq 0 ]; then
        echo "No files found to process"
        return
    fi
    
    # Ignored files summary (log written by analyze_exif_dates into LOG_SUBDIR)
    local ignored_count_stat=0
    if [ -f "$LOG_SUBDIR/log_ignored_files.log" ]; then
        ignored_count_stat=$(wc -l < "$LOG_SUBDIR/log_ignored_files.log")
    fi
    if [ "$ignored_count_stat" -gt 0 ]; then
        # Ignored files are removed before --limit, so total_count already excludes them
        printf "Ignored (pattern):     %5d files (excluded before EXIF analysis, not counted above)\n" "$ignored_count_stat"
        echo ""
    fi
    
    # Statistics by extensions
    echo "Breakdown by extensions:"
    awk -F. '{print tolower($NF)}' "$file_list" | sort | uniq -c | sort -rn | while read count ext; do
        printf "  %-10s : %5d files\n" ".$ext" "$count"
    done
    
    # EXIF statistics
    echo ""
    echo "Date information:"
    local with_date=$(grep -cF "${SEP}OK${SEP}" "$exif_data")
    local without_date=$(grep -cF "${SEP}NONE${SEP}" "$exif_data")
    local damaged=$(grep -cF "${SEP}DAMAGED${SEP}" "$exif_data")
    printf "  Files with date (ready to process): %5d (%.1f%%)\n" "$with_date" "$(awk "BEGIN {printf \"%.1f\", $with_date * 100 / $total_count}")"
    if [ $without_date -gt 0 ]; then
        printf "  Files WITHOUT date (skipped):             %5d (%.1f%%)\n" "$without_date" "$(awk "BEGIN {printf \"%.1f\", $without_date * 100 / $total_count}")"
    fi
    if [ $damaged -gt 0 ]; then
        printf "  Damaged/unreadable (held back):           %5d (%.1f%%)\n" "$damaged" "$(awk "BEGIN {printf \"%.1f\", $damaged * 100 / $total_count}")"
    fi
    
    # Statistics by date source
    if [ $with_date -gt 0 ]; then
        echo ""
        echo "Breakdown by date source:"
        grep -F "${SEP}OK${SEP}" "$exif_data" | cut -d"$SEP" -f5 | sort | uniq -c | sort -rn | while read count source; do
            if [ -n "$source" ]; then
                printf "  %-25s : %5d files (%.1f%%)\n" "$source" "$count" "$(awk "BEGIN {printf \"%.1f\", $count * 100 / $with_date}")"
            fi
        done
    fi
    
    # Example files with dates
    echo ""
    echo "Example files with EXIF date (first 10):"
    grep -F "${SEP}OK${SEP}" "$exif_data" | head -10 | while IFS="$SEP" read -r file date status new_path source; do
        local basename=$(basename "$file")
        printf "  %-30s : %s [%s] -> %s\n" "$basename" "$date" "$source" "$new_path"
    done
    
    # Example files without dates
    if [ $without_date -gt 0 ]; then
        echo ""
        echo "Example files WITHOUT EXIF date (first 10):"
        grep -F "${SEP}NONE${SEP}" "$exif_data" | head -10 | while IFS="$SEP" read -r file date status new_path source; do
            local basename=$(basename "$file")
            printf "  %-20s : [NO DATE] : %s\n" "$basename" "$file"
        done
    fi
    
    echo ""
    echo "======================================"
}

# ====================================
# MAIN
# ====================================

# Remove the lock and any staging file left by an interrupted copy/move.
# Staging files are only partial/unplaced copies; the source is still intact.
cleanup_on_exit() {
    [ -n "$LOCK_FILE" ] && rm -f -- "$LOCK_FILE"
    if [ -n "$CLEANUP_DIR" ] && [ -d "$CLEANUP_DIR" ]; then
        find "$CLEANUP_DIR" -type f -name "${STAGING_PREFIX}*" -delete 2>/dev/null
    fi
    return 0
}

main() {
    # ====================================
    # LOG DIRECTORY WITH TIMESTAMP
    # ====================================
    local TIMESTAMP_START=$(date "+%Y_%m_%d_%H_%M_%S")
    local LOG_SUBDIR="$LOG_DIR/logs/$TIMESTAMP_START"
    mkdir -p "$LOG_SUBDIR" || {
        echo "Error: Cannot create log subdirectory: $LOG_SUBDIR"
        exit 1
    }
    
    # Record start time
    local start_time=$(date +%s)
    
    # Parse arguments
    local limit=""
    local task=""
    local no_fallback=""
    local min_year="1990"
    local src_dir=""
    local output_dir=""
    local ignore_file_arg=""
    
    # Check if help requested
    if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
        show_help
        exit 0
    fi
    
    # Parse options
    while [ $# -gt 0 ]; do
        case "$1" in
            --limit=*)
                limit="${1#*=}"
                shift
                ;;
            --task=*)
                task="${1#*=}"
                shift
                ;;
            --min-year=*)
                min_year="${1#*=}"
                shift
                ;;
            --no-fallback-date)
                no_fallback="no-fallback"
                shift
                ;;
            --keepSourceTag)
                KEEP_SOURCE_TAG="yes"
                shift
                ;;
            --jobs=*)
                JOBS="${1#*=}"
                shift
                ;;
            --exif-read=*)
                EXIF_READ_MODE="${1#*=}"
                shift
                ;;
            --allow-damaged)
                CHECK_DAMAGED="no"
                shift
                ;;
            --ignoreFile=*)
                ignore_file_arg="${1#*=}"
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                if [ -z "$src_dir" ]; then
                    src_dir="$1"
                elif [ -z "$output_dir" ]; then
                    output_dir="$1"
                else
                    echo "Error: Too many arguments"
                    echo ""
                    show_help
                    exit 1
                fi
                shift
                ;;
        esac
    done
    
    # Validate arguments
    if [ -z "$src_dir" ] || [ -z "$output_dir" ]; then
        echo "Error: Two arguments required: source_directory and target_directory"
        echo ""
        show_help
        exit 1
    fi
    
    # Validate limit
    if [ -n "$limit" ] && ! [[ "$limit" =~ ^[0-9]+$ ]]; then
        echo "Error: Limit must be an integer"
        exit 1
    fi
    
    # Validate task
    if [ -n "$task" ] && [ "$task" != "copy" ] && [ "$task" != "move" ]; then
        echo "Error: --task must be 'copy' or 'move'"
        exit 1
    fi
    
    # Validate jobs
    if [ "$JOBS" = "auto" ]; then
        JOBS=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
        [[ "$JOBS" =~ ^[0-9]+$ ]] || JOBS=1
        [ "$JOBS" -gt 64 ] && JOBS=64
        JOBS_LABEL=" (auto = logical CPUs)"
    fi
    if ! [[ "$JOBS" =~ ^[0-9]+$ ]] || [ "$JOBS" -lt 1 ] || [ "$JOBS" -gt 64 ]; then
        echo "Error: --jobs must be a number between 1 and 64, or 'auto'"
        exit 1
    fi
    JOBS=$((10#$JOBS))

    # Validate EXIF read mode
    if [ "$EXIF_READ_MODE" != "batch" ] && [ "$EXIF_READ_MODE" != "single" ]; then
        echo "Error: --exif-read must be 'batch' or 'single'"
        exit 1
    fi

    # Validate min_year
    if ! [[ "$min_year" =~ ^[0-9]{4}$ ]]; then
        echo "Error: --min-year must be a 4-digit year (e.g. 2000)"
        exit 1
    fi
    
    # Parse --ignoreFile patterns (comma-separated) into global array
    # Leading/trailing whitespace is stripped from each pattern so that
    # "--ignoreFile=Screenshot_, Paint_" works the same as "Screenshot_,Paint_"
    if [ -n "$ignore_file_arg" ]; then
        IFS=',' read -ra _raw_patterns <<< "$ignore_file_arg"
        for _p in "${_raw_patterns[@]}"; do
            _p="${_p#"${_p%%[! ]*}"}"  # trim leading spaces
            _p="${_p%"${_p##*[! ]}"}"  # trim trailing spaces
            [ -n "$_p" ] && IGNORE_FILE_PATTERNS+=("$_p")
        done
        unset _raw_patterns _p
    fi
    
    # Determine lock path based on the destination directory to avoid
    # unrelated runs blocking each other when they use different output targets.
    set_lock_file "$output_dir"

    # Acquire lock file and prevent concurrent writes to the same output
    if [ -f "$LOCK_FILE" ]; then
        local lock_pid
        lock_pid=$(head -n 1 "$LOCK_FILE" 2>/dev/null)
        local lock_time
        lock_time=$(tail -n 1 "$LOCK_FILE" 2>/dev/null)

        if pid_running "$lock_pid"; then
            echo "Error: Another instance is already running for the same output directory"
            echo "  Lock file: $LOCK_FILE"
            echo "  Process ID: $lock_pid"
            echo "  Started at: $lock_time"
            echo ""
            echo "If you are sure no other instance is running, remove the lock file:"
            echo "  rm $LOCK_FILE"
            exit 1
        fi

        echo "Warning: Removing stale lock file: $LOCK_FILE" >&2
        rm -f "$LOCK_FILE" 2>/dev/null || {
            echo "Error: Cannot remove stale lock file: $LOCK_FILE"
            exit 1
        }
    fi

    {
        echo "$$"
        date "+%Y-%m-%d %H:%M:%S"
    } > "$LOCK_FILE" || {
        echo "Error: Cannot create lock file at $LOCK_FILE"
        exit 1
    }

    case "$task" in copy|move) CLEANUP_DIR="$output_dir" ;; esac
    trap cleanup_on_exit EXIT
    trap 'cleanup_on_exit; exit 130' INT TERM

    # Check requirements
    check_exiftool
    check_source_dir "$src_dir"
    
    # Process files
    scan_files "$src_dir" "$output_dir" "$limit" "$task" "$no_fallback" "$min_year"
    
    # Calculate and display execution time
    local end_time=$(date +%s)
    local elapsed=$((end_time - start_time))
    local minutes=$((elapsed / 60))
    local seconds=$((elapsed % 60))
    
    echo ""
    if [ -n "$task" ]; then
        echo "Processing completed"
    else
        echo "Analysis completed (dry-run)"
    fi
    
    # Show EXIF update summary if log exists
    if [ -f "$LOG_SUBDIR/log_exif_updates.log" ]; then
        local exif_success=$(grep -c "^\[SUCCESS\]" "$LOG_SUBDIR/log_exif_updates.log" 2>/dev/null)
        local exif_failed=$(grep -c "^\[FAILED\]" "$LOG_SUBDIR/log_exif_updates.log" 2>/dev/null)
        # Ensure numeric values (remove newlines, default to 0)
        exif_success=$(echo "$exif_success" | tr -d '\n' | grep -o '[0-9]*')
        exif_failed=$(echo "$exif_failed" | tr -d '\n' | grep -o '[0-9]*')
        exif_success=${exif_success:-0}
        exif_failed=${exif_failed:-0}
        if [ "$exif_success" -gt 0 ] 2>/dev/null || [ "$exif_failed" -gt 0 ] 2>/dev/null; then
            echo ""
            echo "EXIF Updates (dates parsed from filenames and written to EXIF tags):"
            [ "$exif_success" -gt 0 ] 2>/dev/null && echo "  Successfully updated: $exif_success files"
            [ "$exif_failed" -gt 0 ] 2>/dev/null && echo "  Failed to update:     $exif_failed files"
            echo "  See log_exif_updates.log for details"
        fi
    fi
    
    if [ $elapsed -ge 60 ]; then
        printf "\nTotal execution time: %d min %d sec\n" "$minutes" "$seconds"
    else
        printf "\nTotal execution time: %d sec\n" "$elapsed"
    fi
    
    # ====================================
    # STATUS LOG - Record execution summary
    # ====================================
    {
        echo "Execution Status Report"
        echo "======================================"
        echo "Started at:  $(date -d @$start_time "+%Y-%m-%d %H:%M:%S")"
        echo "Ended at:    $(date "+%Y-%m-%d %H:%M:%S")"
        echo "Duration:    ${minutes}m ${seconds}s"
        echo "Status:      SUCCESS"
        echo ""
        echo "Log directory: $LOG_SUBDIR"
        echo "Mode:          $([ -n "$task" ] && echo "$task" || echo "dry-run (analysis only)")"
    } > "$LOG_SUBDIR/status.log"
    
    echo ""
    echo "All logs saved to: $LOG_SUBDIR"
}

# Run main function
main "$@"
