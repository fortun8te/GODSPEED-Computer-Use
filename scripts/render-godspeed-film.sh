#!/bin/bash
# Render synthetic AppKit windows through the native pointer and rim. No live desktop access.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-$(mktemp -d "${TMPDIR:-/tmp}/godspeed-film.XXXXXX")}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
command -v ffmpeg >/dev/null
command -v ffprobe >/dev/null
command -v img2webp >/dev/null
GODSPEED_FILM="$out" swift test -j 3 --filter 'GodspeedFilmTests/testProductFilm'
cd "$out"
for name in godspeed-film feedback; do
    test -s "$name.mp4"
    ffprobe -v error -show_entries stream=codec_name,width,height,nb_frames,duration,r_frame_rate -of default=nw=1 "$name.mp4" > "$name.check"
    cat "$name.check"
    ffmpeg -threads 3 -loglevel error -xerror -i "$name.mp4" -f null -
    if [ "$name" = godspeed-film ]; then
        scratch="$(mktemp -d "$out/hero.XXXXXX")"
        ffmpeg -v error -threads 2 -filter_threads 2 -y -i "$name.mp4" -vf "fps=20,scale=960:540:flags=lanczos" -threads 2 -compression_level 1 "$scratch/%04d.png"
        img2webp -loop 0 -lossy -q 87 -m 3 -d 50 "$scratch"/*.png -o godspeed-hero.webp
        rm "$scratch"/*.png
        rmdir "$scratch"
        ffmpeg -v error -y -threads 3 -i "$name.mp4" -c:v libx264 -preset fast -crf 18 -pix_fmt yuv420p -threads 4 -movflags +faststart -an godspeed-small.mp4
        mv godspeed-small.mp4 "$name.mp4"
        continue
    fi
    gif=feedback.gif; width=840; fps=15
    # Global palette, anchored dither. Two passes bound memory on the full-length film.
    filters="fps=$fps,scale=$width:-1:flags=lanczos"
    ffmpeg -v error -filter_threads 2 -threads 3 -y -i "$name.mp4" -vf "$filters,palettegen=stats_mode=full:reserve_transparent=0" -frames:v 1 "$name-palette.png"
    ffmpeg -v error -filter_complex_threads 2 -threads 3 -y -i "$name.mp4" -i "$name-palette.png" -lavfi "[0:v]$filters[v];[v][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" -loop 0 "$gif"
    ffprobe -v error -count_frames -select_streams v:0 -show_entries stream=width,height,duration,nb_read_frames "$gif"
    du -h "$gif"
done

printf "Rendered film and loops in %s\n" "$out"
