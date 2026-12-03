#!/usr/bin/env bash
# Builds the compiler for this machine's system, attaches it to a GitHub release and records it in
# prebuilt.json, from where flake.nix downloads it. Commit and push prebuilt.json afterwards.
#
# Usage: ci/release.sh [--dry-run]   (--dry-run builds the archive, and publishes nothing)
set -euo pipefail
cd "$(dirname "$0")/.."

dry_run=${1:-}
repo=OmarSiwy/Temp_Zig_Fork
system=$(nix eval --raw --impure --expr builtins.currentSystem)
source=$(nix eval --raw ".#sourceId.$system")
tag="zig-${source%%-*}"
file="zig-$system.tar.xz"

# A release must match a commit that others can fetch.
if [ "$dry_run" != --dry-run ]; then
    [ -z "$(git status --porcelain)" ] || { echo "commit your changes first"; exit 1; }
    git fetch -q origin
    git merge-base --is-ancestor HEAD "@{upstream}" || { echo "push your commits first"; exit 1; }
fi

out=$(nix build --no-link --print-out-paths .#from-source)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -C "$out" --sort=name --owner=0 --group=0 --mtime=@1 --transform "s,^\.,zig," -cf - . | xz -T0 -6 >"$tmp/$file"
hash=$(nix hash file "$tmp/$file")
echo "$file: $(du -h "$tmp/$file" | cut -f1), $hash"
if [ "$dry_run" = --dry-run ]; then cp "$tmp/$file" .; exit; fi

gh release view "$tag" -R "$repo" >/dev/null 2>&1 ||
    gh release create "$tag" -R "$repo" --prerelease --target "$(git rev-parse HEAD)" \
        --title "Compiler for $(git rev-parse --short HEAD)" --notes "Used by flake.nix. Built by ci/release.sh."
gh release upload "$tag" "$tmp/$file" -R "$repo" --clobber

entry=$(nix run --inputs-from . nixpkgs#jq -- -n --arg source "$source" --arg hash "$hash" \
    --arg url "https://github.com/$repo/releases/download/$tag/$file" '$ARGS.named')
nix run --inputs-from . nixpkgs#jq -- --arg system "$system" --argjson entry "$entry" \
    '.[$system] = $entry' prebuilt.json >"$tmp/prebuilt.json"
cp "$tmp/prebuilt.json" prebuilt.json
echo "prebuilt.json updated: commit and push it"
