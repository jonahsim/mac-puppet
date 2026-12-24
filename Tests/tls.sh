#!/bin/zsh -f
# Builds and runs tls.swift against Shared/VideoProtocol.swift. Loopback
# only, with made-up keys.
here=${0:A:h}
out=$(mktemp -d)
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
cp $here/tls.swift $out/main.swift
xcrun swiftc $out/main.swift $here/../Shared/VideoProtocol.swift -o $out/test || exit 1
$out/test
result=$?
rm -rf $out
exit $result
