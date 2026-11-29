Muse's sacd_extract is a modified frontend, not the upstream command line.
Upstream: https://github.com/Sound-Linux-More/sacd-extract
Revision: 39c4c12add56470dd27911cb22a8e49c3d4f5ec4
SACD Ripper copyright 2010–2015, respective authors. No warranty.

The corresponding upstream source, with all original per-file notices, is in
Scripts/SACD/upstream.tar.gz. The local frontend is Scripts/SACD/driver.m.
Scripts/build-sacd.sh verifies the archive, adapts the worker join and builds
Helpers/sacd_extract offline with the macOS SDK and Apple Clang. It is installed
as Muse.app/Contents/MacOS/sacd_extract, a separate executable.

Release gate: upstream supplies GPL version 2 (many files specify GPL-2.0-or-
later). Distributing the binary requires satisfying applicable corresponding-
source obligations; shipping license texts alone is not sufficient. Include
the exact archive, frontend and build script with your source distribution.

The MPEG-4 reference DST decoder has a separate, conformance-limited grant and
a patent warning (SACD-DST-reference.txt). Do not assume the whole helper is
unconditionally GPL-licensed or cleared for redistribution. Review MPEG-4
conformance, patents, and compatibility of the grants before external release.
