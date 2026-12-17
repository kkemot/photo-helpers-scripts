#!/bin/bash

# Script for removing empty directories (without multimedia files)
# Uses the same criteria as manage_images.sh

# ====================================
# CONFIGURATION
# ====================================

# Image file extensions (as in scan_images.sh)
IMAGE_EXTENSIONS="jpg jpeg png gif bmp tiff tif raw cr2 nef arw dng heic heif webp"

# Video file extensions (as in scan_images.sh)
VIDEO_EXTENSIONS="mp4 mov avi mkv wmv flv webm m4v mpg mpeg 3gp mts m2ts"

# Directories to skip (as in scan_images.sh)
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
)

# ====================================
# FUNCTIONS
# ====================================

# Display help
show_help() {
    cat << EOF
Usage: $0 [OPTIONS] <source_directory>

Script finds and removes empty directories (without multimedia files).

ARGUMENTS:
    source_directory    Directory to search

OPTIONS:
    -h, --help          Display this help
    --dry-run           Only shows what will be deleted (default)
    --delete            Actually deletes empty directories (including hidden system files)
    --min-depth=N       Minimum directory depth (default: 1, does not delete root)

EXAMPLES:
    # Preview - what will be deleted
    $0 ./src
    
    # Actual deletion
    $0 --delete ./src
    
    # Delete only directories at depth 2 or more
    $0 --delete --min-depth=2 ./src

MULTIMEDIA EXTENSIONS:
    Images: $IMAGE_EXTENSIONS
    Video:  $VIDEO_EXTENSIONS

IGNORED DIRECTORIES:
    $(printf '%s, ' "${EXCLUDE_DIRS[@]}" | sed 's/, $//')

NOTE:
    - Directories containing ONLY system files (Thumbs.db, .DS_Store, .picasa.ini, *.thm ...)
      are considered empty; any other file (documents, .xmp, ...) keeps the directory
    - Only thumbnail caches (@eaDir, .thumbnails) are deleted together with their contents
    - Directories holding .picasaoriginals, #recycle, @Recycle, @tmp, .synology or Picasa
      with any files inside are NEVER deleted (original photos / trash are protected)
    - Nested directories are removed from deepest to shallowest

EOF
}

# Cache directories that contain only regenerable thumbnails/indexes.
# They are the ONLY directories this script ever deletes together with their
# contents. Everything else listed in EXCLUDE_DIRS (.picasaoriginals with the
# original photos, #recycle / @Recycle with the user's trash, @tmp, .synology,
# Picasa) is protected: a directory containing them is never treated as empty.
DISPOSABLE_DIRS=(
    "@eaDir"
    ".thumbnails"
)

# Build find(1) argument arrays (no eval: paths with quotes or spaces are safe).
#   FIND_PRUNE_ARGS      : skip EXCLUDE_DIRS when listing directories
#   FIND_EXT_ARGS        : multimedia extensions
#   FIND_DISPOSABLE_ARGS : skip disposable cache dirs when looking for content
#   FIND_JUNK_ARGS       : system files that do not count as content
build_find_args() {
    local first=1 d ext

    FIND_PRUNE_ARGS=("(")
    for d in "${EXCLUDE_DIRS[@]}"; do
        [ "$first" -eq 1 ] || FIND_PRUNE_ARGS+=("-o")
        FIND_PRUNE_ARGS+=("-path" "*/$d")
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

    FIND_DISPOSABLE_ARGS=("(")
    first=1
    for d in "${DISPOSABLE_DIRS[@]}"; do
        [ "$first" -eq 1 ] || FIND_DISPOSABLE_ARGS+=("-o")
        FIND_DISPOSABLE_ARGS+=("-name" "$d")
        first=0
    done
    FIND_DISPOSABLE_ARGS+=(")" "-prune")

    FIND_JUNK_ARGS=("(" -name "Thumbs.db" -o -name "ehthumbs.db" -o -iname "desktop.ini"
        -o -name ".DS_Store" -o -name ".picasa*"
        -o "(" -name ".*" "(" -name "*.ini" -o -name "*.db" ")" ")"
        -o -iname "*.thm" -o -iname "*.ctg" -o -iname "*.info" ")")
}

