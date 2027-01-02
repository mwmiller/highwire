#!/bin/sh
# Build the macOS CoreBluetooth helper into priv/ble/highwire-ble-macos.
# Runs on macOS only; the BLE adapter is macOS-only for now.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/native/macos/ble/HighWireBle.swift"
out_dir="$root/priv/ble"
out="$out_dir/highwire-ble-macos"

mkdir -p "$out_dir"

swiftc -O -o "$out" "$src" \
  -framework Foundation \
  -framework CoreBluetooth

codesign --force --sign - "$out" 2>/dev/null || true
echo "built $out"
