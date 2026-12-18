#!/usr/bin/env bash
set -euo pipefail

arch=$(uname -m)
case "$arch" in
	aarch64) release_arch=arm64 ;;
	x86_64)  release_arch=x64 ;;
	*)
		echo "unsupported architecture: $arch" >&2
		exit 1
		;;
esac

archives=${1:-build/release}
archive="$archives/rift-linux-$release_arch.tar.gz"
[[ -f $archive ]] || {
	echo "missing release archive: $archive (run 'just bundle' first)" >&2
	exit 1
}

out="$PWD/build/package-tests"
rm -rf "$out"
mkdir -p "$out/rift-clipboard-bin" "$out/rift-clipboard-git"

digest=$(sha256sum "$archive" | cut -d' ' -f1)
placeholder=$(printf '0%.0s' {1..64})
if [[ $release_arch == arm64 ]]; then
	sha_x64=$placeholder
	sha_arm64=$digest
else
	sha_x64=$digest
	sha_arm64=$placeholder
fi

sed \
	-e "s/@VERSION@/0.0.0/g" \
	-e "s/@SHA256_X86_64@/$sha_x64/g" \
	-e "s/@SHA256_AARCH64@/$sha_arm64/g" \
	packaging/aur/rift-clipboard-bin/PKGBUILD.in > "$out/rift-clipboard-bin/PKGBUILD"
cp packaging/aur/rift-clipboard-git/PKGBUILD "$out/rift-clipboard-git/PKGBUILD"

for pkg in rift-clipboard-bin rift-clipboard-git; do
	cp packaging/aur/rift.install "$out/$pkg/rift.install"
	makepkg --dir "$out/$pkg" --printsrcinfo > "$out/$pkg/.SRCINFO"
done

cp "$archive" "$out/rift-clipboard-bin/rift-clipboard-bin-0.0.0-linux-$release_arch.tar.gz"
makepkg --dir "$out/rift-clipboard-bin" --force --noconfirm

mkdir -p "$out/rift-clipboard-git/src/rift"
tar --exclude='./.git' --exclude='./build' -cf - . | tar -xf - -C "$out/rift-clipboard-git/src/rift"
git_flags=(--dir "$out/rift-clipboard-git" --noextract --force --noconfirm)
if ! pacman -T 'odin>=dev_2026_12' >/dev/null 2>&1; then
	git_flags+=(--nodeps)
fi
makepkg "${git_flags[@]}"

for pkg in rift-clipboard-bin rift-clipboard-git; do
	dir="$out/$pkg"
	if command -v namcap >/dev/null; then
		report=$(namcap "$dir/PKGBUILD" "$dir/"*.pkg.tar.*)
		printf '%s\n' "$report"
		if [[ $report == *' E: '* ]]; then exit 1; fi
	fi
	root="$dir/pkg/$pkg"
	test -x "$root/usr/bin/rift"
	test -f "$root/usr/lib/systemd/user/rift.service"
	test -s "$root/usr/share/licenses/$pkg/LICENSE"
	test -s "$root/usr/share/doc/$pkg/README.md"
	"$root/usr/bin/rift" --version
done