# Depth of $2 below $1 (src/a → 1, src/a/b → 2)
dir_depth() {
    local rel="${2#"$1"}"
    local slashes="${rel//[!\/]/}"
    echo "${#slashes}"
}

# True (0) if the directory tree holds anything worth keeping: any file that is
# not system junk, anywhere below it, including inside protected directories
# such as .picasaoriginals or #recycle. Disposable caches are not looked into.
has_content() {
    local dir="$1"
    [ -n "$(find "$dir" "${FIND_DISPOSABLE_ARGS[@]}" -o -type f ! "${FIND_JUNK_ARGS[@]}" -print -quit 2>/dev/null)" ]
}

# Check if directory should be ignored
should_ignore_dir() {
    local dir="$1"
    local basename=$(basename "$dir")

    for exclude in "${EXCLUDE_DIRS[@]}"; do
        if [ "$basename" = "$exclude" ]; then
            return 0
        fi
    done
    return 1
}

# Find empty directories
find_empty_dirs() {
    local src_dir="$1"
    local min_depth="${2:-1}"

    # Find all directories (from deepest), excluding ignored
    find "$src_dir" "${FIND_PRUNE_ARGS[@]}" -o -type d -print | sort -r | while IFS= read -r dir; do
        # Skip main directory if min_depth > 0
        if [ "$min_depth" -gt 0 ] && [ "$dir" = "$src_dir" ]; then
            continue
        fi

        # Check depth
        if [ "$(dir_depth "$src_dir" "$dir")" -lt "$min_depth" ]; then
            continue
        fi

        # Skip ignored directories
        if should_ignore_dir "$dir"; then
            continue
        fi

        # Keep anything that holds real content (media, documents, sidecars,
        # Picasa originals, trash...). Only junk-only trees are candidates.
        if has_content "$dir"; then
            continue
        fi

        local file_count=$(find "$dir" -type f 2>/dev/null | wc -l)
        if [ "$file_count" -eq 0 ]; then
            echo "$dir|EMPTY|No files"
        else
            echo "$dir|NO_MEDIA|No multimedia files (only system files: $file_count)"
        fi
    done
}

