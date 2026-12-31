#!/usr/bin/env bash

set -u

PREFIX=""
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd -P)

usage() {
  printf '%s\n' 'Usage: install.sh [--prefix DIR]'
}

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix)
      [ "$#" -ge 2 ] || die "--prefix requires a directory"
      PREFIX=$2
      shift 2
      ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

if [ -z "$PREFIX" ]; then
  [ -n "${HOME:-}" ] || die "HOME is not set; pass --prefix DIR"
  PREFIX="$HOME/.local"
fi
[ -f "$SCRIPT_DIR/bin/lemurs" ] || die "bin/lemurs is missing"

BIN_DIR="$PREFIX/bin"
VERSION=$(sed -n 's/^LEMURS_VERSION="\(.*\)"$/\1/p' "$SCRIPT_DIR/bin/lemurs")
[ -n "$VERSION" ] || die "bin/lemurs carries no LEMURS_VERSION"
# The shared copies serve older builds; a running build reads versions/<its version>, which later installs keep.
# ponytail: earlier versions/ directories are never pruned (about 0.5 MB each); prune old ones if that grows.
SHARE_DIRS=("$PREFIX/share/lemurs/versions/$VERSION" "$PREFIX/share/lemurs")

install_file() {
  source_file=$1
  target_file=$2
  target_mode=$3
  temporary_file="$target_file.tmp.$$"
  cp "$source_file" "$temporary_file" || die "cannot stage $target_file"
  chmod "$target_mode" "$temporary_file" || die "cannot set permissions on $target_file"
  mv -f "$temporary_file" "$target_file" || die "cannot replace $target_file"
}

for share_dir in "${SHARE_DIRS[@]}"; do
  mkdir -p "$share_dir/instructions" "$share_dir/lib" || die "cannot create installation directories"
  for instruction_name in principles.md maurice.md mort.md julien.md clover.md pr-review.md retrospective.md plan.md; do
    [ -f "$SCRIPT_DIR/instructions/$instruction_name" ] || die "instructions/$instruction_name is missing"
    install_file "$SCRIPT_DIR/instructions/$instruction_name" "$share_dir/instructions/$instruction_name" 644
  done
  for lib_name in jsonl-decode.awk coordination.py compactions.py delivery.py artifacts.py events.py; do
    [ -f "$SCRIPT_DIR/lib/$lib_name" ] || die "lib/$lib_name is missing"
    install_file "$SCRIPT_DIR/lib/$lib_name" "$share_dir/lib/$lib_name" 644
  done
done
mkdir -p "$BIN_DIR" || die "cannot create installation directories"
install_file "$SCRIPT_DIR/bin/lemurs" "$BIN_DIR/lemurs" 755

printf 'Installed lemurs %s to %s\n' "$("$BIN_DIR/lemurs" --version | awk '{ print $2 }')" "$PREFIX"
