#!/bin/bash
# compress_videos.sh - compress large videos (e.g. straight from a camera)
# to H.265 (HEVC) before they go into the archive.
#
# Put videos to compress into a holding folder, e.g. IMPORTER/TO_COMPRESS,
# that manage_images.sh skips (--ignoreFile=/TO_COMPRESS/). For each video:
#   1. encodes it to H.265 with the Intel GPU of the NAS (Quick Sync), through
#      ffmpeg in a Docker image of a fixed version; resolution and frame rate
#      stay as recorded,
#   2. copies the camera metadata from the original (make, model, dates, GPS,
#      rotation) and its file date, so the archive name stays the same,
#   3. checks the result: same length, readable, the SAME archive name as the
#      original (asked from manage_images.sh itself) and at least
#      MIN_GAIN_PCT smaller,
#   4. puts the result into OUTPUT_DIR (default: COMPRESSED next to the
#      source folder) and the original into SOURCE_DIR/done/.
#      Too little gain: the original itself goes to OUTPUT_DIR, unchanged.
#      Failure: the original goes to SOURCE_DIR/failed/.
#
# Default is a preview: nothing is encoded or moved. --apply does the work.
# Nothing is ever deleted and nothing is overwritten.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANAGE="$SCRIPT_DIR/manage_images.sh"
LOG_DIR="${LOG_DIR:-$SCRIPT_DIR}"   # logs/ next to the script, whatever the current folder
EXIFTOOL="$SCRIPT_DIR/Image-ExifTool/exiftool"
[ -x "$EXIFTOOL" ] || EXIFTOOL="$(command -v exiftool || true)"

# ffmpeg image of a fixed version (tested on a DS425+ with Intel UHD 600)
DEFAULT_IMAGE="lscr.io/linuxserver/ffmpeg:9.0.2-cli-ls94"
VIDEO_EXT_RE='\.(mov|mp4|m4v|mts|m2ts|avi|mkv|3gp)$'
VAAPI_DEVICE="/dev/dri/renderD128"
MIN_AGE_MIN=5          # files changed in the last N minutes may still be copying
MIN_GAIN_PCT=10        # the result counts only if it is at least 10% smaller

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] SOURCE_DIR [OUTPUT_DIR]

Compresses every video in SOURCE_DIR (sub-folders included, except done/ and
failed/) to H.265 and puts the result into OUTPUT_DIR (default: COMPRESSED
next to SOURCE_DIR, created when missing).

  (default)            preview: videos, target bitrate and estimated size
  --apply              compress; result -> OUTPUT_DIR, original -> SOURCE_DIR/done/
  --quality=LEVEL      standard | high | max (default: high), see below
  --bitrate=MBPS       fixed video bitrate in Mb/s instead of --quality
  --preset=NAME        encoder speed/quality: veryfast | faster | fast |
                       medium | slow (default: medium)
  --image=NAME         Docker image with ffmpeg (default: $DEFAULT_IMAGE)
  --ffmpeg=PATH        local ffmpeg instead of Docker (software x265, or
  --hw=qsv             Intel Quick Sync of the local machine)

Video bitrate by --quality and the shorter picture side, at up to 30 fps:
               4K (2160)  1440p  1080p  720p  smaller
  standard        25        16     10     5     2.5   Mb/s
  high            35        22     14     7     3.5   Mb/s
  max             50        32     20    10     5     Mb/s
x1.5 above 40 fps; never above 70% of the original bitrate.
Resolution, frame rate and bit depth (8 or 10 bit) stay as recorded.
Audio: AAC is kept, anything else (e.g. camera PCM) -> AAC 256 kb/s.

Docker needs root: in Synology Task Scheduler run the task as user "root".

Example (NAS): videos from IMPORTER/TO_COMPRESS -> IMPORTER/COMPRESSED
  cd /volume1/scripts && bash compress_videos.sh --apply /volume1/IMPORTER/TO_COMPRESS
EOF
}