# Remove empty directories
remove_empty_dirs() {
    local empty_list="$1"
    local dry_run="$2"
    local removed=0
    local failed=0
    local skipped=0
    local with_hidden=0

    echo ""
    if [ "$dry_run" = "yes" ]; then
        echo "=== PREVIEW MODE - directories will NOT be deleted ==="
    else
        echo "=== DELETING empty directories ==="
    fi
    echo ""

    while IFS='|' read -r dir status reason; do
        if [ "$dry_run" = "yes" ]; then
            echo "WILL BE DELETED: $dir"
            echo "  Reason: $reason"
            removed=$((removed + 1))
        else
            if rmdir "$dir" 2>/dev/null; then
                echo "DELETED: $dir"
                removed=$((removed + 1))
            else
                # Check if directory still exists
                if [ -d "$dir" ]; then
                    # Check what blocks deletion
                    local hidden_files=$(find "$dir" -maxdepth 1 -name ".*" -type f 2>/dev/null | wc -l)
                    local subdirs=$(find "$dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
                    local regular_files=$(find "$dir" -maxdepth 1 -type f ! -name ".*" 2>/dev/null | wc -l)

                    # Re-check right before deleting: only junk-only trees are touched
                    if ! has_content "$dir"; then
                        # Remove disposable cache directories (@eaDir, .thumbnails)
                        find "$dir" -mindepth 1 -maxdepth 1 -type d "${FIND_DISPOSABLE_ARGS[@]}" -exec rm -rf {} + 2>/dev/null

                        # Remove system junk files (Thumbs.db, .DS_Store, .picasa.ini, *.thm ...)
                        find "$dir" -maxdepth 1 -type f "${FIND_JUNK_ARGS[@]}" -delete 2>/dev/null

                        # Remove subdirectories left empty (incl. empty protected ones)
                        find "$dir" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null

                        # Try to remove directory again
                        if rmdir "$dir" 2>/dev/null; then
                            echo "DELETED: $dir"
                            if [ "$hidden_files" -gt 0 ] || [ "$subdirs" -gt 0 ]; then
                                echo "  (deleted system files and directories)"
                            fi
                            removed=$((removed + 1))
                            with_hidden=$((with_hidden + 1))
                        else
                            echo "ERROR: Cannot delete: $dir"
                            local remaining_files=$(find "$dir" -maxdepth 1 -type f 2>/dev/null | head -5)
                            if [ -n "$remaining_files" ]; then
                                echo "  Remaining files:"
                                echo "$remaining_files" | while read -r f; do
                                    echo "    - $(basename "$f")"
                                done
                            fi
                            failed=$((failed + 1))
                        fi
                    else
                        echo "ERROR: Cannot delete: $dir"
                        if [ "$hidden_files" -gt 0 ]; then
                            echo "  Hidden files ($hidden_files):"
                            find "$dir" -maxdepth 1 -name ".*" -type f 2>/dev/null | head -3 | while read -r f; do
                                echo "    - $(basename "$f")"
                            done
                            if [ "$hidden_files" -gt 3 ]; then
                                echo "    ... and $((hidden_files - 3)) more"
                            fi
                        fi
                        if [ "$subdirs" -gt 0 ]; then
                            echo "  Subdirectories ($subdirs):"
                            find "$dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -3 | while read -r d; do
                                echo "    - $(basename "$d")"
                            done
                            if [ "$subdirs" -gt 3 ]; then
                                echo "    ... and $((subdirs - 3)) more"
                            fi
                        fi
                        if [ "$regular_files" -gt 0 ]; then
                            echo "  Regular files ($regular_files):"
                            find "$dir" -maxdepth 1 -type f ! -name ".*" 2>/dev/null | head -3 | while read -r f; do
                                echo "    - $(basename "$f")"
                            done
                            if [ "$regular_files" -gt 3 ]; then
                                echo "    ... and $((regular_files - 3)) more"
                            fi
                        fi
                        failed=$((failed + 1))
                    fi
                else
                    # Directory no longer exists (was deleted by parent operation)
                    skipped=$((skipped + 1))
                fi
            fi
        fi
    done < "$empty_list"
    
    echo ""
    echo "======================================"
    echo "SUMMARY"
    echo "======================================"
    if [ "$dry_run" = "yes" ]; then
        printf "Directories to delete: %5d\n" "$removed"
        echo ""
        echo "To actually delete, run with --delete option"
    else
        printf "Deleted:               %5d directories\n" "$removed"
        if [ "$with_hidden" -gt 0 ]; then
            printf "  (including %d with hidden system files)\n" "$with_hidden"
        fi
        if [ $skipped -gt 0 ]; then
            printf "Skipped:              %5d directories (no longer exist)\n" "$skipped"
        fi
        if [ $failed -gt 0 ]; then
            printf "Errors:                  %5d directories\n" "$failed"

        fi
    fi
    echo "====================================="
}

# Main scanning function
scan_empty_dirs() {
    local src_dir="$1"
    local dry_run="$2"
    local min_depth="${3:-1}"

    echo "======================================"
    echo "Finding empty directories"
    echo "======================================"
    echo "Source directory:  $src_dir"
    echo "Minimum depth: $min_depth"
    if [ "$dry_run" = "yes" ]; then
        echo "Mode:              preview (dry-run)"
    else
        echo "Mode:              deletion (--delete)"
    fi
    echo ""

    # Check if directory exists
    if [ ! -d "$src_dir" ]; then
        echo "Error: Directory '$src_dir' does not exist"
        exit 1
    fi

    # Find empty directories
    echo "Searching directories..."
    local temp_list=$(mktemp)
    local temp_kept=$(mktemp)

    # Find directories with multimedia files (which will be KEPT)
    build_find_args

    find "$src_dir" "${FIND_PRUNE_ARGS[@]}" -o -type d -print | sort | while IFS= read -r dir; do
        # Skip main directory if min_depth > 0
        if [ "$min_depth" -gt 0 ] && [ "$dir" = "$src_dir" ]; then
            continue
        fi

        # Check depth
        if [ "$(dir_depth "$src_dir" "$dir")" -lt "$min_depth" ]; then
            continue
        fi

        # Skip ignored directories
        if should_ignore_dir "$dir"; then
            continue
        fi

        # Check if directory contains multimedia files
        local media_count=$(find "$dir" -maxdepth 1 -type f "${FIND_EXT_ARGS[@]}" 2>/dev/null | wc -l)

        if [ "$media_count" -gt 0 ]; then
            echo "$dir|$media_count" >> "$temp_kept"
        fi
    done

    # Find empty directories
    find_empty_dirs "$src_dir" "$min_depth" > "$temp_list"

    local empty_count=$(wc -l < "$temp_list")
    local kept_count=$(wc -l < "$temp_kept" 2>/dev/null || echo 0)

    if [ "$empty_count" -eq 0 ]; then
        echo ""
        echo "No empty directories found! 🎉"
        echo ""
        if [ "$kept_count" -gt 0 ]; then
            echo "Directories with multimedia files: $kept_count"
        fi
        rm -f "$temp_list" "$temp_kept"
        return 0
    fi

    echo "Found empty directories: $empty_count"
    if [ "$kept_count" -gt 0 ]; then
        echo "Directories with multimedia (kept): $kept_count"
    fi

    # Show statistics
    echo ""
    echo "Breakdown by type:"
    local empty_empty=$(grep -c "|EMPTY|" "$temp_list" 2>/dev/null | head -1)
    local empty_nomedia=$(grep -c "|NO_MEDIA|" "$temp_list" 2>/dev/null | head -1)
    empty_empty=${empty_empty:-0}
    empty_nomedia=${empty_nomedia:-0}

    if [ "$empty_empty" -gt 0 ]; then
        printf "  Completely empty:        %5d directories\n" "$empty_empty"
    fi
    if [ "$empty_nomedia" -gt 0 ]; then
        printf "  Only system files:   %5d directories\n" "$empty_nomedia"
    fi

    # Examples of empty directories (to be deleted)
    echo ""
    echo "Examples of directories TO DELETE (first 10):"
    head -10 "$temp_list" | while IFS='|' read -r dir status reason; do
        echo "  $dir"
        echo "    → $reason"
    done

    if [ "$empty_count" -gt 10 ]; then
        echo "  ... i $((empty_count - 10)) more"
    fi

    # Examples of directories with multimedia (which will NOT be deleted)
    if [ "$kept_count" -gt 0 ]; then
        echo ""
        echo "Examples of KEPT directories (with multimedia, first 20):"
        head -20 "$temp_kept" | while IFS='|' read -r dir count; do
            echo "  $dir"
            echo "    → Contains $count multimedia files"
        done

        if [ "$kept_count" -gt 20 ]; then
            echo "  ... i $((kept_count - 20)) more"
        fi
    fi

    # Remove directories
    remove_empty_dirs "$temp_list" "$dry_run"

    # Cleanup
    rm -f "$temp_list" "$temp_kept"
}

# ====================================
# MAIN
# ====================================

main() {
    local src_dir=""
    local dry_run="yes"
    local min_depth="1"

    # Check if help requested
    if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
        show_help
        exit 0
    fi

    # Parse options
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run)
                dry_run="yes"
                shift
                ;;
            --delete)
                dry_run="no"
                shift
                ;;
            --min-depth=*)
                min_depth="${1#*=}"
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                if [ -z "$src_dir" ]; then
                    src_dir="$1"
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
    if [ -z "$src_dir" ]; then
        echo "Error: Source directory is required"
        echo ""
        show_help
        exit 1
    fi

    # Validate min_depth
    if ! [[ "$min_depth" =~ ^[0-9]+$ ]]; then
        echo "Error: --min-depth must be an integer"
        exit 1
    fi

    # Scanning
    # Strip trailing slashes ("./src/" → "./src") so depth and root checks work
    while [ "${#src_dir}" -gt 1 ] && [ "${src_dir%/}" != "$src_dir" ]; do
        src_dir="${src_dir%/}"
    done

    scan_empty_dirs "$src_dir" "$dry_run" "$min_depth"

    echo ""
    echo "Completed"
}

# Run main function
main "$@"
