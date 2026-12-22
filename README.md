# Photo and Video Organization Toolkit

[![tests](https://github.com/kkemot/photo-helpers-scripts/actions/workflows/tests.yml/badge.svg)](https://github.com/kkemot/photo-helpers-scripts/actions/workflows/tests.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Bash scripts that sort photos and videos into `YYYY/MM/DD` folders using EXIF,
file names and sidecars. Preview by default, verified copies, damaged-file
detection. Made for a Synology NAS, runs on any Linux.

## Before and after

A real run (`--task=copy --keepSourceTag`):

```
BEFORE                                     AFTER
Camera/                                    Archive/2024/
  IMG_20240615_143022.jpg                    06/15/IMG_20240615_143022.jpg
  IMG_20240615_143022 (1).jpg  (same file)   06/15/VID_20240615_150102.mp4
  VID_20240615_150102.mp4                    06/16/IMG_20240616_000000_WhatsApp.jpg
  WhatsApp Images/IMG-20240616-WA0004.jpg    06/17/IMG_20240617_101500_Signal.jpg
  Signal/signal-2024-06-17-101500.jpg        07/02/IMG_20240702_091500.jpg
  DSC_0042.JPG  (EXIF: 2024-07-02 09:15)
```

The identical copy is stored once, the messenger files keep their source in
the name, and the camera photo gets its date from EXIF.

## Safe by default

- **Preview first.** Without `--task` nothing changes; the run writes
  `log_planned_changes.log` with every planned move, rename and duplicate.
- **Verified copies.** Each file is compared with its copy (MD5) before a
  source is removed in move mode. Identical files are stored once.
- **Damaged files are held back** and listed in the summary, never copied
  into the archive. `extract_damaged.sh` moves them out of an existing archive.
- **Verified ExifTool.** It is downloaded on first run and installed only if
  its SHA-256 matches the one published by exiftool.org.

## Quick start

```bash
curl -fsSLO https://raw.githubusercontent.com/kkemot/photo-helpers-scripts/main/manage_images.sh
bash manage_images.sh /path/to/photos /path/to/archive               # preview, changes nothing
bash manage_images.sh --task=copy /path/to/photos /path/to/archive   # copy and sort
```

Other ways to get the scripts: [Installation](#installation).

## Tested on

| System | Bash | ExifTool |
|---|---|---|
| Synology DSM 7.4 (x86-64), Task Scheduler | 4.4 | 13.43 |
| Ubuntu (GitHub Actions, every push) | 5.2 | latest |
| Ubuntu in WSL2 | 5.3 | 13.69 |

## Compared with Phockup

[Phockup](https://github.com/ivandokov/phockup) is a mature, cross-platform
Python tool with the same goal. This toolkit is an out-of-the-box
alternative for a NAS:

| | Phockup | This toolkit |
|---|---|---|
| Needs | Python 3 and ExifTool (or Docker, snap, Homebrew) | only `bash`; ExifTool is downloaded on first run |
| Default run | copies files (`--dry-run` to preview) | preview, nothing changes |
| Dates from file names | one custom `--regex` | built in: phones, WhatsApp, Signal, Facebook, screenshots, camera apps |
| Video time | as stored in the file (shifted only by a `TimeZone` tag) | UTC from phones, local time from cameras, per file |
| Damaged files | no separate check | held back and reported |
| Synology | via Docker | runs directly from the Task Scheduler |

Choose Phockup for Windows or macOS, or a Docker setup; choose this toolkit
for a NAS archive fed by phones and messengers.

## Overview

This toolkit contains these utilities:

1. **manage_images.sh** - Organizes photo and video files into a YYYY/MM/DD directory structure
2. **remove_empty_dirs.sh** - Cleans up empty directories left after file organization
3. **extract_damaged.sh** - Moves damaged files out of an archive into a separate folder, with a report
4. **compress_videos.sh** - Compresses large camera videos to H.265 before they go into the archive, keeping their metadata

For detailed information on how each script works, functionality, and troubleshooting, see [DETAILS.md](DETAILS.md).

## How It Works

```text
Source folder  →  1. Scan  →  2. Analyze (find dates)  →  3. Copy / move  →  YYYY/MM/DD/
```

```mermaid
flowchart LR
    SRC[("📁 Source folder<br/>photos and videos")]
    SCAN["<b>1. Scan</b><br/>finds photos and videos<br/>skips thumbnails and --ignoreFile"]
    ANALYZE["<b>2. Analyze</b><br/>finds the date of every file"]
    MODE{"--task?"}
    REPORT["<b>Dry-run report</b><br/>shows the plan<br/>nothing is changed"]
    PROC["<b>3. Copy or move</b><br/>verified, never overwrites"]
    OUT[("📁 Organized folder<br/>2023/10/15/IMG_20231015_143022.jpg")]
    LOGS["📄 Logs<br/>what happened to each file and why"]

    SRC --> SCAN --> ANALYZE --> MODE
    MODE -- "not given (default)" --> REPORT
    MODE -- "copy / move" --> PROC --> OUT
    ANALYZE -. "damaged, no date" .-> LOGS
    PROC -. "copied, duplicates, errors" .-> LOGS

    classDef step fill:#e7f1ff,stroke:#3b82f6,color:#111
    classDef safe fill:#dcfce7,stroke:#16a34a,color:#111
    classDef store fill:#f3f4f6,stroke:#6b7280,color:#111
    class SCAN,ANALYZE,PROC step
    class REPORT safe
    class SRC,OUT,LOGS store
```

Without `--task` the script only analyzes and prints a report — **nothing is
changed**. Run it like that first.

### Step 2 — how the date of a file is found

The first source that gives a valid date wins (a real calendar date, not
before `--min-year`, not in the future):

```mermaid
flowchart TD
    F(["Photo or video"]) --> D{"Readable and<br/>not damaged?"}
    D -- "no" --> HOLD["⛔ <b>Held back</b><br/>stays in the source<br/>log_damaged_files.log"]
    D -- "yes" --> E{"Date in the photo/video metadata?<br/><small>DateTimeOriginal → CreateDate →<br/>MediaCreateDate → TrackCreateDate → ModifyDate</small>"}
    E -- "yes" --> OK
    E -- "no" --> N{"Date in the file name?<br/><small>IMG_20231015_143022.jpg, FB_IMG_…,<br/>signal-2023-10-15-…, IMG-20231015-WA…</small>"}
    N -- "yes" --> OKN["✅ <b>Date from the file name</b><br/>also written into EXIF of the copy"]
    N -- "no" --> X{"XMP sidecar<br/>with a date?"}
    X -- "yes" --> OK
    X -- "no" --> P{"Date in the folder path?<br/><small>…/2023/10/15/…</small>"}
    P -- "yes" --> OK
    P -- "no" --> M{"File date allowed?<br/><small>default yes,<br/>off with --no-fallback-date</small>"}
    M -- "yes" --> OKM["⚠️ <b>File modification date</b><br/>least reliable, noted in the log"]
    M -- "no" --> NONE["⛔ <b>No date</b><br/>stays in the source<br/>log_rejected_dates.log"]
    OK["✅ <b>Date found</b>"] --> PATH
    OKN --> PATH
    OKM --> PATH
    PATH[["<b>Target</b><br/>YYYY/MM/DD/IMG_YYYYMMDD_HHMMSS.jpg<br/><small>VID_ for videos, extension in lower case</small>"]]

    classDef good fill:#dcfce7,stroke:#16a34a,color:#111
    classDef warn fill:#fef9c3,stroke:#ca8a04,color:#111
    classDef bad fill:#fee2e2,stroke:#dc2626,color:#111
    classDef target fill:#e7f1ff,stroke:#3b82f6,color:#111
    class OK,OKN good
    class OKM warn
    class HOLD,NONE bad
    class PATH target
```

### Step 3 — how a file is copied or moved safely

```mermaid
flowchart TD
    START(["File with a date<br/>target 2023/10/15/IMG_20231015_143022.jpg"]) --> SAME{"Is this file<br/>already exactly there?"}
    SAME -- "yes" --> INPLACE["✅ <b>Already in place</b><br/>left untouched"]
    SAME -- "no" --> STAGE["Copy to a hidden temporary file<br/>next to the target"]
    STAGE --> VERIFY{"Is the copy identical<br/>to the original?<br/><small>MD5 checksum</small>"}
    VERIFY -- "no" --> FAIL["⛔ <b>Error</b><br/>temporary file removed<br/>original kept"]
    VERIFY -- "yes" --> FN{"Date taken from<br/>the file name?"}
    FN -- "yes" --> EXIF["Write the date into EXIF<br/>of the copy<br/><small>the original is never modified</small>"]
    FN -- "no" --> NAME
    EXIF --> NAME{"Is the target name taken?<br/><small>IMG_x.jpg or IMG_x.JPG</small>"}
    NAME -- "yes, same photo" --> DUP["♻️ <b>Duplicate</b><br/>not stored again"]
    NAME -- "yes, another photo" --> NEXT["Use the next name<br/>IMG_x_1.jpg, IMG_x_2.jpg …"]
    NEXT --> NAME
    NAME -- "no" --> PLACE["Give the copy its final name<br/><small>can never overwrite a file</small>"]
    PLACE --> T1{"--task"}
    T1 -- "copy" --> COPIED["✅ <b>Copied</b><br/>original stays"]
    T1 -- "move" --> MOVED["✅ <b>Moved</b><br/>original deleted only now"]
    DUP --> T2{"--task"}
    T2 -- "copy" --> KEEP["original stays"]
    T2 -- "move" --> DEL["original deleted<br/><small>an identical copy is already<br/>in the collection</small>"]

    classDef good fill:#dcfce7,stroke:#16a34a,color:#111
    classDef bad fill:#fee2e2,stroke:#dc2626,color:#111
    classDef info fill:#e7f1ff,stroke:#3b82f6,color:#111
    class INPLACE,COPIED,MOVED good
    class FAIL bad
    class DUP info
```

- **Nothing is ever overwritten.** Two different photos taken in the same
  second are both kept (`IMG_x.jpg`, `IMG_x_1.jpg`).
- **The original is deleted (move) only after its copy was verified**, or when
  an identical copy is already in the collection.
- A move within the same disk is a quick rename instead of copy + verify; the
  name and duplicate checks are the same.
- With `--jobs` several files are processed at once; the result is identical.

Details: [DETAILS.md → Copy Safety](DETAILS.md#copy-safety).

### The whole picture — from phone to mirror

```mermaid
flowchart LR
    PH[("📱 Phone backups<br/>homes/USER/Photos")]
    IMP[("📥 Other imports<br/>USB drive, camera card")]
    TC[("🎬 TO_COMPRESS<br/>large camera videos")]
    ARCH[("🗄️ ARCHIVE<br/>YYYY/MM/DD")]
    MIR[("🛡️ MIRROR<br/>second copy")]
    DMG[("⚠️ DAMAGED<br/>outside the archive")]

    PH -- "manage_images.sh --task=copy<br/>daily" --> ARCH
    IMP -- "manage_images.sh<br/>--task=copy or move" --> ARCH
    TC -- "compress_videos.sh --apply<br/>result -> COMPRESSED" --> IMP
    ARCH -- "manage_images.sh --task=copy<br/>monthly" --> MIR
    ARCH -- "extract_damaged.sh --apply" --> DMG
    DMG -. "undo: manage_images.sh<br/>--task=move --allow-damaged" .-> ARCH

    classDef store fill:#f3f4f6,stroke:#6b7280,color:#111
    classDef safe fill:#dcfce7,stroke:#16a34a,color:#111
    classDef warn fill:#fef3c7,stroke:#d97706,color:#111
    class PH,IMP,TC,ARCH store
    class MIR safe
    class DMG warn
```

- **Copy never deletes anything in the target.** A photo deleted from the
  archive by mistake stays in the mirror; copying the mirror back to the
  archive restores it (identical files are skipped).
- **The same file always gets the same name**, so repeated copy runs only add
  what is new; identical files (same MD5) are skipped.
- **Every change can be previewed first**: run without `--task` (or without
  `--apply`) and read the plan before changing anything.


## Installation and usage

### Installation

Get the scripts in one of three ways:

```bash
# A. curl — e.g. on a Synology NAS over SSH; run it again later to update
mkdir -p /volume1/scripts && cd /volume1/scripts
for f in manage_images.sh remove_empty_dirs.sh extract_damaged.sh; do
    curl -fsSL -o "$f" "https://raw.githubusercontent.com/kkemot/photo-helpers-scripts/main/$f"
done

# B. git
git clone https://github.com/kkemot/photo-helpers-scripts.git
cd photo-helpers-scripts
```

C. ZIP: on GitHub choose **Code → Download ZIP**, unpack it and copy the
`.sh` files to the NAS (e.g. with File Station).

Run a script with `bash` — this works without changing permissions and is
the form to use in the DSM Task Scheduler — or make it executable once:

```bash
# test run — no files are changed (dry-run is the default).
# ExifTool is auto-downloaded (exiftool.org / SourceForge) on first run if missing.
bash manage_images.sh /path/to/source /path/to/target

# the same, as an executable
chmod +x *.sh
./manage_images.sh /path/to/source /path/to/target
```

> **Directory layout** (Image-ExifTool/ is created automatically on first run
> if absent; place it manually only if your machine has no internet access):
> ```
> manage_images.sh
> remove_empty_dirs.sh
> test_manage_images.sh    (optional — see Testing section)
> Image-ExifTool/          (auto-created if missing)
>   exiftool
>   lib/
> ```
>
> To disable auto-download (e.g. on air-gapped systems where you bundled
> ExifTool yourself), export `NO_AUTO_DOWNLOAD=1` before running.

### Organize Photos and Videos

```bash
# Test run (analyze only, no changes)
./manage_images.sh ./photos ./organized

# Copy files (keeps originals)
./manage_images.sh --task=copy ./photos ./organized

# Move files (removes originals)
./manage_images.sh --task=move ./photos ./organized

# Skip screenshots and screen-capture files
./manage_images.sh --task=copy --ignoreFile=Screenshot_,Paint_ ./photos ./organized

# Label WhatsApp/Signal/Facebook files with source tag in filename
./manage_images.sh --task=copy --keepSourceTag ./photos ./organized

# Combine: skip screenshots, tag social media, use source labels
./manage_images.sh --task=move \
  --ignoreFile=Screenshot_,Paint_ \
  --keepSourceTag \
  ./photos ./organized
```

### Running from Different Directories

The scripts automatically detect their location and find all dependencies (ExifTool, etc.).

```bash
# Run from script directory
cd /path/to/scripts
./manage_images.sh ./photos ./organized

# Run from any directory using full path
/path/to/scripts/manage_images.sh /home/user/photos /home/user/organized

# Run with custom log directory
LOG_DIR=/var/log/photos /path/to/scripts/manage_images.sh ./photos ./organized

# Full example from any directory
LOG_DIR=/tmp/logs /path/to/scripts/manage_images.sh \
  --task=copy --limit=1000 /mnt/nas/photos /home/user/organized
```

### Clean Up Empty Directories

```bash
# Preview what will be deleted
./remove_empty_dirs.sh ./photos

# Actually delete empty directories
./remove_empty_dirs.sh --delete ./photos
```

### Re-organizing an existing archive

An archive sorted by hand or by another tool may have videos named with the
UTC time from the file (1–2 hours too early, sometimes in the previous day's
folder) and identical copies kept as `_1`, `_2`. A copy run over such an
archive would store those videos a second time. Organize the archive once in
place with `manage_images.sh` — a folder at a time, preview first:

```bash
# preview for one year: logs/<date>/log_planned_changes.log, changes nothing
./manage_images.sh /path/to/archive/2014 /path/to/archive

# apply
./manage_images.sh --task=move /path/to/archive/2014 /path/to/archive
```

```mermaid
flowchart TD
    F["🎬 File in the archive<br/>2014/07/11/VID_20140711_<b>111420</b>.mp4"]
    D["Date found by the usual rules<br/>11:14 UTC = <b>13:14</b> local"]
    N{"Correct name<br/>VID_20140711_<b>131420</b>.mp4"}
    SAME["Already the correct name<br/>untouched"]
    FREE["✅ Renamed"]
    DUP["Identical file (MD5) already<br/>has the correct name:<br/>this copy is deleted"]
    NEXT["Other file has that name:<br/>gets the next free number _1"]

    F --> D --> N
    N -- "same as now" --> SAME
    N -- "name free" --> FREE
    N -- "taken, same content" --> DUP
    N -- "taken, other content" --> NEXT

    classDef ok fill:#dcfce7,stroke:#16a34a,color:#111
    classDef skip fill:#f3f4f6,stroke:#6b7280,color:#111
    classDef warn fill:#fef3c7,stroke:#d97706,color:#111
    class FREE ok
    class SAME,NEXT skip
    class DUP warn
```

- Only identical files (same MD5) are deleted, always keeping one copy; the
  preview lists each as `DUPLICATE` together with the copy that stays.
- Damaged files are left where they are.
- The video time rule uses the file's modification time as evidence. A copy
  of the archive (e.g. a mirror) made by another tool may have lost the
  original modification times: fix the main archive first and compare the
  mirror's preview with it before applying.

### Video time (UTC or local)

```mermaid
flowchart TD
    V["🎬 Video MP4 / MOV<br/>stored time, e.g. <b>11:14</b>"]
    MK{"Camera maker known<br/>to store local time?<br/>Nikon, Canon, Sony, ..."}
    FT{"File modification time<br/>= stored time read as local?<br/>(within 10 min)"}
    LOC["<b>Local time</b> - keep as is<br/>VID_..._111420.mp4"]
    UTC["<b>UTC</b> - convert to local<br/>11:14 UTC = 13:14 (UTC+2)<br/>VID_..._131420.mp4"]

    NM{"Phone name VID_..._131420<br/>= stored time converted from UTC?"}
    V --> NM
    NM -- yes --> UTC
    NM -- no --> MK
    MK -- yes --> LOC
    MK -- no --> FT
    FT -- yes --> LOC
    FT -- "no / unknown" --> UTC

    classDef keep fill:#dcfce7,stroke:#16a34a,color:#111
    classDef conv fill:#e7f1ff,stroke:#3b82f6,color:#111
    class LOC keep
    class UTC conv
```

| Device (examples) | Stores | Recognized by | Result |
|---|---|---|---|
| Android phones, iPhone | UTC | name `VID_<local time>` or default | converted to local time |
| Nikon / Canon / Sony camera | local time | camera maker | kept |
| Older phones that store local time | local time | file modification time | kept |
| File copied without its original time | unknown | default | treated as UTC |

QuickTime videos (MP4/MOV) store their date in UTC by the spec, and phones do
so. Many cameras store local time instead. For each video the script keeps
the stored time as UTC when the phone's own file name (`VID_YYYYMMDD_HHMMSS`)
shows the converted time; otherwise it keeps the stored time as local time when the camera maker is known to store local
time (Nikon, Canon, Sony, Panasonic, Olympus, Fujifilm, ...) or when the
file's own modification time matches the stored value read as local time;
otherwise it converts from UTC. The statistics show the rule applied per file
(`CreateDate (UTC)` / `CreateDate (local)`).

### Preview (dry-run)

Without `--task` nothing is changed. The preview shows a table of what
`--task=move` / `--task=copy` would do, photos and videos separately (move or
rename, duplicate of a file in the target, already in place, damaged, no
date), and lists every planned move and duplicate in
`logs/<date>/log_planned_changes.log`.
Files without an EXIF date get the date from their name written to EXIF
first; they are listed as `DATE FROM NAME`, because only after that write can
such a file turn out identical to one already in the target.

### Moving damaged files out of the archive

`extract_damaged.sh` scans the whole archive (damage is detected by
`manage_images.sh` itself, so both scripts always agree) and moves damaged
files (empty, all zeros, truncated, format errors) to a folder **outside**
the archive, keeping their `YYYY/MM/DD` path. The report
`DAMAGED_DIR/extract_<date>.log` lists every file with size, MD5 and kind of
damage, and a summary by kind.

```bash
# preview: lists what would be moved, changes nothing
./extract_damaged.sh /path/to/archive /path/to/DAMAGED

# move the damaged files out
./extract_damaged.sh --apply /path/to/archive /path/to/DAMAGED

# reuse the damage list of a recent preview instead of scanning again
./extract_damaged.sh --apply --from-log=logs/<date>/log_damaged_files.log /path/to/archive /path/to/DAMAGED
```

```mermaid
flowchart LR
    A[("🗄️ ARCHIVE")]
    SC["<b>1. Scan</b><br/>manage_images.sh preview<br/>finds damaged files"]
    AP{"--apply?"}
    PR["<b>Preview</b><br/>counts by kind of damage<br/>nothing moved"]
    CH{"Changed since<br/>the scan?"}
    KEEP["Left in the archive<br/>(SKIPPED)"]
    CP["<b>2. Copy</b> to DAMAGED/YYYY/MM/DD<br/>MD5 verified"]
    RM["<b>3. Remove</b> from the archive<br/>report: size, MD5, damage"]
    D[("⚠️ DAMAGED<br/>+ extract_date.log")]

    A --> SC --> AP
    AP -- no --> PR
    AP -- yes --> CH
    CH -- yes --> KEEP
    CH -- no --> CP --> RM --> D
    D -. "undo: manage_images.sh<br/>--task=move --allow-damaged" .-> A

    classDef safe fill:#dcfce7,stroke:#16a34a,color:#111
    classDef warn fill:#fef3c7,stroke:#d97706,color:#111
    class PR,KEEP safe
    class D warn
```

Kinds of damage: empty file (0 bytes), file of only zero bytes, truncated
video, file format error, content that is not a photo/video. Harmless
warnings (`[minor]`, `Bad PrintIM size`) are not damage.

A file is moved only after its copy in DAMAGED is verified (MD5); files
changed after the scan are left alone. To put files back (e.g. after a
mistake) use the ordinary move:

```bash
./manage_images.sh --task=move --allow-damaged /path/to/DAMAGED /path/to/archive
```

### Compressing camera videos

Videos straight from a camera are large (a 4K Nikon clip: about 150 Mb/s,
1 GB a minute). `compress_videos.sh` encodes them to H.265 (HEVC) with the
Intel GPU of the NAS before they go into the archive. Resolution, frame rate
and bit depth stay as recorded; the camera metadata (make, model, dates, GPS,
rotation) and the file date are copied from the original, so the video gets
the same archive name as the original would.

Put the videos into a holding folder that `manage_images.sh` skips, e.g.
`IMPORTER/TO_COMPRESS` with `--ignoreFile=/TO_COMPRESS/`:

```bash
# preview: videos, target bitrate and estimated size; changes nothing
bash compress_videos.sh /volume1/IMPORTER/TO_COMPRESS

# compress: result -> /volume1/IMPORTER/COMPRESSED, original -> TO_COMPRESS/done/
sudo bash compress_videos.sh --apply /volume1/IMPORTER/TO_COMPRESS
```

```mermaid
flowchart LR
    TC[("🎬 TO_COMPRESS")]
    ENC["<b>1. Encode</b> H.265 on the GPU<br/>ffmpeg in Docker, fixed image version<br/>same resolution and frame rate"]
    META["<b>2. Metadata</b><br/>make, model, dates, GPS,<br/>rotation, file date"]
    CHK{"<b>3. Check</b><br/>same length?<br/>same archive name?"}
    GAIN{"at least<br/>10% smaller?"}
    OUT[("📥 COMPRESSED<br/>result")]
    DONE[("✅ TO_COMPRESS/done<br/>original")]
    FAIL[("⚠️ TO_COMPRESS/failed<br/>original")]
    ORIG[("📥 COMPRESSED<br/>original unchanged")]

    TC --> ENC --> META --> CHK
    CHK -- no --> FAIL
    CHK -- yes --> GAIN
    GAIN -- yes --> OUT
    GAIN -- yes --> DONE
    GAIN -- no --> ORIG

    classDef safe fill:#dcfce7,stroke:#16a34a,color:#111
    classDef warn fill:#fef3c7,stroke:#d97706,color:#111
    class OUT,DONE,ORIG safe
    class FAIL warn
```

- **Nothing is deleted or overwritten.** The originals of compressed videos
  wait in `TO_COMPRESS/done/`; delete them when you have checked the results.
- **Quality** (`--quality`, video bitrate at up to 30 fps):

  | Level | 4K | 1440p | 1080p | 720p |
  |---|---|---|---|---|
  | standard | 25 | 16 | 10 | 5 Mb/s |
  | **high** (default) | 35 | 22 | 14 | 7 Mb/s |
  | max | 50 | 32 | 20 | 10 Mb/s |

  ×1.5 above 40 fps, never above 70% of the original bitrate. Audio: AAC is
  kept, anything else (e.g. camera PCM) becomes AAC 256 kb/s.
- **Example** (DS425+, 4K Nikon clip of 58 s): `high` gives 1.11 GB -> 261 MB
  in about 4 minutes. `max` gives 372 MB with only a slightly better picture:
  the GPU encoder, not the bitrate, sets the limit.
- **Requirements:** Docker (run as root, e.g. a Task Scheduler task as user
  `root`) and an Intel GPU with working drivers (`/dev/dri/renderD128`). The
  ffmpeg image has a fixed version (`--image=` to change it). Without a NAS:
  `--ffmpeg=PATH` uses a local ffmpeg (`--hw=qsv` for Intel Quick Sync).

## Options

### manage_images.sh

| Option | Default | Description |
|--------|---------|-------------|
| `--task=copy\|move` | dry-run | Action to perform (`copy` keeps originals, `move` removes them) |
| `--limit=N` | all | Process only first N files — useful for testing |
| `--min-year=YYYY` | 1990 | Reject EXIF dates older than this year |
| `--no-fallback-date` | off | Don't use system file modification date when EXIF is missing |
| `--ignoreFile=P1,P2` | — | Skip files whose full path contains any of the given substrings (comma-separated, case-sensitive). Skipped files are not copied/moved and are listed in `log_ignored_files.log`. |
| `--keepSourceTag` | off | Append a source label to the filename for known types (WhatsApp, Signal, Screenshot, etc.). Files with no matching rule stay plain `IMG_`/`VID_`. |
| `--jobs=N\|auto` | auto | Number of parallel workers (`auto` = logical CPUs, Hyper-Threading included). Analysis is split into N chunks; copy/move work is split by target folder, so two workers never write into the same folder. Output is identical to `--jobs=1`. See [Performance](#performance). |
| `--allow-damaged` | off | Also process files that ExifTool reports as damaged (empty, unreadable, format error, truncated, content not a photo/video). Harmless warnings (`[minor]`, `Bad PrintIM size`, unknown bytes after a complete video) do not count as damage. By default they stay in the source and are listed in `log_damaged_files.log`. |
| `--exif-read=batch\|single` | batch | `batch`: one ExifTool process reads many files (fast). `single`: one ExifTool process per file (previous behaviour, ~10x slower). |

**Environment variables:**

| Variable | Default | Description |
|----------|---------|-------------|
| `LOG_DIR` | `.` (current dir) | Directory where log subdirectories are created |
| `NO_AUTO_DOWNLOAD` | `0` | Set to `1` to disable automatic download of ExifTool when `Image-ExifTool/exiftool` is missing. Useful on air-gapped systems or when ExifTool is provided by another means. |

**`--keepSourceTag` — built-in source types:**

| Tag appended | Matched patterns (in full path) |
|---|---|
| `_Screenshot` | `Screenshot_`, `screenshot_`, `Screenshots/` |
| `_WhatsApp` | `-WA0001` in file name, `WhatsApp`, `Whatsapp`, `whatsapp` |
| `_Signal` | `Signal/`, `signal-` |
| `_Telegram` | `Telegram`, `telegram` |
| `_Messenger` | `Messenger`, `messenger` |
| `_Viber` | `Viber`, `viber` |
| `_Facebook` | `FB_IMG_`, `FB_VID_`, `received_`, `Facebook`, `facebook` |
| `_Wiadomosci` | `Wiadomości/`, `Wiadomosci/`, `Messages/`, `MmsCamera` |
| `_Paint` | `Paint_`, `paint_` |

> Patterns are matched against the **full path** (filename + all directory names).
> Matching is **case-sensitive** and **unicode-sensitive** — `Wiadomości` ≠ `Wiadomosci`.
> To add a custom type, edit `SOURCE_TAG_RULES` at the top of `manage_images.sh`.

**`--ignoreFile` examples:**

```bash
# Skip Android screenshots and Paint files
--ignoreFile=Screenshot_,Paint_

# Skip WhatsApp media and Telegram downloads
--ignoreFile=WhatsApp,Telegram

# Multiple sources — any match causes the file to be skipped
--ignoreFile=Screenshot_,Paint_,IMG-WA,VID-WA
```

> Note: matching is case-sensitive. If files may have mixed case (e.g. after Windows transfer), add both variants: `--ignoreFile=Screenshot_,screenshot_`

### remove_empty_dirs.sh

| Option | Default | Description |
|--------|---------|-------------|
| `--delete` | dry-run | Actually delete empty directories (default is preview only) |
| `--min-depth=N` | 1 | Skip directories shallower than N levels |

### compress_videos.sh

`compress_videos.sh [OPTIONS] SOURCE_DIR [OUTPUT_DIR]` (OUTPUT_DIR default: `COMPRESSED` next to SOURCE_DIR)

| Option | Default | Description |
|--------|---------|-------------|
| `--apply` | preview | Compress; result -> OUTPUT_DIR, original -> SOURCE_DIR/done/ |
| `--quality=LEVEL` | high | `standard`, `high` or `max` (bitrate table above) |
| `--bitrate=MBPS` | — | Fixed video bitrate in Mb/s instead of `--quality` |
| `--preset=NAME` | medium | Encoder speed/quality: `veryfast` … `slow` |
| `--image=NAME` | fixed version | Docker image with ffmpeg |
| `--ffmpeg=PATH`, `--hw=qsv` | Docker | Local ffmpeg instead of Docker; `qsv` = Intel Quick Sync |

---

## Supported Formats

Images: jpg, jpeg, png, gif, bmp, tiff, tif, raw, cr2, nef, arw, rw2, dng, heic, heif, webp

Videos: mp4, mov, avi, mkv, wmv, flv, webm, m4v, mpg, mpeg, 3gp, mts, m2ts

## Features

- Auto-downloads latest ExifTool (exiftool.org, SourceForge fallback) on first run if absent (opt-out via `NO_AUTO_DOWNLOAD=1`)
- Prevents simultaneous execution with automatic lock file mechanism
- Organizes logs into dated subdirectories (logs/YYYY_MM_DD_HH_MM_SS/)
- Generates execution status report (status.log) with timing information
- Duplicate detection based on MD5 checksums (never overwrites — collisions get `_1`, `_2`, ... suffixes; identical MD5s are skipped)
- New file names always use a lower-case extension; an existing `IMG_x.JPG` counts as the same name as `IMG_x.jpg` (no duplicates across extension case)
- Copy safety: every copy is verified (MD5) before it gets its final name, a move deletes the source only after a verified copy, existing files are never overwritten (hard link / `mv -n`), damaged or unreadable files stay in the source, are listed in `log_damaged_files.log` and shown separately in the summary (count, reasons, examples). Details: [DETAILS.md → Copy Safety](DETAILS.md#copy-safety)
- Automatic EXIF date fallback hierarchy with validation
- Detailed logging of all operations (copies, moves, skipped files, errors)
- File path pattern filtering (`--ignoreFile`) to skip screenshots, screen captures, etc.
- Integration smoke test (`test_manage_images.sh`) covering all 8 date patterns + edge cases

## Requirements

- Bash 4+ shell (Linux/Unix/macOS)
- Perl (required by ExifTool itself; pre-installed on most Linux/macOS, available as a package on Synology DSM)
- ExifTool — auto-downloaded into `Image-ExifTool/` on first run, or use a system install
- Standard Unix tools: `find`, `md5sum`, `stat`, `awk`, `sed`
- For auto-download: `curl` or `wget`, plus `tar`
- For the integration test (`test_manage_images.sh`): additionally `base64`, `date -d`, `touch -t`
- For `compress_videos.sh`: Docker and an Intel GPU (`/dev/dri`), or a local ffmpeg

## Disclaimer

This software is provided "as is" without warranty. Always test with a small sample first. Keep backups of your original files. Use --limit=10 or --limit=100 for initial testing.

## Recurring Execution (Synology NAS Example)

Schedule these commands in Synology's Task Scheduler (Control Panel → Task
Scheduler → Create → Scheduled Task → User-defined script). The layout follows
[The whole picture](#the-whole-picture--from-phone-to-mirror):

```bash
# daily: phone backups -> archive (copy: the phone backups stay untouched)
cd /volume1/scripts && bash manage_images.sh --task=copy --limit=50000 \
    --ignoreFile=Screenshot_,Paint_ --keepSourceTag \
    /volume1/homes/USER/Photos /volume1/photo/ARCHIVE

# monthly: archive -> mirror (copy never deletes anything in the mirror)
cd /volume1/scripts && bash manage_images.sh --task=copy --limit=200000 \
    --ignoreFile=Screenshot_,Paint_ --keepSourceTag \
    /volume1/photo/ARCHIVE /volume1/MIRROR/ARCHIVE

# a folder for one-off imports (USB, camera card): move, then tidy up;
# videos waiting in TO_COMPRESS are skipped
cd /volume1/scripts && bash manage_images.sh --task=move --ignoreFile=/TO_COMPRESS/ \
    /volume1/IMPORTER /volume1/photo/ARCHIVE \
    && bash remove_empty_dirs.sh --delete /volume1/IMPORTER

# camera videos: TO_COMPRESS -> IMPORTER/COMPRESSED (task run as user root)
cd /volume1/scripts && bash compress_videos.sh --apply /volume1/IMPORTER/TO_COMPRESS
```

Logs of every run are in `/volume1/scripts/logs/<date>/`. Run a new command
once without `--task` first and read the preview.

## Performance

Measured with `./test_regressions.sh --bench-only --bench-files=1000
--bench-configs=...` on 1000 files (500 EXIF photos, 300 filename-dated,
200 videos, 200 MB), Intel i7-8850H in WSL2: **3 physical cores × 2 threads =
6 logical CPUs**. Output was identical in every configuration.

| `--jobs` | Analysis | Copy (verified) | Copy files/s |
|---|---|---|---|
| 1 | 5.0 s | 23-37 s | 27-43 |
| 2 | 3.3 s | 14.5 s | 69 |
| 3 (= physical cores) | 2.3 s | 9.5-11.6 s | 86-105 |
| 4 | 1.9 s | 8.7 s | 115 |
| **6 (= logical CPUs, `auto`)** | **1.8 s** | **7.2-7.4 s** | **135-139** |
| 12 (2× logical CPUs) | 2.1 s | 8.0 s | 125 |

Every copied file is read twice more (MD5 of source and copy) and placed
through a hard link. Ranges are from several runs (WSL timings vary, most
with 1 job). The analysis passes many files to one ExifTool process; one
process per file would take over 3 minutes for the same 1000 files.

What to expect:

- **Up to the number of physical cores** the gain is close to linear
  (2 jobs ≈ 1.8x, 3 jobs ≈ 2.4x).
- **Hyper-Threading / SMT** (2 threads per core) adds a further ~25-35% here
  (3 → 6 jobs), not another 2x: two threads share one core's execution units.
  The work is a mix of CPU (Perl/ExifTool, MD5, bash) and waiting for the
  disk, so the second thread can use the time the first one waits.
- **More jobs than logical CPUs** makes it slower (12 jobs < 6 jobs) because
  of context switching. This is why `auto` uses the logical CPU count.
- **Slow disks** (HDD, network share, NAS) become the limit sooner; then 2-4
  jobs give most of the gain. Measure on the target machine with the command
  above. On a NAS that also serves files, `--jobs=1` or `--jobs=2` keeps it
  responsive.
- Small runs (tens of files) gain little: starting the workers costs ~0.1 s.

## Testing

### Regression tests (fast, run these first)

`test_regressions.sh` checks both scripts for correctness in ~30 seconds.
Each test builds a tiny scenario in a temporary directory, runs the real
script and inspects the files on disk. If `/tmp` does not allow running
programs (e.g. on a Synology NAS), a directory next to the script is used and
removed at the end. It covers:

- `move` with target == source (or nested inside it) never deletes files
- dry-run modifies nothing; parsed dates are written only into the destination copy
- MD5 duplicates and `_1` collision suffixes; re-runs create no extra copies
- date validation (month 13, 30 February, future dates), leap days
- paths with apostrophes and spaces
- video dates stored in UTC converted to local time
- `--keepSourceTag`, `--limit` + `--ignoreFile`, XMP sidecars moved with photos
- `remove_empty_dirs.sh` keeps Picasa originals, trash, documents and sidecars,
  deletes only empty / junk-only folders, honours `--min-depth`

```bash
# Regression tests only (~30 s)
./test_regressions.sh

# Regression tests + the 500-file smoke test below (~4 min)
./test_regressions.sh --with-smoke

# Keep the temporary directory for inspection
./test_regressions.sh --keep
```

Exit codes: `0` = all passed, `1` = failures (listed at the end), `2` = setup
error (ExifTool missing and could not be downloaded).

### Performance benchmark

`--benchmark` generates a corpus (50% photos with EXIF, 30% photos dated only
by filename, 20% videos), times four phases — dry-run analysis, copy, copy
re-run (all duplicates) and move — checks that each produced the right result,
and prints an **EFFICIENCY** summary: time, files/s and ms per file for each
phase, ExifTool startup share, raw disk speed (cp + MD5), and projected run
times for 1 000 / 10 000 / 50 000 files.

```bash
# Benchmark with 200 files (~4 min)
./test_regressions.sh --benchmark

# Everything: regression tests + smoke test + benchmark
./test_regressions.sh --all

# Larger corpus, 5 MB videos, fail if copy is slower than 2 files/s,
# and log the results to compare runs over time (e.g. before/after a change)
./test_regressions.sh --bench-files=500 --bench-video-mb=5 --min-rate=2 --bench-csv=bench.csv
```

`--bench-configs` compares execution modes on the same corpus and prints a
table (time, files/s, speedup, and whether the output is identical):

```bash
./test_regressions.sh --bench-only --bench-files=1000 \
    --bench-configs=single:1,batch:1,batch:4,batch:6
```

Run the whole regression suite in parallel mode:

```bash
./test_regressions.sh --jobs=4
```

### Integration smoke test

`test_manage_images.sh` is an integration smoke test that generates ~500
synthetic photo/video files across 23 categories (every supported date source,
all 8 filename patterns, XMP sidecar, duplicates, ignored thumbs, the
pattern-8 trap, UTF-8 paths), runs `manage_images.sh --task=move` against
them, asserts 13 invariants on the output, and reports PASS/FAIL with total
elapsed time.

```bash
# Run the test; cleans test/ on success, preserves it on failure for inspection.
./test_manage_images.sh

# Always keep generated artifacts (useful when debugging assertions)
./test_manage_images.sh --keep
```

Exit codes: `0` = all assertions pass, `1` = one or more failed, `2` = setup
error. Typical run takes ~5 minutes on a laptop (500 files × 1 consolidated
exiftool call each + cp + MD5 verification). Suitable as a pre-deploy smoke
test before running on large collections (e.g. on a NAS).

## Documentation

- [DETAILS.md](DETAILS.md) - Detailed specifications, workflows, and technical information
- [README.md](README.md) - This file (quick reference)
- [CHANGELOG.md](CHANGELOG.md) - What each version contains
- `test_manage_images.sh --help` - Integration test usage

## License

MIT, see [LICENSE](LICENSE). Provided as-is, without warranty.