APPLY="no"; QUALITY="high"; BITRATE_MBPS=""; PRESET="medium"; IMAGE="$DEFAULT_IMAGE"
LOCAL_FFMPEG=""; HW="none"; POS=()
for arg in "$@"; do
    case "$arg" in
        --apply) APPLY="yes" ;;
        --quality=*) QUALITY="${arg#*=}" ;;
        --bitrate=*) BITRATE_MBPS="${arg#*=}" ;;
        --preset=*) PRESET="${arg#*=}" ;;
        --image=*) IMAGE="${arg#*=}" ;;
        --ffmpeg=*) LOCAL_FFMPEG="${arg#*=}" ;;
        --hw=*) HW="${arg#*=}" ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $arg" >&2; usage >&2; exit 1 ;;
        *) POS+=("$arg") ;;
    esac
done
[ ${#POS[@]} -eq 1 ] || [ ${#POS[@]} -eq 2 ] || { usage >&2; exit 1; }
case "$QUALITY" in standard|high|max) ;; *) echo "Error: --quality must be standard, high or max" >&2; exit 1 ;; esac
case "$PRESET" in veryfast|faster|fast|medium|slow) ;; *) echo "Error: --preset must be veryfast, faster, fast, medium or slow" >&2; exit 1 ;; esac
case "$HW" in qsv|none) ;; *) echo "Error: --hw must be qsv or none" >&2; exit 1 ;; esac
if [ -n "$BITRATE_MBPS" ] && ! [[ "$BITRATE_MBPS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "Error: --bitrate must be a number of Mb/s, e.g. 30" >&2; exit 1
fi
[ -n "$EXIFTOOL" ] || { echo "Error: ExifTool not found" >&2; exit 1; }
[ -f "$MANAGE" ] || { echo "Error: manage_images.sh not found next to this script" >&2; exit 1; }

[ -d "${POS[0]}" ] || { echo "Error: source not found: ${POS[0]}" >&2; exit 1; }
SRC=$(cd "${POS[0]}" && pwd -P)
OUT_ARG="${POS[1]:-$(dirname "$SRC")/COMPRESSED}"
if [ "$APPLY" = yes ]; then
    mkdir -p "$OUT_ARG" 2>/dev/null || { echo "Error: cannot create $OUT_ARG" >&2; exit 1; }
fi
if [ -d "$OUT_ARG" ]; then
    OUT=$(cd "$OUT_ARG" && pwd -P)
else    # preview: the folder is created only by --apply
    OUT="$(cd "$(dirname "$OUT_ARG")" 2>/dev/null && pwd -P)/$(basename "$OUT_ARG")"
fi
case "$OUT/" in "$SRC/"*) echo "Error: OUTPUT_DIR must not be inside SOURCE_DIR" >&2; exit 1 ;; esac

# One run at a time (a long encode must not overlap the next scheduled run)
LOCK="/tmp/compress_videos.lock"
{ exec 9>"$LOCK"; } 2>/dev/null || true
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
    echo "Another compress_videos.sh run is still working - exiting."; exit 0
fi

STAMP=$(date +%Y_%m_%d_%H_%M_%S)
mkdir -p "$LOG_DIR/logs" 2>/dev/null
LOG="$(cd "$LOG_DIR/logs" && pwd)/compress_videos_$STAMP.log"
WORK="$SRC/.work"
log() { printf '%s\n' "$*" | tee -a "$LOG"; }

# ---------------------------------------------------------------- helpers --
human() { awk -v b="$1" 'BEGIN{ if (b>=1e9) printf "%.2f GB", b/1e9; else printf "%.0f MB", b/1e6 }'; }

# Reads video facts with one ExifTool call; sets W H DUR FPS AFMT SIZE
read_info() {
    local f="$1" line
    line=$("$EXIFTOOL" -n -T -ImageWidth -ImageHeight -Duration -VideoFrameRate -AudioFormat -FileSize "$f" 2>/dev/null | head -1)
    IFS=$'\t' read -r W H DUR FPS AFMT SIZE <<< "$line"
    for v in W H DUR FPS SIZE; do [[ "${!v}" =~ ^[0-9.]+$ ]] || printf -v "$v" '0'; done
}

# Target video bitrate in bits/s for the current read_info values
target_bitrate() {
    awk -v w="$W" -v h="$H" -v fps="$FPS" -v dur="$DUR" -v size="$SIZE" -v q="$QUALITY" -v fixed="$BITRATE_MBPS" 'BEGIN{
        if (fixed != "") { printf "%d", fixed * 1e6; exit }
        s = (w < h) ? w : h
        t = (s >= 2000) ? 25e6 : (s >= 1400) ? 16e6 : (s >= 1000) ? 10e6 : (s >= 700) ? 5e6 : 2.5e6
        if (q == "high") t *= 1.4; else if (q == "max") t *= 2
        if (fps > 40) t *= 1.5
        if (dur > 0) { orig = size * 8 / dur; if (t > orig * 0.7) t = orig * 0.7 }
        printf "%d", t }'
}

