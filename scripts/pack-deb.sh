#!/bin/bash
set -euo pipefail
ROOT="$1"; CONTROL="$2"; OUT="$3"
TMP=$(mktemp -d)
grep -v '^$' "$CONTROL" > "$TMP/control"
SIZE=$(du -sk "$ROOT" | cut -f1)
echo "Installed-Size: $SIZE" >> "$TMP/control"
tar -czf "$TMP/control.tar.gz" -C "$TMP" control
tar -czf "$TMP/data.tar.gz" -C "$ROOT" .
printf '2.0\n' > "$TMP/debian-binary"
rm -f "$OUT"
# Write GNU ar format manually: macOS `ar` produces BSD ar which Sileo cannot read.
python3 - "$OUT" "$TMP/debian-binary" "$TMP/control.tar.gz" "$TMP/data.tar.gz" << 'PYEOF'
import os, sys
out, members = sys.argv[1], sys.argv[2:]
with open(out, "wb") as f:
    f.write(b"!<arch>\n")
    for path in members:
        data = open(path, "rb").read()
        name = (os.path.basename(path) + "/").encode()
        header = name.ljust(16, b" ") + b"0".ljust(12, b" ") + b"0".ljust(6, b" ") + b"0".ljust(6, b" ") + b"100644".ljust(8, b" ") + str(len(data)).encode().ljust(10, b" ") + b"`\n"
        assert len(header) == 60
        f.write(header)
        f.write(data)
        if len(data) % 2:
            f.write(b"\n")
PYEOF
rm -rf "$TMP"
