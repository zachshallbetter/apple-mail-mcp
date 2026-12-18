#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "Usage: $0 <git-revision> [core-modules|xcode-targets]" >&2
  exit 2
fi

projection=${2:-core-modules}
case "$projection" in
  core-modules|xcode-targets) ;;
  *)
    echo "Unknown diagram: $projection" >&2
    exit 2
    ;;
esac

cd "$(git rev-parse --show-toplevel)"
rev=$(git rev-parse --verify --end-of-options "$1^{commit}")
tmp=$(mktemp -d docs/diagrams/.refresh.XXXXXX)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

"${PROJECTIONS_BIN:-projections}" show "$rev" -p "$projection" --definition-revision working-tree --theme dark --png "$tmp/$projection-dark.png"
mv "$tmp/$projection-dark.png" "docs/diagrams/$projection-dark.png"
printf 'Rendered %s at %s\n' "$projection" "$rev"
