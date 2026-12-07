package rift

import "core:strings"

Stored_Format :: struct {
	mime:    string,
	payload: string,
	size:    u64,
	hash:    string,
}

Clipboard_Image :: struct {
	mime:   string,
	path:   string,
	width:  int,
	height: int,
	size:   u64,
}

Clipboard_File :: struct {
	path:      string,
	name:      string,
	extension: string,
	mime:      string,
	category:  string,
	size:      u64,
	directory: bool,
}

History_Item :: struct {
	id:              string,
	created_at_ms:   u64,
	last_used_at_ms: u64,
	sensitive:       bool,
	complete:        bool,
	stored_bytes:    u64,
	format_count:    int,
	formats:         []Stored_Format,
	text_preview:    Maybe(string) `json:",omitempty"`,
	text_truncated:  bool,
	file:            Maybe(Clipboard_File) `json:",omitempty"`,
	image:           Maybe(Clipboard_Image) `json:",omitempty"`,
}

History_Index :: struct {
	version: u32,
	items:   [dynamic]History_Item,
}

stored_format_destroy :: proc(f: Stored_Format, allocator := context.allocator) {
	delete(f.mime, allocator)
	delete(f.payload, allocator)
	delete(f.hash, allocator)
}

stored_format_clone :: proc(f: Stored_Format, allocator := context.allocator) -> Stored_Format {
	return {
		mime = strings.clone(f.mime, allocator),
		payload = strings.clone(f.payload, allocator),
		size = f.size,
		hash = strings.clone(f.hash, allocator),
	}
}

clipboard_image_clone :: proc(
	img: Clipboard_Image,
	allocator := context.allocator,
) -> Clipboard_Image {
	out := img
	out.mime = strings.clone(img.mime, allocator)
	out.path = strings.clone(img.path, allocator)
	return out
}

clipboard_image_destroy :: proc(img: Clipboard_Image, allocator := context.allocator) {
	delete(img.mime, allocator)
	delete(img.path, allocator)
}

clipboard_file_clone :: proc(
	file: Clipboard_File,
	allocator := context.allocator,
) -> Clipboard_File {
	return {
		path = strings.clone(file.path, allocator),
		name = strings.clone(file.name, allocator),
		extension = strings.clone(file.extension, allocator),
		mime = strings.clone(file.mime, allocator),
		category = strings.clone(file.category, allocator),
		size = file.size,
		directory = file.directory,
	}
}

clipboard_file_destroy :: proc(file: Clipboard_File, allocator := context.allocator) {
	delete(file.path, allocator)
	delete(file.name, allocator)
	delete(file.extension, allocator)
	delete(file.mime, allocator)
	delete(file.category, allocator)
}

history_item_clone :: proc(item: History_Item, allocator := context.allocator) -> History_Item {
	out := item
	out.id = strings.clone(item.id, allocator)
	fmts := make([]Stored_Format, len(item.formats), allocator)
	for f, i in item.formats {
		fmts[i] = stored_format_clone(f, allocator)
	}
	out.formats = fmts
	if preview, ok := item.text_preview.?; ok {
		out.text_preview = strings.clone(preview, allocator)
	}
	if file, ok := item.file.?; ok {
		out.file = clipboard_file_clone(file, allocator)
	}
	if img, ok := item.image.?; ok {
		out.image = clipboard_image_clone(img, allocator)
	}
	return out
}

history_item_destroy :: proc(item: History_Item, allocator := context.allocator) {
	delete(item.id, allocator)
	for f in item.formats {
		stored_format_destroy(f, allocator)
	}
	delete(item.formats, allocator)
	if preview, ok := item.text_preview.?; ok {
		delete(preview, allocator)
	}
	if file, ok := item.file.?; ok {
		clipboard_file_destroy(file, allocator)
	}
	if img, ok := item.image.?; ok {
		clipboard_image_destroy(img, allocator)
	}
}

history_index_destroy :: proc(idx: ^History_Index) {
	for item in idx.items {
		history_item_destroy(item, idx.items.allocator)
	}
	delete(idx.items)
}
