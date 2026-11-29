#!/bin/bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/SACD"
rev=39c4c12add56470dd27911cb22a8e49c3d4f5ec4
echo '98c8b6660cd92b51e00313756edc70aff8b1235a22cf11b08d96e1123215bbb3  upstream.tar.gz' | shasum -a 256 -c -
mkdir -p build
tar -xzf upstream.tar.gz -C build
src="build/sacd-extract-$rev/src"
# The stock CLI waits on user interaction before destroy(), which interrupts
# then joins. Our one-shot frontend only needs to join the selected track.
sed '/^    scarletbook_output_interrupt(output);/d' "$src/libsacd/scarletbook_output.c" > build/output.c
sdk=$(xcrun --sdk macosx --show-sdk-path)
sources=(driver.m build/output.c "$src"/lib{common,dstdec,id3}/*.c)
for f in "$src"/libsacd/*.c; do
    [[ $f == */scarletbook_output.c ]] || sources+=("$f")
done
dest=../../Helpers
mkdir -p "$dest"
xcrun clang -O2 -std=gnu11 -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -isysroot "$sdk" -I"$sdk/usr/include/libxml2" -I"$src" -I"$src/libcommon" \
    -I"$src/libdstdec" -I"$src/libid3" -I"$src/libsacd" \
    -Wno-deprecated-declarations -Wno-unused-value \
    "${sources[@]}" -framework Foundation -liconv -lxml2 -o build/sacd_extract
install -m 755 build/sacd_extract "$dest/sacd_extract"