# The archive file name manage_images.sh would give a file (date part only,
# without extension and _N suffix); empty when it would not move it (no date,
# damaged...). Uses a hard link (or a rename) in a private folder.
planned_name() {
    local f="$1" d name
    d=$(mktemp -d "$WORK/check.XXXXXX") || return 1
    mkdir -p "$d/in" "$d/logs"
    local moved=""
    if ! ln "$f" "$d/in/" 2>/dev/null; then
        mv -n "$f" "$d/in/" && moved="$d/in/${f##*/}"
    fi
    LOG_DIR="$d/logs" bash "$MANAGE" --jobs=1 "$d/in" "$d/out" >/dev/null 2>&1
    if [ -n "$moved" ]; then mv -n "$moved" "$f" || { echo "cannot move $moved back" >&2; return 1; }; fi
    name=$(grep -h '^MOVE ' "$d"/logs/logs/*/log_planned_changes.log 2>/dev/null | head -1 | sed 's/.* -> //')
    rm -rf "$d"
    name="${name##*/}"; name="${name%.*}"
    # keep PREFIX_YYYYMMDD_HHMMSS, drop a _N collision suffix and source tags
    printf '%s' "$name" | sed -E 's/^([A-Za-z]+_[0-9]{8}_[0-9]{6}).*/\1/'
}

FF=(); FP=()     # ffmpeg / ffprobe command prefixes
# Path as ffmpeg sees it: Docker mount, Windows path for ffmpeg.exe, or as is
host_path() { if [[ "${LOCAL_FFMPEG,,}" == *.exe ]]; then wslpath -w "$1"; else printf '%s' "$1"; fi; }
ff_in() { if [ -n "$LOCAL_FFMPEG" ]; then host_path "$1"; else printf '/src/%s' "${1#"$SRC"/}"; fi; }
ff_out() { if [ -n "$LOCAL_FFMPEG" ]; then host_path "$1"; else printf '/work/%s' "${1#"$WORK"/}"; fi; }

setup_ffmpeg() {
    if [ -n "$LOCAL_FFMPEG" ]; then
        command -v "$LOCAL_FFMPEG" >/dev/null 2>&1 || { log "Error: ffmpeg not found: $LOCAL_FFMPEG"; return 1; }
        FF=("$LOCAL_FFMPEG"); FP=()
        return 0
    fi
    local docker; docker=$(command -v docker || echo /usr/local/bin/docker)
    [ -x "$docker" ] || { log "Error: docker not found (install Container Manager)"; return 1; }
    "$docker" info >/dev/null 2>&1 || { log "Error: cannot use Docker - run this script as root (Task Scheduler user: root)"; return 1; }
    if ! "$docker" image inspect "$IMAGE" >/dev/null 2>&1; then
        log "Pulling:  $IMAGE"
        "$docker" pull -q "$IMAGE" >/dev/null 2>&1 || { log "Error: cannot pull $IMAGE"; return 1; }
    fi
    [ -e "$VAAPI_DEVICE" ] || { log "Error: no GPU device $VAAPI_DEVICE"; return 1; }
    local run=("$docker" run --rm --device /dev/dri:/dev/dri -v "$SRC:/src:ro" -v "$WORK:/work")
    FF=("${run[@]}" --entrypoint ffmpeg "$IMAGE")
    FP=("${run[@]}" --entrypoint ffprobe "$IMAGE")
    log "ffmpeg:   $IMAGE"
}

