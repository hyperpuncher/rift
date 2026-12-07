set shell := ["bash", "-euo", "pipefail", "-c"]

arch := if arch() == "aarch64" { "arm64" } else { "x64" }
version := "0.3.0"

default:
	@just --list

fmt:
	odinfmt -w src

check:
	odin check src -vet -vet-cast -vet-style -vet-semicolon -vet-tabs
	odin check src -target:linux_arm64 -vet -vet-cast -vet-style -vet-semicolon -vet-tabs

test:
	mkdir -p build
	odin test src -out:build/rift-test -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

build profile="dev":
	#!/usr/bin/env bash
	set -euo pipefail
	out_dir="build/linux-{{arch}}/{{profile}}"
	mkdir -p "$out_dir"
	case "{{profile}}" in
		dev)
			odin build src -out:"$out_dir/rift" -debug -define:RIFT_VERSION={{quote(version)}}
			;;
		release)
			odin build src -out:"$out_dir/rift" -o:speed -source-code-locations:filename -no-rpath -extra-linker-flags:"-s" -define:RIFT_VERSION={{quote(version)}}
			;;
		*)
			echo "unknown profile: {{profile}} (expected dev or release)" >&2
			exit 1
			;;
	esac

dev *args: (build "dev")
	./build/linux-{{arch}}/dev/rift {{args}}

bundle: (build "release")
	#!/usr/bin/env bash
	set -euo pipefail
	stage="build/release/package"
	rm -rf "$stage"
	mkdir -p "$stage"
	cp "build/linux-{{arch}}/release/rift" README.md LICENSE packaging/systemd/rift.service "$stage/"
	tar -czf "build/release/rift-linux-{{arch}}.tar.gz" -C "$stage" rift rift.service README.md LICENSE

check-packaging:
	if command -v actionlint >/dev/null; then actionlint; fi
	if command -v shellcheck >/dev/null; then shellcheck --shell=bash --exclude=SC2034,SC2154 packaging/aur/rift-clipboard-bin/PKGBUILD.in packaging/aur/rift-clipboard-git/PKGBUILD; fi
	if command -v systemd-analyze >/dev/null; then systemd-analyze verify packaging/systemd/rift.service 2>/dev/null || true; fi

test-packaging: bundle
	#!/usr/bin/env bash
	set -euo pipefail
	out="$PWD/build/package-tests"
	rm -rf "$out"
	mkdir -p "$out/rift-clipboard-bin" "$out/rift-clipboard-git"
	placeholder=$(printf '0%.0s' {1..64})
	archive="build/release/rift-linux-{{arch}}.tar.gz"
	digest=$(sha256sum "$archive" | cut -d' ' -f1)
	if [[ "{{arch}}" == "arm64" ]]; then
		sha_x64="$placeholder"
		sha_arm64="$digest"
	else
		sha_x64="$digest"
		sha_arm64="$placeholder"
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
	cp "$archive" "$out/rift-clipboard-bin/rift-clipboard-bin-0.0.0-linux-{{arch}}.tar.gz"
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
