#!/usr/bin/env bash
# Build a temporary MELPA recipe in a Guix container and exercise the
# installed package, native compilation, and local Rust module build.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
melpa=${MELPA_DIR:-"$repo/../melpa"}
guix=${GUIX:-guix}

if ! command -v "$guix" >/dev/null 2>&1; then
  echo "guix was not found; set GUIX or install Guix" >&2
  exit 127
fi
melpa=$(cd "$melpa" && pwd)

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fd-fairy-melpa.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/source" "$tmp/recipes" "$tmp/packages" "$tmp/working" \
         "$tmp/home" "$tmp/cache" "$tmp/cargo" "$tmp/tmp"

tar -C "$repo" \
  --exclude=.git --exclude=target --exclude=scratch --exclude='*.elc' \
  -cf - . | tar -C "$tmp/source" -xf -

git -C "$tmp/source" init -q
git -C "$tmp/source" add -A
git -C "$tmp/source" \
  -c user.name='fd-fairy test' \
  -c user.email='fd-fairy-test@example.invalid' \
  commit -qm 'MELPA test snapshot'

cat > "$tmp/recipes/fd-fairy" <<EOF
(fd-fairy
 :fetcher git
 :url "file://$tmp/source"
 :files ("fd-fairy.el" "Cargo.toml" "Cargo.lock" "src" "COPYING" "README.org"))
EOF

echo "Running MELPA recipe test in a Guix container..."
"$guix" shell --container --network \
  --expose="$melpa" \
  --expose="$repo" \
  --share="$tmp" \
  emacs rust rust:cargo gcc-toolchain pkg-config nss-certs emacs-compat \
  git coreutils tar gzip bash \
  -- env \
     HOME="$tmp/home" \
     XDG_CACHE_HOME="$tmp/cache" \
     CARGO_HOME="$tmp/cargo" \
     TMPDIR="$tmp/tmp" \
     FD_FAIRY_TEST_TMP="$tmp" \
     FD_FAIRY_TEST_MELPA="$melpa" \
     FD_FAIRY_TEST_REPO="$repo" \
     emacs -Q --batch \
       -L "$melpa/package-build" \
       -l "$repo/scripts/melpa-test.el"
