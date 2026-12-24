#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
flags=(-parse-as-library -swift-version 5)
if [[ "$(uname -s)" = Linux ]]; then
    printf '%s\n' 'module SQLite3 [system] { header "/usr/include/sqlite3.h" link "sqlite3" export * }' > "$tmpdir/module.modulemap"
    flags+=(-I "$tmpdir")
fi
swiftc -frontend -parse -swift-version 5 -target arm64-apple-ios17.0 Sources/*.swift
swiftc -frontend -parse -swift-version 5 -target arm64-apple-ios17.0-simulator Sources/*.swift Checks/PageCurlUITests.swift
swiftc "${flags[@]}" Sources/ComicTypes.swift Sources/WebDAV.swift Checks/WebDAVConnectionCheck.swift -o "$tmpdir/dav"
"$tmpdir/dav"
swiftc "${flags[@]}" -D STATISTICS_CHECK Sources/ReadingStatistics.swift -lsqlite3 -o "$tmpdir/statistics"
"$tmpdir/statistics"
swiftc "${flags[@]}" -D TRANSFER_CHECK Sources/ComicTypes.swift Sources/Transfers.swift -o "$tmpdir/transfer"
"$tmpdir/transfer"
swiftc "${flags[@]}" Sources/ComicTypes.swift Sources/WebDAV.swift Sources/OPDS.swift Checks/CatalogCheck.swift -o "$tmpdir/catalog"
"$tmpdir/catalog"
swiftc "${flags[@]}" -D COMIC_RASTER_CHECK Sources/ComicTypes.swift Sources/ComicPages.swift Checks/PageTurnPlanCheck.swift -o "$tmpdir/turn"
"$tmpdir/turn"
swiftc "${flags[@]}" Sources/ComicTypes.swift Sources/WebDAV.swift Sources/AudioTypes.swift Sources/AudioCatalog.swift Checks/AudioCatalogCheck.swift -lsqlite3 -o "$tmpdir/audio"
"$tmpdir/audio"
swiftc "${flags[@]}" Sources/ComicTypes.swift Sources/WebDAV.swift Sources/AudioTypes.swift Sources/AudioCatalog.swift Sources/AudioQueue.swift Checks/AudioQueueCheck.swift -lsqlite3 -o "$tmpdir/audioqueue"
"$tmpdir/audioqueue"
