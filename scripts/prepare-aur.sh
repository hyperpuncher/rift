#!/usr/bin/env bash
set -euo pipefail

version=${1:?release version required}
checksum_x86_64=${2:?x86-64 checksum required}
checksum_aarch64=${3:?arm64 checksum required}
out=${4:?output directory required}

[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
	echo "expected a stable release version" >&2
	exit 1
}
[[ $checksum_x86_64 =~ ^[[:xdigit:]]{64}$ && $checksum_aarch64 =~ ^[[:xdigit:]]{64}$ ]] || {
	echo "missing or invalid release asset digests" >&2
	exit 1
}

mkdir -p "$out/rift-clipboard-bin" "$out/rift-clipboard-git"
sed \
	-e "s/@VERSION@/$version/g" \
	-e "s/@SHA256_X86_64@/$checksum_x86_64/g" \
	-e "s/@SHA256_AARCH64@/$checksum_aarch64/g" \
	packaging/aur/rift-clipboard-bin/PKGBUILD.in > "$out/rift-clipboard-bin/PKGBUILD"
cp packaging/aur/rift-clipboard-git/PKGBUILD "$out/rift-clipboard-git/PKGBUILD"

for pkg in rift-clipboard-bin rift-clipboard-git; do
	cp packaging/aur/rift.install "$out/$pkg/rift.install"
	makepkg --dir "$out/$pkg" --printsrcinfo > "$out/$pkg/.SRCINFO"
done