# Pixel format of the first video stream (e.g. yuv420p, yuv420p10le); empty if unknown
pix_fmt() {
    [ ${#FP[@]} -gt 0 ] || return 0
    "${FP[@]}" -v error -select_streams v:0 -show_entries stream=pix_fmt -of csv=p=0 "$(ff_in "$1")" 2>/dev/null | head -1
}

# encode IN OUT BITRATE PIXFMT -> ffmpeg exit code; ffmpeg output in $WORK/ffmpeg.log
encode() {
    local in="$1" out="$2" br="$3" pf="$4" a=() common
    case "$AFMT" in
        mp4a|aac) a=(-c:a copy) ;;
        ''|-|0) a=() ;;
        *) a=(-c:a aac -b:a 256k) ;;
    esac
    local sw=nv12 prof=main
    [[ "$pf" == *10* ]] && { sw=p010; prof=main10; }
    common=(-map 0:v:0 -map '0:a?' -fps_mode passthrough
            -b:v "$br" -maxrate "$(( br * 3 / 2 ))" -bufsize "$(( br * 2 ))"
            -tag:v hvc1 "${a[@]}" -map_metadata 0 -movflags +faststart+use_metadata_tags -f mp4)
    : > "$WORK/ffmpeg.log"
    if [ -n "$LOCAL_FFMPEG" ]; then
        local venc=(-c:v libx265 -preset "$PRESET")
        [ "$HW" = qsv ] && venc=(-c:v hevc_qsv -preset "$PRESET" -pix_fmt "$sw")
        "${FF[@]}" -hide_banner -nostdin -y -i "$(ff_in "$in")" "${venc[@]}" "${common[@]}" \
            "$(ff_out "$out")" >>"$WORK/ffmpeg.log" 2>&1 && { ENCODER="${venc[1]}"; return 0; }
        return 1
    fi
    local hw=(-hide_banner -nostdin -y -noautorotate)
    local dec=(-hwaccel vaapi -hwaccel_device "$VAAPI_DEVICE" -hwaccel_output_format vaapi)
    # 1) GPU decode -> Quick Sync encode
    echo "== qsv" >>"$WORK/ffmpeg.log"
    "${FF[@]}" "${hw[@]}" -init_hw_device vaapi=va:"$VAAPI_DEVICE" -init_hw_device qsv=qs@va \
        "${dec[@]}" -i "$(ff_in "$in")" -vf 'hwmap=derive_device=qsv,format=qsv' \
        -c:v hevc_qsv -preset "$PRESET" -profile:v "$prof" "${common[@]}" \
        "$(ff_out "$out")" >>"$WORK/ffmpeg.log" 2>&1 && { ENCODER="hevc_qsv"; return 0; }
    # 2) GPU decode -> VAAPI encode
    echo "== vaapi" >>"$WORK/ffmpeg.log"
    "${FF[@]}" "${hw[@]}" "${dec[@]}" -i "$(ff_in "$in")" -c:v hevc_vaapi -rc_mode VBR -profile:v "$prof" \
        "${common[@]}" "$(ff_out "$out")" >>"$WORK/ffmpeg.log" 2>&1 && { ENCODER="hevc_vaapi"; return 0; }
    # 3) CPU decode -> VAAPI encode (formats the GPU decoder cannot handle)
    echo "== cpu decode + vaapi" >>"$WORK/ffmpeg.log"
    "${FF[@]}" "${hw[@]}" -vaapi_device "$VAAPI_DEVICE" -i "$(ff_in "$in")" -vf "format=$sw,hwupload" \
        -c:v hevc_vaapi -rc_mode VBR -profile:v "$prof" "${common[@]}" \
        "$(ff_out "$out")" >>"$WORK/ffmpeg.log" 2>&1 && { ENCODER="hevc_vaapi (CPU decode)"; return 0; }
    return 1
}

