#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
common=(Sources/Model.swift Sources/Motion.swift Sources/GLB.swift)
xcrun swiftc -O -swift-version 5 "${common[@]}" Tests/LoaderTests.swift -o .build/LoaderTests
.build/LoaderTests "$@"
xcrun swiftc -O -swift-version 5 "${common[@]}" Sources/{Shader,Renderer,Textures}.swift Tests/RenderTests.swift -o .build/RenderTests
.build/RenderTests "$@"
if [[ ${CHECK_SYSTEM:-0} == 1 && $# -gt 0 ]]; then
    xcrun swiftc -parse-as-library -swift-version 5 Tests/ThumbnailTests.swift -o .build/ThumbnailTests
    .build/ThumbnailTests "$@"
fi
