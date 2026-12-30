#!/bin/bash
set -euo pipefail
SDK="$1"
CFLAGS="-arch arm64e -isysroot $SDK -miphoneos-version-min=15.0 -O2 -fobjc-arc"
rm -rf build
mkdir -p build/root/Library/MobileSubstrate/DynamicLibraries
clang $CFLAGS -dynamiclib Tweak.m -framework Foundation -framework UIKit -o build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.dylib
cp SafariDownloadClear.plist build/root/Library/MobileSubstrate/DynamicLibraries/
codesign -f -s - build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.dylib
find build/root -type d -exec chmod 755 {} +
chmod 755 build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.dylib
chmod 644 build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.plist
! grep -q '^$' control
test -s build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.dylib
# 校验真 dylib（filetype 6），排除 dSYM 空壳
python3 - <<'PY'
import struct
d=open('build/root/Library/MobileSubstrate/DynamicLibraries/SafariDownloadClear.dylib','rb').read()
magic,=struct.unpack('<I',d[:4]); assert magic==0xfeedfacf, hex(magic)
ft,=struct.unpack('<I',d[12:16]); assert ft==6, ft
assert b'__DWARF' not in d
assert b'_clearAllDownloads' in d and b'DownloadsViewController' in d
print('dylib ok', len(d))
PY
VER=$(awk '/^Version:/{print $2; exit}' control)
bash scripts/pack-deb.sh build/root control "com.safaridownloadclear_${VER}_iphoneos-arm64e.deb"
ls -lh *.deb