# Free name in OUT for base.ext (base.ext, base_1.ext, ...)
free_name() {
    local base="$1" ext="$2" n=0 p
    p="$OUT/$base.$ext"
    while [ -e "$p" ]; do n=$((n + 1)); p="$OUT/${base}_$n.$ext"; done
    printf '%s' "$p"
}

# Move SRC/rel into SRC/<sub>/rel without overwriting
park() {
    local f="$1" sub="$2" rel dest
    rel="${f#"$SRC"/}"; dest="$SRC/$sub/$rel"
    mkdir -p "$(dirname "$dest")"
    [ -e "$dest" ] && dest="${dest%.*}_$(date +%s).${dest##*.}"
    mv -n "$f" "$dest" && printf '%s' "$dest"
}

# ------------------------------------------------------------------- main --
log "Mode:     $([ "$APPLY" = yes ] && echo 'APPLY' || echo 'preview (add --apply to compress)')"
log "Source:   $SRC"
log "Output:   $OUT"
log "Codec:    H.265, $([ -n "$BITRATE_MBPS" ] && echo "${BITRATE_MBPS} Mb/s" || echo "quality $QUALITY"), preset $PRESET$([ -n "$LOCAL_FFMPEG" ] && echo " (local ffmpeg: $LOCAL_FFMPEG, encoder: $HW)")"
log "Log:      $LOG"

mapfile -t FILES < <(find "$SRC" -mindepth 1 \( -path "$SRC/done" -o -path "$SRC/failed" -o -path "$WORK" \
    -o -name '@eaDir' -o -name '#recycle' \) -prune -o -type f -mmin +"$MIN_AGE_MIN" -print 2>/dev/null \
    | grep -iE "$VIDEO_EXT_RE" | sort)
