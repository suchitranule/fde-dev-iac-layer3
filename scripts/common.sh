#!/usr/bin/env bash
set -euo pipefail

write_sha256_checksum() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file"
  else
    echo "ERROR: sha256sum or shasum is required" >&2
    return 1
  fi
}