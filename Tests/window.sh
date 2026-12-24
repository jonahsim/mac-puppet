#!/bin/zsh -f
# Builds and runs window.swift, a simulated link, against
# Helper/FrameWindow.swift.
here=${0:A:h}
out=$(mktemp -d)
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
cp $here/window.swift $out/main.swift
xcrun swiftc -O $out/main.swift $here/../Helper/FrameWindow.swift -o $out/test || exit 1
$out/test
result=$?
rm -rf $out
exit $result
