# Changelog

## Unreleased

### compress_videos.sh
- New: compresses large camera videos to H.265 on the Intel GPU (ffmpeg in a
  Docker image of a fixed version) before they go into the archive.
  Resolution, frame rate, metadata and file date stay as recorded; the result
  must get the same archive name and be at least 10% smaller. Preview by
  default; originals are kept in `done/`.

## 3.7 — December 2026

### manage_images.sh
- Sorts photos and videos into `YYYY/MM/DD` using EXIF, file names (phones,
  WhatsApp, Signal, Facebook, screenshots, camera apps), XMP sidecars and
  folder paths.
- Preview by default: `log_planned_changes.log` lists every planned move,
  rename and removed duplicate before anything changes.
- Copy and move check every file (MD5 of source and copy) before a source is
  removed; identical files are stored once.
- Video time per file: UTC from phones, local time from cameras that store it
  (e.g. Nikon); the file name and modification time are used as evidence.
- Damaged and empty files are held back and listed in the summary.
- Parallel analysis and copy (`--jobs=auto`).
- `--ignoreFile` skips files or folders by path; `--keepSourceTag` labels
  files from messengers in their name.
- Photo, video and RAW formats, including Panasonic `.rw2`.
- ExifTool is downloaded on first run and installed only if its SHA-256
  matches the one published by exiftool.org.

### extract_damaged.sh
- Scans an archive and moves damaged files to a folder outside it, with a
  report of the kind of damage. Preview by default; a file moved by mistake
  goes back with `manage_images.sh`.

### remove_empty_dirs.sh
- Removes the empty folders left after a move. Preview by default.
