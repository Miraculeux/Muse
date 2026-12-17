#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=7.1.3
work="$PWD/.build/decoder"
mkdir -p "$work" Helpers Licenses
archive="$work/ffmpeg-$version.tar.xz"
if [[ -f "$PWD/ThirdParty/ffmpeg-$version.tar.xz" ]]; then archive="$PWD/ThirdParty/ffmpeg-$version.tar.xz"; fi
if [[ ! -f "$archive" ]]; then
  curl -fL --retry 3 "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz" -o "$archive.part"
  mv "$archive.part" "$archive"
fi
echo "f0bf043299db9e3caacb435a712fc541fbb07df613c4b893e8b77e67baf3adbe  $archive" | shasum -a 256 -c -
tar -xf "$archive" -C "$work"
root="$PWD"
cd "$work/ffmpeg-$version"
(cd "$root"; git apply --unidiff-zero --directory=".build/decoder/ffmpeg-$version" Scripts/decoder-seek.patch)
export MACOSX_DEPLOYMENT_TARGET=14.0
/bin/dash ./configure --disable-everything --disable-autodetect --disable-network \
  --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --enable-ffmpeg \
  --enable-protocol=file,pipe --enable-demuxer=dsf,iff,flac,ogg --enable-parser=flac,vorbis,opus \
  --enable-decoder=dsd_lsbf,dsd_lsbf_planar,dsd_msbf,dsd_msbf_planar,dst,flac,vorbis,opus \
  --enable-filter=abuffer,abuffersink,aresample,aformat,anull,atrim \
  --enable-encoder=pcm_f32le,pcm_s24le --enable-muxer=pcm_f32le,pcm_s24le
make -j"$(sysctl -n hw.logicalcpu)" ffmpeg
install -m 755 ffmpeg "$root/Helpers/muse-decoder"
cp COPYING.LGPLv2.1 "$root/Licenses/FFmpeg-LGPL-2.1.txt"
