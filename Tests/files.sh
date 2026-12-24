#!/bin/zsh -f
set -eu
cd ${0:A:h}/..
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun swiftc Tests/files.swift Shared/{FileLink,FileShare,VideoProtocol}.swift Helper/FileBridge.swift -o "$out/files-test"
PYTHONPATH=Tools:${PYTHONPATH:-} python3 Tests/files.py "$out/files-test"