log "Videos:   ${#FILES[@]}"
[ ${#FILES[@]} -gt 0 ] || { log "Nothing to do."; exit 0; }

if [ "$APPLY" = yes ]; then
    mkdir -p "$WORK" || { log "Error: cannot create $WORK"; exit 1; }
    setup_ffmpeg || exit 1
fi

n_ok=0; n_fail=0; n_kept=0; b_before=0; b_after=0; est_total=0
log ""
for f in "${FILES[@]}"; do
    read_info "$f"
    br=$(target_bitrate)
    rel="${f#"$SRC"/}"
    est=$(awk -v br="$br" -v d="$DUR" 'BEGIN{printf "%d", (br + 256e3) * d / 8}')
    info=$(awk -v w="$W" -v h="$H" -v fps="$FPS" -v d="$DUR" -v s="$SIZE" -v br="$br" 'BEGIN{
        printf "%sx%s %.2f fps %.0fs %.0f Mb/s -> %.0f Mb/s", w, h, fps, d, (d > 0 ? s * 8 / d / 1e6 : 0), br / 1e6 }')

    if [ "$APPLY" != yes ]; then
        log "WOULD COMPRESS: $rel | $info | $(human "$SIZE") -> ~$(human "$est")"
        est_total=$((est_total + est)); b_before=$((b_before + ${SIZE%.*}))
        continue
    fi
    if [ "$DUR" = 0 ] || [ "$W" = 0 ]; then
        dest=$(park "$f" failed); n_fail=$((n_fail + 1))
        log "FAILED: $rel | cannot read length/size of the video -> $dest"; continue
    fi

    base="${f##*/}"; base="${base%.*}"
    tmp="$WORK/${base}.compressing.mp4"
    rm -f "$tmp"
    pf=$(pix_fmt "$f")
    log "COMPRESSING: $rel | $info${pf:+ | $pf}"
    reason=""; ENCODER=""; new_size=0
    t0=$(date +%s)
    if ! encode "$f" "$tmp" "$br" "$pf" || [ ! -s "$tmp" ]; then
        reason="ffmpeg failed: $(grep -iE 'error|invalid|failed' "$WORK/ffmpeg.log" | tail -1)"
    else
        # metadata from the original: dates, camera, GPS, rotation
        # (_in_place: plain -overwrite_original makes a new file and sets its mode, which
        # drops the ACL inherited from the folder on Synology)
        "$EXIFTOOL" -q -q -overwrite_original_in_place -tagsFromFile "$f" -Keys:all -UserData:all -ItemList:all \
            -Make -Model -CreateDate -ModifyDate -TrackCreateDate -TrackModifyDate -MediaCreateDate \
            -MediaModifyDate -DateTimeOriginal -GPSCoordinates -Rotation "$tmp" >/dev/null 2>&1
        touch -r "$f" "$tmp"    # file date too: manage_images.sh may use it for the time zone
        new_dur=$("$EXIFTOOL" -n -s3 -Duration "$tmp" 2>/dev/null)
        new_size=$(stat -c %s "$tmp")
        if ! awk -v a="$DUR" -v b="${new_dur:-0}" 'BEGIN{ d = a - b; if (d < 0) d = -d; tol = a / 100; if (tol < 1) tol = 1; exit !(d <= tol) }'; then
            reason="length differs: ${DUR}s -> ${new_dur:-?}s"
        elif [ $(( new_size * 100 )) -gt $(( ${SIZE%.*} * (100 - MIN_GAIN_PCT) )) ]; then
            reason="KEEP"
        else
            p_orig=$(planned_name "$f"); p_new=$(planned_name "$tmp")
            [ -n "$p_orig" ] && [ "$p_orig" = "$p_new" ] || reason="archive name differs: '${p_orig:-none}' -> '${p_new:-none}'"
        fi
    fi
    secs=$(( $(date +%s) - t0 ))

    if [ "$reason" = KEEP ]; then
        # compression gains too little: the original goes on as it is
        rm -f "$tmp"
        dest=$(free_name "$base" "${f##*.}")
        mv -n "$f" "$dest" && n_kept=$((n_kept + 1))
        log "  KEPT ORIGINAL (result $(human "$new_size"), less than ${MIN_GAIN_PCT}% smaller) -> $dest"
    elif [ -n "$reason" ]; then
        rm -f "$tmp"
        dest=$(park "$f" failed); n_fail=$((n_fail + 1))
        log "  FAILED: $reason -> $dest"
    else
        # owner of the original; no chmod: on Synology it drops the ACL the file inherited
        # from its folder (mode 000/700 instead of the share's permissions)
        chown "$(stat -c %u:%g "$f")" "$tmp" 2>/dev/null
        dest=$(free_name "$base" mp4)
        if mv -n "$tmp" "$dest" && [ -e "$dest" ]; then
            done_path=$(park "$f" done)
            n_ok=$((n_ok + 1)); b_before=$((b_before + ${SIZE%.*})); b_after=$((b_after + new_size))
            log "  OK ($ENCODER, ${secs}s): $(human "$SIZE") -> $(human "$new_size") ($p_new) -> $dest; original -> $done_path"
        else
            rm -f "$tmp"; n_fail=$((n_fail + 1))
            log "  FAILED: cannot place the result in $OUT (original left in place)"
        fi
    fi
done
rm -rf "$WORK" 2>/dev/null

log ""
log "======================================"
if [ "$APPLY" = yes ]; then
    log "Compressed:      $n_ok"
    [ "$n_ok" -gt 0 ] && log "  size:          $(human "$b_before") -> $(human "$b_after") (saved $(human $((b_before - b_after))))"
    log "Kept original:   $n_kept (compression would gain too little)"
    log "Failed:          $n_fail$([ "$n_fail" -gt 0 ] && echo "  (originals in $SRC/failed)")"
    log "Originals of compressed videos: $SRC/done (delete when you have checked the results)"
else
    log "Would compress:  ${#FILES[@]} videos, $(human "$b_before") -> ~$(human "$est_total")"
    log "Nothing was changed. Run again with --apply to compress."
fi
log "======================================"
log "Log: $LOG"
