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
INSTRUCTION_DIR="$PREFIX/share/lemurs/instructions"
LIB_DIR="$PREFIX/share/lemurs/lib"
mkdir -p "$BIN_DIR" "$INSTRUCTION_DIR" "$LIB_DIR" || die "cannot create installation directories"

install_file() {
  source_file=$1
  target_file=$2
  target_mode=$3
  temporary_file="$target_file.tmp.$$"
  cp "$source_file" "$temporary_file" || die "cannot stage $target_file"
  chmod "$target_mode" "$temporary_file" || die "cannot set permissions on $target_file"
  mv -f "$temporary_file" "$target_file" || die "cannot replace $target_file"
}

install_file "$SCRIPT_DIR/bin/lemurs" "$BIN_DIR/lemurs" 755
for instruction_name in principles.md maurice.md mort.md julien.md clover.md pr-review.md retrospective.md plan.md; do
  [ -f "$SCRIPT_DIR/instructions/$instruction_name" ] || die "instructions/$instruction_name is missing"
  install_file "$SCRIPT_DIR/instructions/$instruction_name" "$INSTRUCTION_DIR/$instruction_name" 644
done
[ -f "$SCRIPT_DIR/lib/jsonl-decode.awk" ] || die "lib/jsonl-decode.awk is missing"
install_file "$SCRIPT_DIR/lib/jsonl-decode.awk" "$LIB_DIR/jsonl-decode.awk" 644
[ -f "$SCRIPT_DIR/lib/coordination.py" ] || die "lib/coordination.py is missing"
install_file "$SCRIPT_DIR/lib/coordination.py" "$LIB_DIR/coordination.py" 644

install_file "$SCRIPT_DIR/lib/compactions.py" "$LIB_DIR/compactions.py" 644

install_file "$SCRIPT_DIR/lib/delivery.py" "$LIB_DIR/delivery.py" 644
install_file "$SCRIPT_DIR/lib/artifacts.py" "$LIB_DIR/artifacts.py" 644
install_file "$SCRIPT_DIR/lib/events.py" "$LIB_DIR/events.py" 644

printf 'Installed lemurs %s to %s\n' "$("$BIN_DIR/lemurs" --version | awk '{ print $2 }')" "$PREFIX"
