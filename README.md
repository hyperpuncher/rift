# rift

lightweight multi-format clipboard manager for wayland

## features

- preserves every mime format in a clipboard offer
- restores files, images, text, and mixed offers correctly
- keeps the current clipboard alive after its source exits
- content-addressed filesystem history with payload deduplication
- file metadata, image dimensions with direct file paths, and masked sensitive entries
- persistent newline-delimited json api with atomic snapshots and live deltas
- one native process with zero third-party dependencies, no gui toolkit, and no database

## built with

- [odin](https://odin-lang.org/)

## compatibility

> requires a wayland compositor exposing `wlr-data-control-unstable-v1`

supported compositors include hyprland, sway, niri, river, labwc, and other wlroots-based compositors.

one rift daemon replaces `wl-clip-persist`, `cliphist`, and `wl-paste --watch` pipelines. it does not replace `wl-clipboard` (`wl-copy` and `wl-paste`).

## install

### arch

```sh
paru -S rift-clipboard-bin
```

```sh
paru -S rift-clipboard-git
```

enable the user service:

```sh
systemctl --user enable --now rift.service
```

### other linux distributions

download the archive for your architecture from [releases](https://github.com/hyperpuncher/rift/releases/latest):

```sh
tar -xzf rift-linux-x64.tar.gz
sudo install -Dm755 rift /usr/local/bin/rift
install -Dm644 rift.service ~/.config/systemd/user/rift.service
systemctl --user daemon-reload
systemctl --user enable --now rift.service
```

> systems without systemd can start `rift daemon` from compositor or session autostart

## usage

| command | action |
| --- | --- |
| `rift daemon` | run the clipboard daemon |
| `rift list [--json]` | list history from newest to oldest |
| `rift show <id>` | print item metadata as json |
| `rift read <id> --mime <type>` | write one raw payload to stdout |
| `rift use <id>` | restore an item with all its formats |
| `rift delete <id>` | remove one history item |
| `rift clear` | remove all history |
| `rift watch` | stream history change events as newline-delimited json |
| `rift status` | show daemon, storage, and limit information |

unique id prefixes are accepted.

## configuration

rift creates `$XDG_CONFIG_HOME/rift/config.json` (or `~/.config/rift/config.json`) on first run:

```json
{
  "max_items": 300,
  "max_item_mib": 256,
  "max_history_mib": 2048,
  "stream_timeout_seconds": 3,
  "mime_retries": 1,
  "sensitive_timeout_seconds": 600
}
```

restart the daemon after changing the file.

## storage and api

history is stored under `$XDG_STATE_HOME/rift` (or `~/.local/state/rift`):

```text
rift/
├── index.bin
└── items/<id>/
    └── payload-*
```

image payloads keep canonical extensions (`payload-0.png`, `payload-0.jpg`, `payload-0.webp`) and expose `image.path` for direct previewing. text items include up to 4 KiB in `text_preview` with a `text_truncated` flag.

the private newline-delimited json api listens on `$XDG_RUNTIME_DIR/rift.sock` and accepts persistent connections:

- `{"command":"subscribe"}` streams revisioned `history_changed` events (`stored` includes `item` and any `evicted` ids, `activated` includes `item`, `deleted` includes `id`, `cleared` resets history).
- `{"command":"subscribe","snapshot":true}` returns `{revision, items}` atomically in the initial response before streaming subsequent events.
- `list`, `show`, `use`, `delete`, `clear`, and `status` can be sent over the same socket.

## development

> requires odin (`dev-2026-12+`) and just

```sh
just check
just test
just build
```

## license

mit
