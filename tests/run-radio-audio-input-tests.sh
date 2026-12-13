#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build validation
clang -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fobjc-arc -mmacosx-version-min=12.0 \
 -framework Cocoa -framework CoreAudio -framework AudioToolbox -IHeaders -ISources tests/RadioAudioInputTests.m Sources/TX500RadioAudioInput.m -o build/RadioAudioInputTests
./build/RadioAudioInputTests
