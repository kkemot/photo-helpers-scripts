# Detailed Documentation

Complete reference for both scripts in the Photo and Video Organization Toolkit.

## Table of Contents

- [manage_images.sh](#manage_imagesh)
- [remove_empty_dirs.sh](#remove_empty_dirsh)
- [extract_damaged.sh](#extract_damagedsh)
- [fix_video_times.sh](#fix_video_timessh)
- [Processing Workflows](#processing-workflows)
- [Testing Guide](#testing-guide)
- [Troubleshooting](#troubleshooting)
- [Performance Notes](#performance-notes)

---

## manage_images.sh

Organizes photo and video files into a YYYY/MM/DD directory structure based on EXIF metadata and filename patterns.

### Features

- Extracts dates from EXIF metadata (DateTimeOriginal, CreateDate, MediaCreateDate, etc.)
- Parses dates from filenames when EXIF is missing or invalid
- Writes dates parsed from filenames into EXIF of the copied/moved file (never the source, never in dry-run)
- Validates dates (rejects common errors like 1970-01-01)
- Handles duplicate files using MD5 checksums
- Supports both images and videos (25+ formats)
- Generates detailed logs for all operations
- Dry-run mode for safe testing
- Real-time progress display
- Copy or move operations

### Installation

```bash
chmod +x manage_images.sh
```

ExifTool is auto-downloaded into the `Image-ExifTool/` directory on first run
if missing (set `NO_AUTO_DOWNLOAD=1` to disable). A pre-existing system
`exiftool` on `$PATH` is also accepted by `test_manage_images.sh` if the
bundled binary is absent.

### Syntax

```bash
./manage_images.sh [OPTIONS] <source_directory> <target_directory>
```

### Options

| Option | Description |
|--------|-------------|
| `--limit=N` | Process only first N files (useful for testing) |
| `--task=ACTION` | Action: `copy` or `move` (default: dry-run) |
| `--min-year=YYYY` | Minimum valid year for dates (default: 1990) |
| `--no-fallback-date` | Don't use system file modification date as fallback |
| `--ignoreFile=P1,P2` | Skip files whose full path contains any of the given substrings (comma-separated). Matched before EXIF analysis — ignored files are not copied/moved and are logged to `log_ignored_files.log`. Matching is **case-sensitive** and strips leading/trailing spaces from each pattern. Example: `--ignoreFile=Screenshot_,Paint_,WhatsApp`. By default the script also skips Synology photo cache thumbnails matching `SYNOPHOTO_THUMB_`. |
| `--keepSourceTag` | Append a source label (`_WhatsApp`, `_Signal`, `_Screenshot`, etc.) to the generated filename for known source types. Files with no matching rule stay plain `IMG_`/`VID_`. Rules are defined in `SOURCE_TAG_RULES` at the top of the script. |
| `-h, --help` | Display help message |

### Usage Examples

```bash
# Test run - analyze only, no changes
./manage_images.sh ./photos ./organized

# Test with limited files
./manage_images.sh --limit=10 ./photos ./organized

# Copy files (keeps originals)
./manage_images.sh --task=copy ./photos ./organized

# Move files (removes originals)
./manage_images.sh --task=move ./photos ./organized

# Process only photos from year 2000 onwards
./manage_images.sh --task=copy --min-year=2000 ./photos ./organized

# Exclude files without valid EXIF dates
./manage_images.sh --task=copy --no-fallback-date ./photos ./organized

# Skip screenshots and screen-capture files (case-sensitive substring match on full path)
./manage_images.sh --task=copy --ignoreFile=Screenshot_,Paint_ ./photos ./organized

# Combine: skip screenshots and only process files with EXIF dates from 2010+
./manage_images.sh --task=copy --min-year=2010 --no-fallback-date --ignoreFile=Screenshot_,Paint_ ./photos ./organized

# Label social media files with source tag in filename
./manage_images.sh --task=copy --keepSourceTag ./photos ./organized

# Full production run: skip screenshots, label social media, logs to /var/log
LOG_DIR=/var/log/photos ./manage_images.sh --task=move \
  --ignoreFile=Screenshot_,Paint_ \
  --keepSourceTag \
  /volume1/IMPORTER /volume1/photo/ARCHIWUM
```

### Date Source Priority

> Diagrams of the whole process (date lookup and safe copy/move) are in
> [README → How It Works](README.md#how-it-works).

The script attempts to extract dates from multiple sources in this order:

1. DateTimeOriginal (most reliable - original photo capture time)
2. CreateDate (file creation time in EXIF)
3. MediaCreateDate (for video files)
4. TrackCreateDate (alternative video date field)
5. ModifyDate (last modification time in EXIF)
6. Filename Parsing — patterns are tried in this exact order (first match wins):
   1. `FB_IMG_/FB_VID_<unix_ts>` — Facebook shared media (`FB_IMG_1697376732123.jpg`)
   2. `YYYYMMDD_HHMMSS` — Android / Samsung / Pixel (`IMG_`, `VID_`, `PXL_`, `MVIMG_`, `PANO_`, ...)
   3. `YYYYMMDD.HHMMSS` — dot-separated time (`IMG_20231015.143022.jpg`)
   4. `YYYYMMDD-HHMMSS` — Android screenshots (`Screenshot_YYYYMMDD-HHMMSS`)
   5. `YYYY-MM-DD_HH-MM-SS` — some export tools (`photo_2023-10-15_14-30-22.jpg`)
   6. `YYYY-MM-DD-HH-MM-SS` — DYTCamera and similar (`2024-11-21-19-21-29-b09d0.jpg`)
   7. `YYYY-MM-DD-HHMMSS` — Signal messenger (`signal-2023-10-15-143022.jpg`)
   8. `YYYYMMDD` (date only, time = 00:00:00) — WhatsApp (`IMG-20231015-WA0001.jpg`).
      The 8-digit run must be bounded by non-digits (regex anchor added in v3.1)
      so that contiguous strings like `IMG_20231015143022.jpg` (14 digits) are
      NOT mis-parsed as a date.
   - All extracted dates are validated (min_year, valid calendar date, not
     in the future). In copy/move mode the date is written to
     `DateTimeOriginal` + `CreateDate` of the DESTINATION file only (logged
     to `log_exif_updates.log`). The source file is never modified, and
     dry-run writes nothing.
7. XMP sidecar file (`filename.xmp` alongside the photo — Adobe, Lightroom, Darktable)
8. Directory path (`YYYY/MM/DD` in path — day-level precision, time = 00:00:00)
9. FileModifyDate (least reliable - system file modification date)

**Videos (MP4/MOV):** the QuickTime dates (CreateDate, MediaCreateDate,
TrackCreateDate, ModifyDate) are read as stored and then interpreted per file
(since 3.7): kept as local time when the camera maker stores local time or
when the file's modification time matches the value as local time, otherwise
converted from UTC. The date source in the statistics shows which rule was
used: `CreateDate (UTC)` or `CreateDate (local)`. Diagram:
[README → Video time](README.md#video-time-utc-or-local).

### Processing Flow - File with Valid EXIF Date

```
Input: /photos/vacation.jpg
  |
  v
[Read EXIF Metadata]
  DateTimeOriginal: 2023-07-15 14:30:45
  |
  v
[Validate Date]
  Year >= 1990: YES
  Year <= Current: YES
  |
  v
[Generate Target Path]
  |
  v
Output: /organized/2023/07/15/IMG_20230715_143045.jpg
Result: COPY or MOVE
```

### Processing Flow - File without EXIF Date (Filename Parsing)

```
Input: /photos/DYTCamera/2024/11/2024-11-21-19-21-29-50d99.jpg
  |
  v
[Read EXIF Metadata]
  All dates empty or invalid
  |
  v
[Parse Filename]
  Matched pattern: YYYY-MM-DD-HH-MM-SS (DYTCamera format)
  Extracted: 2024-11-21 19:21:29
  |
  v
[Validate Parsed Date]
  Year >= 1990: YES
  Year <= Current: YES
  |
  v
[Write Date to EXIF]
  DateTimeOriginal = 2024:11:21 19:21:29
  Logged: log_exif_updates.log
  |
  v
[Generate Target Path]
  |
  v
Output: /organized/2024/11/21/IMG_20241121_192129.jpg
Result: COPY or MOVE
```

### Processing Flow - File without Valid Date

```
Input: /photos/unknown.jpg
  |
  v
[Read EXIF Metadata]
  All EXIF dates empty or invalid
  |
  v
[Parse Filename]
  No date pattern recognized
  |
  v
[Fallback Decision]
  --no-fallback-date flag set?
  YES: SKIP file
  NO: Use FileModifyDate (with warning)
  |
  v
Status: SKIP or FileModifyDate (unreliable)
Logged: log_rejected_dates.log
```

### Output Directory Structure

```
target_directory/
├── 2023/
│   ├── 01/
│   │   ├── 15/
│   │   │   ├── IMG_20230115_093045.jpg
│   │   │   ├── IMG_20230115_143022.jpg
│   │   │   └── VID_20230115_180530.mp4
│   │   └── 28/
│   │       └── IMG_20230128_120000.jpg
│   ├── 07/
│   │   └── 04/
│   │       └── IMG_20230704_160000.jpg
│   └── 12/
│       └── 25/
│           └── IMG_20231225_140000.jpg
└── 2024/
    └── 12/
        └── 25/
            └── IMG_20241225_090000.jpg
```

### Log Files Generated

| File | Purpose |
|------|---------|
| `log_processed_files.log` | Successfully copied/moved files |
| `log_skipped_files.log` | Files skipped (duplicates by MD5) |
| `log_failed_files.log` | Files that could not be processed |
| `log_removed_duplicates.log` | Source files removed in move mode |
| `log_rejected_dates.log` | Files with invalid or missing dates |
| `log_exif_updates.log` | Files where dates written to EXIF |
| `log_ignored_files.log` | Files skipped due to `--ignoreFile` pattern match (not copied/moved) |
| `log_damaged_files.log` | Damaged/unreadable files held back in the source (see Copy Safety) |

### Duplicate Handling

The script uses MD5 checksums to detect duplicate files:

- If target file exists with identical content (same MD5): SKIP
- If target file exists but content differs: Rename with suffix `_1`, `_2`, etc.
- In move mode: Source duplicates automatically removed after verification
- A file whose checksum cannot be computed (unreadable) is NEVER considered a
  duplicate: it stays where it is and is reported as an error.

### Copy Safety

Two photos taken in the same second, or a damaged copy of a photo, can never
replace a photo that is already in the collection:

1. **Never overwrite.** A file gets its final name through a hard link (atomic,
   fails if the name exists) or `mv -n` on file systems without hard links.
   If the name was taken in the meantime, the next free `_N` name is used.
2. **Verified copies.** Every copy is written to a hidden staging file
   (`.manage_images_staging_*`) next to its destination, and its MD5 must equal
   the source before it gets its final name. In move mode the source is
   deleted only after that. A move within one file system is a rename (the
   data is not rewritten) and needs no copy.
3. **Damaged files are held back.** Files that are empty, unreadable, or that
   ExifTool reports as broken (`File format error`, `JPEG format error`,
   truncated/corrupted data), and files whose content is not a photo or video
   at all (e.g. a ".jpg" that is really MP3 data or text, by MIME type) stay in
   the source and are listed in `log_damaged_files.log`. `--allow-damaged`
   turns this off.
   Harmless warnings do not hold a file back, because the picture or video
   data is intact: warnings ExifTool marks as `[minor]`, a broken Epson
   PrintIM block (`Bad PrintIM size`, written by some cameras), and unknown
   bytes after a complete video (`Unknown trailer with truncated '...'`). A
   video whose media data is cut off (`Truncated 'mdat' data`, or an unknown
   trailer that is a cut-off `'mdat'`) is still held back.
   Limits: ExifTool reads metadata, it does not decode the image. Flipped bits
   inside the picture data, or a file cut off near its very end, are not
   detected.
4. **Extension case.** New files always get a lower-case extension
   (`IMG_..._HHMMSS.jpg`, also from `.JPG`). When checking names and
   duplicates, an existing `IMG_x.JPG` (older run, other tool) counts as the
   same name as `IMG_x.jpg`, so the same photo is never stored twice and
   existing files are not renamed.
5. **Any file name.** Internal work files use the 0x1F separator, so names
   containing `|` (or spaces, quotes) are processed normally.
6. **Interrupted runs.** Staging files are removed when the script exits
   (also on Ctrl+C), are never scanned as photos, and a leftover one is
   removed on the next run. The source is untouched until its copy is verified.

### Supported Formats

**Images:** jpg, jpeg, png, gif, bmp, tiff, tif, raw, cr2, nef, arw, rw2, dng, heic, heif, webp

**Videos:** mp4, mov, avi, mkv, wmv, flv, webm, m4v, mpg, mpeg, 3gp, mts, m2ts

---

## remove_empty_dirs.sh

Finds and removes empty directories left after file organization operations.

### Features

- Identifies truly empty directories (no files at all)
- Identifies directories with only system files (no multimedia)
- Removes hidden system files (.ini, .db, .DS_Store, thumbnails)
- Removes system subdirectories (@eaDir, .thumbnails, etc.)
- Supports preview mode (dry-run)
- Detailed status reporting
- Configurable directory depth

### Installation

```bash
chmod +x remove_empty_dirs.sh
```

### Syntax

```bash
./remove_empty_dirs.sh [OPTIONS] <source_directory>
```

### Options

| Option | Description |
|--------|-------------|
| `--dry-run` | Preview mode - shows what will be deleted (default) |
| `--delete` | Actually delete empty directories |
| `--min-depth=N` | Minimum directory depth to scan (default: 1) |
| `-h, --help` | Display help message |

### Usage Examples

```bash
# Preview mode - what will be deleted
./remove_empty_dirs.sh ./photos

# Actual deletion
./remove_empty_dirs.sh --delete ./photos

# Delete only at depth 2 or more (keep top-level structure)
./remove_empty_dirs.sh --delete --min-depth=2 ./photos

# Help
./remove_empty_dirs.sh --help
```

### What Gets Deleted

1. Completely empty directories (no files)
2. Directories containing only system junk:
   - Files: Thumbs.db, ehthumbs.db, desktop.ini, .DS_Store, .picasa.ini,
     hidden .ini/.db files, *.thm, *.ctg, *.info
   - Thumbnail cache directories: @eaDir, .thumbnails (deleted with contents)

### What Gets Preserved

- Any directory containing any non-junk file anywhere below it (images,
  videos, documents, .xmp sidecars, ...)
- Directories containing .picasaoriginals (original photos), #recycle /
  @Recycle (trash), @tmp, .synology or Picasa with files inside — these are
  never deleted; only empty ones are removed
- Directories at depth less than --min-depth

### Processing Flow - Directory Analysis

```
Directory: /photos/2023/01/vacation
  |
  v
[Check for multimedia files]
  Images or videos found?
  YES: KEEP (preserve entire directory tree)
  NO: Continue analysis
  |
  v
[Check for files]
  Any files at all?
  NO: EMPTY - mark for deletion
  YES: Check file types
  |
  v
[Analyze file types]
  Only system files?
  YES: NO_MEDIA - mark for deletion
  NO: KEEP (has user files)
  |
  v
Status: KEEP or DELETE
```

### Deletion Process

1. Lists all empty directories (sorted deepest-first)
2. Removes hidden system files first
3. Removes system subdirectories
4. Uses `rmdir` (fails if directory not empty)
5. Reports failures with reasons

### Example Output - Preview Mode

```
======================================
Finding empty directories
======================================
Source directory:  ./photos
Minimum depth: 1
Mode:              preview (dry-run)

Searching directories...
Found empty directories: 23
Directories with multimedia (kept): 156

Breakdown by type:
  Completely empty:              8 directories
  Only system files:            15 directories

Examples of directories TO DELETE (first 10):
  ./photos/2023/01/15/temp
    → No files
  ./photos/2023/02/old_backups
    → No multimedia files (only system files: 2)
  ...

Examples of KEPT directories (with multimedia, first 20):
  ./photos/2023/01/15/vacation
    → Contains 42 multimedia files
  ./photos/2023/01/16/family
    → Contains 15 multimedia files
  ...

======================================
SUMMARY
======================================
Directories to delete: 23

To actually delete, run with --delete option
======================================
```

### Example Output - Delete Mode

```
======================================
DELETING empty directories
======================================

DELETED: ./photos/2023/01/15/temp
  Reason: No files
DELETED: ./photos/2023/02/old_backups
  (deleted system files and directories)
ERROR: Cannot delete: ./photos/2023/03/mixed
  Contains subdirectories (e.g. subdir)

======================================
SUMMARY
======================================
Deleted:                  22 directories
  (including 8 with hidden system files)
Skipped:                   0 directories
Errors:                    1 directories
======================================
```

### Ignored Directories

These directories and system files are detected and preserved or ignored:

- @eaDir (Synology metadata)
- .picasaoriginals (Google Picasa)
- Picasa (Google Picasa)
- .thumbnails (Linux thumbnails)
- #recycle (Synology recycle)
- @Recycle (Windows recycle)
- .synology (Synology system)
- @tmp (Temporary)
- .DS_Store (macOS metadata)
- desktop.ini (Windows metadata)
- ehthumbs.db (Windows thumbnail cache)
- Thumbs.db (Windows metadata)

---

## extract_damaged.sh

Moves damaged files out of an archive into a separate folder outside it.
Diagram: [README → Moving damaged files](README.md#moving-damaged-files-out-of-the-archive).

```bash
./extract_damaged.sh [--apply] [--jobs=N|auto] [--from-log=FILE] ARCHIVE DAMAGED_DIR
```

| Option | Meaning |
|---|---|
| (none) | Preview: what would be moved, counts by kind of damage; nothing moved |
| `--apply` | Move the damaged files out |
| `--jobs=N\|auto` | Parallel EXIF reading during the scan |
| `--from-log=FILE` | Use `log_damaged_files.log` of an earlier preview of ARCHIVE instead of scanning again |

How it works:

1. **Detection** is not its own: it runs `manage_images.sh` in preview mode on
   ARCHIVE onto itself and reads `log_damaged_files.log`. Both scripts always
   agree on what is damaged.
2. Each damaged file is copied to `DAMAGED_DIR/<same relative path>`; the copy
   is verified (MD5) and only then the file is removed from the archive. A name
   already used in DAMAGED_DIR gets `_1`, `_2`; nothing is overwritten.
3. A file changed after the scan (newer than the damage list) is left alone.
4. Report `DAMAGED_DIR/extract_<date>.log`: one line per file
   (`EXTRACTED | kind | size | md5 | reason | from -> to`) and a summary by
   kind of damage. The preview writes the same report to
   `logs/extract_damaged_<date>/report.log`.
5. **Undo** is the ordinary move:
   `manage_images.sh --task=move --allow-damaged DAMAGED_DIR ARCHIVE`
   (dates come from the file names, as for any file without EXIF).

DAMAGED_DIR must be outside ARCHIVE (otherwise the next scan finds the same
files again); the script refuses to run otherwise.

---

## fix_video_times.sh

One-off fix for archives made by versions before 3.2, which named phone
videos with the UTC time. Diagram:
[README → Upgrading from a version before 3.2](README.md#upgrading-from-a-version-before-32-videos).

```bash
./fix_video_times.sh SOURCE ARCHIVE            # preview
./fix_video_times.sh SOURCE ARCHIVE --apply    # rename
```

For every video in SOURCE whose UTC and local time differ, it looks in
ARCHIVE for the name an old version gave it (UTC time, UTC day folder). Only
a file with the same size and MD5 is renamed to the local-time name (moving
to the right day folder if needed). Nothing is deleted or overwritten; a
taken name is reported and skipped. Log: `logs/fix_video_times_<date>.log`.

Videos whose source is gone are fixed by organizing the archive in place:
`manage_images.sh --task=move ARCHIVE/YEAR ARCHIVE` (preview first).

---

## Processing Workflows

### Complete Organization Workflow

```
Raw Photo Collection
  |
  v
[manage_images.sh --task=copy]
  - Reads EXIF dates
  - Parses filenames
  - Creates YYYY/MM/DD structure
  - Copies files to organized location
  |
  v
Organized Collection + Logs
  |
  v
[Review log files]
  - Verify processing results
  - Check for rejected dates
  - Identify failed files
  |
  v
[Optional: Verify duplicates]
  - Check log_skipped_files.log
  - Confirm MD5 handling
  |
  v
[remove_empty_dirs.sh --dry-run]
  - Preview empty directories
  - Verify what will be deleted
  |
  v
[remove_empty_dirs.sh --delete]
  - Remove empty directories
  - Clean up system files
  |
  v
Final Organized Collection
```

### Incremental Organization Workflow

```
Large Collection (thousands of files)
  |
  v
[Test with manage_images.sh --limit=10]
  - Quick validation
  - Verify processing logic
  |
  v
[Test with manage_images.sh --limit=100]
  - Check log file generation
  - Verify date extraction variety
  |
  v
[Review logs thoroughly]
  - Check rejected_dates.log
  - Verify EXIF updates
  - Confirm duplicate handling
  |
  v
[Run full manage_images.sh --task=copy]
  - Process all files
  - Generate comprehensive logs
  |
  v
[Run remove_empty_dirs.sh --delete]
  - Clean up source directories
  |
  v
[Full organization complete]
```

---

## Testing Guide

### Initial Safety Testing

Step 1: Analyze first 10 files
```bash
./manage_images.sh --limit=10 /path/to/source /path/to/test
```
Review output statistics and proposed structure.

Step 2: Copy first 10 files
```bash
./manage_images.sh --limit=10 --task=copy /path/to/source /path/to/test
```
Verify files appear in correct YYYY/MM/DD directories.

Step 3: Review all log files

Logs are saved in a timestamped subdirectory: `logs/YYYY_MM_DD_HH_MM_SS/`

```bash
# Find the latest log run
ls -lt logs/ | head -3

# Read logs from the latest run (adjust timestamp)
cat logs/$(ls -t logs/ | head -1)/log_processed_files.log
cat logs/$(ls -t logs/ | head -1)/log_rejected_dates.log
cat logs/$(ls -t logs/ | head -1)/log_exif_updates.log
cat logs/$(ls -t logs/ | head -1)/log_ignored_files.log
```

Step 4: Expand to 100 files
```bash
./manage_images.sh --limit=100 --task=copy /path/to/source /path/to/test
```
Check for patterns in rejected dates and EXIF updates.

Step 5: Inspect results
```bash
find /path/to/test -type f | head -20
tree /path/to/test  # if tree command available
```

Step 6: Full production run (after confirming above)
```bash
./manage_images.sh --task=copy /path/to/source /path/to/organized
```

Step 7: Clean up empty directories
```bash
./remove_empty_dirs.sh --dry-run /path/to/source
./remove_empty_dirs.sh --delete /path/to/source
```

### Validation Checklist

- Verify file count matches expectations
- Check date extraction sources in logs
- Confirm no data loss (same file count before/after)
- Verify MD5 duplicate handling
- Check for unexpected date rejections
- Confirm EXIF updates were applied
- Verify directory structure is correct YYYY/MM/DD

---

## Troubleshooting

### Issue: Many files show FileModifyDate source

Cause: Files lack EXIF dates or recognizable filename patterns.

Solution:
- Use `--no-fallback-date` to identify affected files
- Rename files to include date patterns: IMG_YYYYMMDD_HHMMSS.jpg
- Manually set EXIF dates on original files

### Issue: Files have wrong dates (1970, 1980)

Cause: Camera date was not set when photos taken.

Solution:
- Script auto-rejects dates before --min-year (default: 1990)
- Use filename patterns to provide correct dates
- Set --min-year lower if these dates are intentional

### Issue: Recently copied files have today's date

Cause: FileModifyDate was used as fallback.

Solution:
- If files have date in filename (IMG_20230415.jpg), script will extract it
- Use --no-fallback-date to force filename-only parsing
- Rename files with proper date patterns before organizing

### Issue: Duplicate files handled unexpectedly

Cause: MD5 checksum algorithm or copy behavior.

Solution:
- Check log_skipped_files.log for detected duplicates
- Verify MD5 matching is correct
- Review source and target paths for conflicts

### Issue: Empty directory not deleted

Cause: Contains hidden files, subdirectories, or multimedia files.

Solution:
- Run with --delete in preview first (no flag defaults to --dry-run)
- Check error message for what's blocking deletion
- Verify directory doesn't contain multimedia files
- Manually remove blocking files if necessary

### Issue: Script stops prematurely

Cause: Permission issues, disk space, or path problems.

Solution:
- Check file permissions on source and target
- Verify target directory has write permissions
- Ensure sufficient disk space
- Use absolute paths instead of relative paths
- Check script logs for specific errors

---

## Performance Notes

### Processing Speed

- EXIF reading: ~1 file per second
- File copying: ~5-10 MB/second (depends on storage speed)
- Large batches (5000+ files): 1-2 hours typical
- SSD storage: ~2x faster than HDD

### Optimization Tips

- Use faster storage (SSD) if possible
- Disable filesystem-specific features (SMR, compression)
- Close other applications during processing
- Use NAS local paths instead of remote mounts
- Process in multiple smaller batches if needed

### Resource Usage

- Memory: ~50-100 MB (manageable on all systems)
- CPU: Single-threaded, ~20-40% utilization
- Disk I/O: Primary bottleneck on HDDs
- Network (if remote): Significant impact on speed

### Large Collection Handling

For collections with 100,000+ files:

1. Split into logical groups (by year, camera, etc.)
2. Process each group separately (sequential processing)
3. Merge organized directories afterward

Note: one run already uses all logical CPUs (`--jobs=auto`, the default), so
there is no need to start several instances. Two instances writing into the
same target directory are blocked by the lock file.

Example:
```bash
# Process year by year (sequential)
./manage_images.sh --task=copy photos_2020/ organized_2020/
./manage_images.sh --task=copy photos_2021/ organized_2021/
./manage_images.sh --task=copy photos_2022/ organized_2022/
```

---

## Additional Notes

### Date Validation

The script rejects dates with these criteria:
- Year < --min-year (default 1990)
- Year > current year
- Month < 1 or > 12
- Day < 1 or > 31
- Hour > 23, Minute > 59, Second > 59

### EXIF Tag Writing

When dates are written to EXIF (copy/move mode, date parsed from filename):
- DateTimeOriginal and CreateDate are set on the destination file only
- The copy is staged next to its destination, so MD5 duplicate detection on
  later runs compares files with identical EXIF
- File modification time is preserved (`exiftool -P`)
- The source file and dry-run mode are never affected

### Symlink Handling

The script:
- Follows symlinks
- Copies through symlinks (doesn't preserve link structure)
- Creates real files in target directory

### Case Sensitivity

File extensions are matched case-insensitively:
- .JPG, .jpg, .Jpg all recognized
- Works correctly on case-sensitive filesystems (Linux)
- Works correctly on case-insensitive filesystems (Windows, macOS)

---

## Version History

### Version 3.7 (December 2026) — video time zones, full preview
- **Fixed**: videos from cameras that store local time (e.g. Nikon, older
  Samsung phones) were shifted by 1-2 hours: every QuickTime date was
  converted from UTC. The stored time is now kept as local time when the
  camera maker is known to store local time or when the file's modification
  time matches it as local time; otherwise it is converted from UTC. The date
  source shows the rule (`CreateDate (UTC)` / `CreateDate (local)`).
- **New**: the preview (dry-run) decides for every file what `--task=move` /
  `--task=copy` would do and prints counts for photos and videos (move or
  rename, duplicate, already in place, damaged, no date); every planned move
  and duplicate is listed in `log_planned_changes.log`.
- The preview also lists files whose date comes from the file name
  (`DATE FROM NAME`): the date is written to EXIF first, so such a file can
  only then turn out identical to one in the target and count as a duplicate.
- The copy/move summary shows damaged files on their own line (photos and
  videos, "NOT copied/moved, left in source"), their reasons with counts,
  the first 5 with full paths and the path of `log_damaged_files.log`;
  "Errors" counts only other failures.
- **Fixed**: a phone video whose backup copy had its modification time
  shifted by an hour was taken for local time. A file name with the
  recording time (`VID_YYYYMMDD_HHMMSS`) that matches the stored value
  converted from UTC now decides: UTC. A name equal to the stored value
  (e.g. given by an old version) proves nothing and the other rules apply.
- **New**: `extract_damaged.sh` moves damaged files out of the archive to a
  separate folder (same relative path), with a report (size, MD5, kind of
  damage) and a preview by default. Detection is done by `manage_images.sh`;
  restoring is `manage_images.sh --task=move --allow-damaged`.
- **Fixed**: the removed-duplicate and skipped logs named the kept copy with
  the planned name (lower-case extension) instead of the file on disk.
- Tests: time zone rule (phone, local-time device, camera maker, no
  evidence), the preview plan matching the following move, and the kept-copy
  name in the logs.

### Version 3.6 (December 2026) — fewer false "damaged" files
- **Fixed**: photos and videos with harmless metadata warnings were held back
  as damaged: `[minor]` warnings, `Bad PrintIM size`, and unknown bytes after
  a complete video. On a real 122 000-file archive this was about 490 of 697
  "damaged" files. Videos with cut-off media data (`'mdat'`) are still held
  back.
- Tests: regression test with a real `Bad PrintIM size` JPEG and MP4 files
  with a trailer and with cut-off media data.
- Panasonic RAW `.rw2` added to the supported image formats.
- New `fix_video_times.sh`: one-time rename of videos that versions before
  3.2 archived with UTC time, so the next copy run does not duplicate them
  (see README → Upgrading from a version before 3.2).

### Version 3.5 (December 2026) — file names
- **Fixed**: files with `|` in their name or folder failed (it was the field
  separator of the internal work files); the separator is now 0x1F.
- **Fixed**: the same photo as `.JPG` and `.jpg` was stored twice. New files
  get a lower-case extension, and an existing `IMG_x.JPG` is recognised as the
  same name (identical content → skipped, other content → `_1`; an in-place
  move leaves it untouched).
- Damaged-file check also holds back files whose content is not a photo or
  video (MIME type, e.g. MP3 or text data with a `.jpg` extension).
- `test_regressions.sh`: tests for `|` in names and extension case
  (98 assertions).

### Version 3.4 (December 2026) — copy safety
- **Fixed (data loss)**: in move mode a source file was deleted as an "MD5
  duplicate" when neither it nor the existing destination file could be read
  (both checksums empty, so "equal"). An empty checksum now never matches.
- **Verified copies**: each copy is checked (MD5) before it gets its final
  name; a move deletes the source only after a verified copy (a move across
  file systems used to be `mv` = copy + delete without verification).
- **No overwrite**: files are placed with a hard link / `mv -n`, so an existing
  file can never be replaced, even if the name is taken by another program
  between the check and the write.
- **Damaged files held back**: empty, unreadable or broken files (ExifTool
  error / format-error warning) stay in the source, listed in
  `log_damaged_files.log`; new option `--allow-damaged`.
- Leftover staging files from an interrupted run are ignored and removed.
- Cost: every copied file is read twice for verification; copy of 1000 files
  with 6 jobs went from 4.5 s to ~7 s (see README Performance).
- `test_regressions.sh`: 5 new test groups (unreadable files, simulated
  corrupted copy, move across file systems, no-overwrite, damaged files,
  staging leftovers).

### Version 3.3 (December 2026) — performance
- **Batch EXIF reading** (`--exif-read=batch`, default): one ExifTool process
  reads a whole chunk of files instead of one process per file. The Perl
  startup (~0.1-0.3 s) was the dominant cost; analysis is now ~10x+ faster.
  `--exif-read=single` keeps the previous behaviour.
- **Persistent ExifTool for EXIF writes**: dates parsed from filenames are
  written through one `-stay_open` ExifTool process per worker.
- **Parallel workers** (`--jobs=N|auto`, default `auto` = logical CPUs):
  on 3 cores × 2 threads, 1000 files are copied 3.2x faster with 6 jobs than
  with 1 (Hyper-Threading adds ~30% over 3 jobs; 12 jobs is slower again).
  Analysis is split into N contiguous
  chunks (merged in the original order); copy/move is split by target
  folder, so workers never write into the same folder and name-collision
  handling (`_1`, `_2`, MD5 duplicates) stays deterministic. Output is
  identical to `--jobs=1` (verified by `test_regressions.sh`).
- Removed per-file `echo | sed | cut | tr` subprocesses from date parsing and
  path generation (pure bash parameter expansion).
- `test_regressions.sh`: new equivalence tests (single vs batch vs parallel),
  `--jobs=N` to run the whole suite in parallel mode, `--bench-configs` for a
  configuration comparison table, `--bench-only`.

### Version 3.2 (December 2026)
- **Fixed (data loss)**: `--task=move` with the target equal to (or inside)
  the source deleted files that were already in their final location, because
  a file was compared with itself and removed as an MD5 duplicate. Such files
  are now reported as "Already in place" and left untouched.
- **Fixed**: dry-run (and copy mode) modified source files by writing parsed
  filename dates into their EXIF. The date is now written only into the
  destination copy.
- **Fixed (data loss)**: `remove_empty_dirs.sh --delete` ran `rm -rf` on
  `.picasaoriginals`, `#recycle`, `@Recycle`, `@tmp` and `.synology`, deleting
  Picasa original photos and trash. Only thumbnail caches (`@eaDir`,
  `.thumbnails`) are deleted now; directories with any non-junk file are kept.
- **Fixed**: ExifTool auto-download — exiftool.org serves releases from
  SourceForge; the SourceForge URL is now used as a fallback.
- **Fixed**: video dates. QuickTime dates (MP4/MOV) are stored in UTC; they
  are now converted to local time (`-api QuickTimeUTC`), so videos land on
  the same day and hour as photos. *(Replaced in 3.7 by the per-file rule:
  cameras that store local time are no longer shifted.)*
- **Fixed**: date validation now rejects impossible dates (month 13, day 99,
  30 February, 00:00) and dates later than tomorrow.
- **Fixed**: paths containing a single quote broke file scanning (`eval`);
  find arguments are now passed as arrays in both scripts.
- **Fixed**: `--limit=N` is applied after `--ignoreFile` filtering.
- **Fixed**: WhatsApp / Messenger source tags match `-WA0001`-style and
  `received_123...` file names only (not paths like `Trip-WAles/`).
- **Added**: XMP sidecars (`photo.xmp` and `photo.jpg.xmp`) are copied/moved
  together with their photo.
- **Fixed**: `remove_empty_dirs.sh` with a trailing slash in the path
  skipped top-level directories.

### Version 3.1 (June 2026)
- **Auto-download of ExifTool**: when `Image-ExifTool/exiftool` is missing,
  `check_exiftool` now triggers `download_exiftool` which fetches the latest
  release from `https://exiftool.org`, extracts it, verifies it executes,
  and installs it next to the script. Opt-out via `NO_AUTO_DOWNLOAD=1`.
  Requires `curl` or `wget` and `tar`.
- **Performance: single exiftool call per file** (replaces 8 separate
  invocations). `extract_exif_dates` requests all relevant tags
  (`DateTimeOriginal`, `CreateDate`, `MediaCreateDate`, `TrackCreateDate`,
  `ModifyDate`, and three `SubSec*`) in one `-T`-separated batch. Roughly
  8× speedup on EXIF analysis — confirmed by integration test (~2 files/s
  on commodity hardware vs ~0.25 files/s before).
- **Fixed**: hardcoded `./Image-ExifTool/exiftool` in `write_exif_date`
  replaced with `$EXIFTOOL`. Previously, EXIF write-back of filename-parsed
  dates silently failed when the script was run from a directory other than
  its own location.
- **Fixed**: pattern 8 (date-only `YYYYMMDD` parser) is now anchored by
  non-digit boundaries: `(^|[^0-9])([0-9]{8})($|[^0-9])`. Previously a
  filename like `IMG_20231015143022.jpg` (14 contiguous digits) would
  greedily match the first 8 as a date and lose the time portion.
- **Removed dead code**: `get_exif_date()` (~100 lines, never called) and a
  stray `rm -f "$temp_exif_output"` referencing an uninitialised variable.
- **Added**: `test_manage_images.sh` — integration smoke test with 500
  synthetic files across 23 categories, 12 assertions, ~5 min runtime.
  See README → Testing.

### Version 3.0 (May 2026)
- Added `--ignoreFile` option to skip files by path pattern (before EXIF analysis)
- Added `--keepSourceTag` option with configurable `SOURCE_TAG_RULES` table
- Built-in source types: Screenshot, WhatsApp, Signal, Telegram, Messenger, Viber, Facebook, Wiadomosci, Paint
- Extended filename date parsing: Signal (`YYYY-MM-DD-HHMMSS`), WhatsApp date-only (`YYYYMMDD`), dash-separated (`YYYY-MM-DD_HH-MM-SS`)
- Added XMP sidecar file support (Adobe, Lightroom, Darktable)
- Added directory path date fallback (`YYYY/MM/DD` in path)
- Fixed dead code in filename parser (Pattern 2 was unreachable)
- Logs now saved to timestamped subdirectory `logs/YYYY_MM_DD_HH_MM_SS/`

### Version 2.0 (December 2025)
- Added remove_empty_dirs.sh utility
- Enhanced documentation structure
- Improved error messages
- Better handling of system files

### Version 1.0 (Original)
- Initial manage_images.sh release
- Core EXIF and filename parsing
- Duplicate detection via MD5
- Log file generation
