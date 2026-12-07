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
	if command -v shellcheck >/dev/null; then shellcheck scripts/*.sh && shellcheck --shell=bash --exclude=SC2034,SC2154 packaging/aur/rift-clipboard-bin/PKGBUILD.in packaging/aur/rift-clipboard-git/PKGBUILD; fi
	if command -v systemd-analyze >/dev/null; then systemd-analyze verify packaging/systemd/rift.service 2>/dev/null || true; fi

test-packaging: bundle
	bash scripts/test-packaging.sh
