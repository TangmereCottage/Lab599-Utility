#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build validation
clang -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fobjc-arc -mmacosx-version-min=12.0 \
 -framework Foundation -IHeaders -ISources tests/RigctlServerTests.m Sources/TX500RigctlServer.m \
 Sources/TX500StationCore.m Sources/TX500VoiceCATRadio.m Sources/Lab599SerialPort.m -o build/RigctlServerTests
./build/RigctlServerTests
clang -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fobjc-arc -mmacosx-version-min=12.0 \
 -framework Cocoa -framework CoreAudio -framework WebKit -IHeaders -ISources tests/WinlinkTests.m \
 Sources/TX500WinlinkController.m Sources/TX500XaraModem.m -o build/WinlinkTests
TX500_TEST_MODE=1 ./build/WinlinkTests
