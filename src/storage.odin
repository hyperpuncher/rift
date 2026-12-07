package rift

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:unicode/utf8"

HASH_SIZE :: sha2.DIGEST_SIZE_256
TEXT_PREVIEW_MAX_BYTES :: 4096

INDEX_MAGIC :: [4]u8{'R', 'I', 'F', 'T'}
INDEX_BIN_VERSION :: u32(4)
INDEX_HEADER_SIZE :: 24

Index_Header :: struct {
	item_count:         int,
	total_stored_bytes: u64,
}

Limits :: struct {
	max_items:         int,
	max_item_bytes:    u64,
	max_history_bytes: u64,
}

limits_from_config :: proc(cfg: Config) -> Limits {
	return {
		max_items = cfg.max_items,
		max_item_bytes = config_max_item_bytes(cfg),
		max_history_bytes = config_max_history_bytes(cfg),
	}
}

limits_default :: proc() -> Limits {
	return limits_from_config(config_default())
}

limits_exceeded :: #force_inline proc(l: Limits, item_count: int, stored_bytes: u64) -> bool {
	return item_count > l.max_items || stored_bytes > l.max_history_bytes
}

Incoming_Format :: struct {
	mime:    string,
	data:    []u8,
	head:    []u8,
	path:    string,
	size:    u64,
	hash:    [HASH_SIZE]u8,
	spilled: bool,
}

Incoming_Item :: struct {
	formats:   []Incoming_Format,
	sensitive: bool,
	complete:  bool,
}

Store :: struct {
	root:   string,
	limits: Limits,
}

// Zero-copy view over a loaded index.bin buffer: all strings point into backing bytes.
Index_View :: struct {
	backing: []u8,
	items:   []History_Item,
}

index_view_destroy :: proc(v: ^Index_View, allocator := context.allocator) {
	for item in v.items {
		delete(item.formats, allocator)
	}
	delete(v.items, allocator)
	delete(v.backing, allocator)
	v^ = {}
}

sha256_bytes :: proc(data: []u8) -> (digest: [HASH_SIZE]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return
}

hash_hex_string :: proc(digest: [HASH_SIZE]u8, allocator := context.allocator) -> string {
	d := digest
	return string(hex.encode(d[:], allocator))
}

store_open :: proc(root: string, allocator := context.allocator) -> (s: Store, err: Err) {
	return store_with_limits(root, limits_default(), allocator)
}

store_with_limits :: proc(
	root: string,
	limits: Limits,
	allocator := context.allocator,
) -> (
	s: Store,
	err: Err,
) {
	items_dir, jerr := filepath.join({root, "items"}, context.temp_allocator)
	if jerr != nil {
		return {}, errf("failed to construct items path: %v", jerr)
	}
	if !os.exists(items_dir) {
		if mk_err := os.make_directory_all(items_dir); mk_err != nil && mk_err != .Exist {
			return {}, errf("failed to create items directory %q: %v", items_dir, mk_err)
		}
		if perr := set_private_dir(root); !err_is_nil(perr) {
			return {}, perr
		}
		if perr := set_private_dir(items_dir); !err_is_nil(perr) {
			return {}, perr
		}
	}
	return {root = strings.clone(root, allocator), limits = limits}, {}
}

store_destroy :: proc(s: ^Store, allocator := context.allocator) {
	delete(s.root, allocator)
	s.root = ""
}

store_sweep_staging :: proc(s: ^Store) {
	items_dir, jerr := filepath.join({s.root, "items"}, context.temp_allocator)
	if jerr != nil {
		return
	}
	entries, rerr := os.read_all_directory_by_path(items_dir, context.temp_allocator)
	if rerr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.temp_allocator)
	for entry in entries {
		if strings.has_prefix(entry.name, ".capture-") {
			_ = os.remove_all(entry.fullpath)
		}
	}
}

store_index_path :: proc(
	s: ^Store,
	allocator := context.temp_allocator,
) -> (
	path: string,
	err: Err,
) {
	p, jerr := filepath.join({s.root, "index.bin"}, allocator)
	if jerr != nil {
		return "", errf("failed to build index path: %v", jerr)
	}
	return p, {}
}

// Reads only the 24-byte index.bin header for O(1) cold 'rift status'.
store_read_header :: proc(s: ^Store) -> (hdr: Index_Header, err: Err) {
	path, perr := store_index_path(s, context.temp_allocator)
	if !err_is_nil(perr) {
		return {}, perr
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, oerr := linux.open(cpath, {.CLOEXEC})
	if oerr == .ENOENT {
		return {}, {}
	}
	if oerr != .NONE {
		return {}, errf("failed to open index %q: %v", path, oerr)
	}
	defer linux.close(fd)

	raw: [INDEX_HEADER_SIZE]u8
	n, rerr := linux.read(fd, raw[:])
	if rerr != .NONE || n != INDEX_HEADER_SIZE {
		return {}, errf("corrupt index header in %q", path)
	}
	return decode_index_header(raw[:])
}

// Loads index.bin as a zero-copy view (no per-string heap allocations).
store_load_view :: proc(
	s: ^Store,
	allocator := context.allocator,
) -> (
	view: Index_View,
	err: Err,
) {
	path, perr := store_index_path(s, context.temp_allocator)
	if !err_is_nil(perr) {
		return {}, perr
	}
	data, rerr := os.read_entire_file(path, allocator)
	if rerr == .Not_Exist {
		return {}, {}
	}
	if rerr != nil {
		return {}, errf("failed to read index %q: %v", path, rerr)
	}
	items, derr := decode_index_items(data, clone_strings = false, allocator = allocator)
	if !err_is_nil(derr) {
		delete(data, allocator)
		return {}, derr
	}
	return {backing = data, items = items}, {}
}

// Loads index.bin into an owned, mutable History_Index.
store_load_index :: proc(
	s: ^Store,
	allocator := context.allocator,
) -> (
	idx: History_Index,
	err: Err,
) {
	path, perr := store_index_path(s, context.temp_allocator)
	if !err_is_nil(perr) {
		return {}, perr
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr == .Not_Exist {
		return {version = INDEX_BIN_VERSION, items = make([dynamic]History_Item, allocator)}, {}
	}
	if rerr != nil {
		return {}, errf("failed to read index %q: %v", path, rerr)
	}
	items, derr := decode_index_items(data, clone_strings = true, allocator = allocator)
	if !err_is_nil(derr) {
		return {}, derr
	}
	list := make([dynamic]History_Item, len(items), allocator)
	copy(list[:], items)
	delete(items, allocator)
	return {version = INDEX_BIN_VERSION, items = list}, {}
}

store_save_index :: proc(s: ^Store, items: []History_Item) -> Err {
	path, perr := store_index_path(s, context.temp_allocator)
	if !err_is_nil(perr) {
		return perr
	}
	buf := encode_index_items(items, context.temp_allocator)
	return atomic_write_private_file(path, buf)
}

index_stored_bytes :: proc(items: []History_Item) -> u64 {
	total: u64
	for item in items {
		total += item.stored_bytes
	}
	return total
}

index_find_by_prefix :: proc(items: []History_Item, prefix: string) -> (pos: int, err: Err) {
	matched := -1
	for item, i in items {
		if strings.has_prefix(item.id, prefix) {
			if matched >= 0 {
				return -1, errf("history item prefix %q is ambiguous", prefix)
			}
			matched = i
		}
	}
	if matched < 0 {
		return -1, errf("history item %q was not found", prefix)
	}
	return matched, {}
}

store_save_into_index :: proc(
	s: ^Store,
	idx: ^History_Index,
	incoming: Incoming_Item,
) -> (
	saved: ^History_Item,
	evicted: []string,
	err: Err,
) {
	if len(incoming.formats) == 0 {
		return nil, nil, errs("clipboard item has no formats")
	}

	Unique_Payload :: struct {
		fmt_idx: int,
		payload: string,
	}
	Payload_Key :: struct {
		hash: [HASH_SIZE]u8,
		size: u64,
	}

	preferred_ext := make(map[Payload_Key]string, len(incoming.formats), context.temp_allocator)
	for format in incoming.formats {
		if ext := image_extension_for_mime(format.mime); ext != "" {
			key := Payload_Key {
				hash = format.hash,
				size = format.size,
			}
			if _, exists := preferred_ext[key]; !exists {
				preferred_ext[key] = ext
			}
		}
	}

	aggregate: sha2.Context_256
	sha2.init_256(&aggregate)

	formats := make([dynamic]Stored_Format, 0, len(incoming.formats), context.temp_allocator)
	known := make(map[Payload_Key]string, len(incoming.formats), context.temp_allocator)
	uniques := make([dynamic]Unique_Payload, 0, len(incoming.formats), context.temp_allocator)

	stored_bytes: u64
	logical_bytes: u64

	for format, position in incoming.formats {
		if format.size > s.limits.max_item_bytes ||
		   logical_bytes > s.limits.max_item_bytes - format.size {
			return nil, nil, errf(
				"clipboard item exceeds the %d byte limit",
				s.limits.max_item_bytes,
			)
		}
		logical_bytes += format.size

		hash_hex := hash_hex_string(format.hash, context.temp_allocator)
		key := Payload_Key {
			hash = format.hash,
			size = format.size,
		}
		payload_name: string
		if existing, exists := known[key]; exists {
			payload_name = existing
		} else {
			ext := preferred_ext[key]
			payload_name = fmt.tprintf("payload-%d%s", position, ext)
			stored_bytes += format.size
			known[key] = payload_name
			append(&uniques, Unique_Payload{fmt_idx = position, payload = payload_name})
		}

		len_buf: [8]u8
		endian.put_u64(len_buf[:], .Little, u64(len(format.mime)))
		sha2.update(&aggregate, len_buf[:])
		sha2.update(&aggregate, transmute([]u8)format.mime)

		size_buf: [8]u8
		endian.put_u64(size_buf[:], .Little, format.size)
		sha2.update(&aggregate, size_buf[:])
		sha2.update(&aggregate, transmute([]u8)hash_hex)

		append(
			&formats,
			Stored_Format {
				mime = format.mime,
				payload = payload_name,
				size = format.size,
				hash = hash_hex,
			},
		)
	}

	flags_buf := [2]u8{1 if incoming.sensitive else 0, 1 if incoming.complete else 0}
	sha2.update(&aggregate, flags_buf[:])

	id_digest: [HASH_SIZE]u8
	sha2.final(&aggregate, id_digest[:])
	id := hash_hex_string(id_digest, context.temp_allocator)

	now, nerr := now_ms()
	if !err_is_nil(nerr) {
		return nil, nil, nerr
	}

	items_dir, jerr := filepath.join({s.root, "items"}, context.temp_allocator)
	if jerr != nil {
		return nil, nil, errf("failed to build items directory path: %v", jerr)
	}
	final_dir, ferr := filepath.join({items_dir, id}, context.temp_allocator)
	if ferr != nil {
		return nil, nil, errf("failed to build item directory path: %v", ferr)
	}

	if !os.exists(final_dir) {
		staging, st_err := os.make_directory_temp(items_dir, ".capture-*", context.temp_allocator)
		if st_err != nil {
			return nil, nil, errf("failed to create staging directory: %v", st_err)
		}
		cleanup_staging := true
		defer if cleanup_staging {
			_ = os.remove_all(staging)
		}
		if perr := set_private_dir(staging); !err_is_nil(perr) {
			return nil, nil, perr
		}

		for up in uniques {
			src := incoming.formats[up.fmt_idx]
			dst, derr := filepath.join({staging, up.payload}, context.temp_allocator)
			if derr != nil {
				return nil, nil, errf("failed to build staging payload path: %v", derr)
			}
			if !src.spilled && src.path == "" {
				if werr := write_private_file(dst, src.data); !err_is_nil(werr) {
					return nil, nil, werr
				}
			} else {
				allow_rename := strings.has_prefix(src.path, items_dir)
				if cerr := stage_or_copy_payload(src.path, dst, src.size, allow_rename);
				   !err_is_nil(cerr) {
					return nil, nil, cerr
				}
			}
		}

		if rerr := os.rename(staging, final_dir); rerr != nil {
			return nil, nil, errf("failed to move staged item into place: %v", rerr)
		}
		cleanup_staging = false
	}

	alloc := idx.items.allocator
	existing_pos := -1
	for item, i in idx.items {
		if item.id == id {
			existing_pos = i
			break
		}
	}

	if existing_pos >= 0 {
		moved := idx.items[existing_pos]
		ordered_remove(&idx.items, existing_pos)
		moved.last_used_at_ms = now
		inject_at(&idx.items, 0, moved)
	} else {
		preview, text_truncated := extract_text_preview(incoming, alloc)
		file: Maybe(Clipboard_File)
		if p, has_p := preview.?; has_p {
			file = clipboard_file(p, alloc)
		}
		img := extract_clipboard_image(incoming, final_dir, formats[:], alloc)

		owned_fmts := make([]Stored_Format, len(formats), alloc)
		for f, i in formats {
			owned_fmts[i] = stored_format_clone(f, alloc)
		}

		new_item := History_Item {
			id              = strings.clone(id, alloc),
			created_at_ms   = now,
			last_used_at_ms = now,
			sensitive       = incoming.sensitive,
			complete        = incoming.complete,
			stored_bytes    = stored_bytes,
			format_count    = len(owned_fmts),
			formats         = owned_fmts,
			text_preview    = preview,
			text_truncated  = text_truncated,
			file            = file,
			image           = img,
		}
		inject_at(&idx.items, 0, new_item)
	}

	evicted_list := make([dynamic]string, 0, 4, context.temp_allocator)
	total := index_stored_bytes(idx.items[:])
	for limits_exceeded(s.limits, len(idx.items), total) {
		if len(idx.items) == 0 {
			break
		}
		removed := pop(&idx.items)
		append(&evicted_list, strings.clone(removed.id, context.temp_allocator))
		total = total - removed.stored_bytes if total >= removed.stored_bytes else 0
		if item_dir, derr := filepath.join({s.root, "items", removed.id}, context.temp_allocator);
		   derr == nil {
			_ = os.remove_all(item_dir)
		}
		history_item_destroy(removed, alloc)
	}

	if serr := store_save_index(s, idx.items[:]); !err_is_nil(serr) {
		return nil, nil, serr
	}
	if len(idx.items) == 0 {
		return nil, evicted_list[:], {}
	}
	return &idx.items[0], evicted_list[:], {}
}

store_save_item :: proc(
	s: ^Store,
	incoming: Incoming_Item,
	allocator := context.allocator,
) -> (
	saved: History_Item,
	err: Err,
) {
	idx, lerr := store_load_index(s, context.temp_allocator)
	if !err_is_nil(lerr) {
		return {}, lerr
	}
	ptr, _, serr := store_save_into_index(s, &idx, incoming)
	if !err_is_nil(serr) {
		return {}, serr
	}
	return history_item_clone(ptr^, allocator), {}
}

store_activate_in_index :: proc(
	s: ^Store,
	idx: ^History_Index,
	prefix: string,
) -> (
	item: ^History_Item,
	err: Err,
) {
	pos, ferr := index_find_by_prefix(idx.items[:], prefix)
	if !err_is_nil(ferr) {
		return nil, ferr
	}
	now, nerr := now_ms()
	if !err_is_nil(nerr) {
		return nil, nerr
	}
	moved := idx.items[pos]
	ordered_remove(&idx.items, pos)
	moved.last_used_at_ms = now
	inject_at(&idx.items, 0, moved)

	if serr := store_save_index(s, idx.items[:]); !err_is_nil(serr) {
		return nil, serr
	}
	return &idx.items[0], {}
}

store_delete_in_index :: proc(
	s: ^Store,
	idx: ^History_Index,
	prefix: string,
) -> (
	deleted_id: string,
	err: Err,
) {
	pos, ferr := index_find_by_prefix(idx.items[:], prefix)
	if !err_is_nil(ferr) {
		return "", ferr
	}
	removed := idx.items[pos]
	ordered_remove(&idx.items, pos)
	id_copy := strings.clone(removed.id, context.temp_allocator)
	history_item_destroy(removed, idx.items.allocator)

	if serr := store_save_index(s, idx.items[:]); !err_is_nil(serr) {
		return "", serr
	}
	if item_dir, jerr := filepath.join({s.root, "items", id_copy}, context.temp_allocator);
	   jerr == nil {
		if rm_err := os.remove_all(item_dir); rm_err != nil && rm_err != .Not_Exist {
			return "", errf("failed to remove item directory %q: %v", item_dir, rm_err)
		}
	}
	return id_copy, {}
}

store_clear_in_index :: proc(s: ^Store, idx: ^History_Index) -> Err {
	for item in idx.items {
		history_item_destroy(item, idx.items.allocator)
	}
	clear(&idx.items)
	return store_clear(s)
}

store_delete :: proc(s: ^Store, prefix: string) -> (deleted_id: string, err: Err) {
	idx, lerr := store_load_index(s, context.temp_allocator)
	if !err_is_nil(lerr) {
		return "", lerr
	}
	return store_delete_in_index(s, &idx, prefix)
}

store_clear :: proc(s: ^Store) -> Err {
	if serr := store_save_index(s, nil); !err_is_nil(serr) {
		return serr
	}
	items_dir, jerr := filepath.join({s.root, "items"}, context.temp_allocator)
	if jerr != nil {
		return errf("failed to build items directory path: %v", jerr)
	}
	if rm_err := os.remove_all(items_dir); rm_err != nil && rm_err != .Not_Exist {
		return errf("failed to clear items directory %q: %v", items_dir, rm_err)
	}
	if mk_err := os.make_directory_all(items_dir); mk_err != nil && mk_err != .Exist {
		return errf("failed to recreate items directory %q: %v", items_dir, mk_err)
	}
	return set_private_dir(items_dir)
}

// --- Flat binary index codec (index.bin) ---

@(private = "file")
bin_put_u16 :: #force_inline proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	endian.put_u16(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
bin_put_u32 :: #force_inline proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
bin_put_u64 :: #force_inline proc(buf: ^[dynamic]u8, v: u64) {
	b: [8]u8
	endian.put_u64(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
bin_put_str :: #force_inline proc(buf: ^[dynamic]u8, s: string) {
	bin_put_u32(buf, u32(len(s)))
	append(buf, ..(transmute([]u8)s))
}

@(private = "file")
bin_get_u8 :: #force_inline proc(data: []u8, pos: ^int) -> (v: u8, ok: bool) {
	if pos^ + 1 > len(data) {
		return 0, false
	}
	v = data[pos^]
	pos^ += 1
	return v, true
}

@(private = "file")
bin_get_u16 :: #force_inline proc(data: []u8, pos: ^int) -> (v: u16, ok: bool) {
	if pos^ + 2 > len(data) {
		return 0, false
	}
	v, _ = endian.get_u16(data[pos^:pos^ + 2], .Little)
	pos^ += 2
	return v, true
}

@(private = "file")
bin_get_u32 :: #force_inline proc(data: []u8, pos: ^int) -> (v: u32, ok: bool) {
	if pos^ + 4 > len(data) {
		return 0, false
	}
	v, _ = endian.get_u32(data[pos^:pos^ + 4], .Little)
	pos^ += 4
	return v, true
}

@(private = "file")
bin_get_u64 :: #force_inline proc(data: []u8, pos: ^int) -> (v: u64, ok: bool) {
	if pos^ + 8 > len(data) {
		return 0, false
	}
	v, _ = endian.get_u64(data[pos^:pos^ + 8], .Little)
	pos^ += 8
	return v, true
}

@(private = "file")
bin_get_str :: #force_inline proc(
	data: []u8,
	pos: ^int,
	clone: bool,
	allocator: runtime.Allocator,
) -> (
	s: string,
	ok: bool,
) {
	n := int(bin_get_u32(data, pos) or_return)
	if pos^ + n > len(data) {
		return "", false
	}
	view := string(data[pos^:pos^ + n])
	pos^ += n
	return strings.clone(view, allocator) if clone else view, true
}

@(private = "file")
encode_index_items :: proc(items: []History_Item, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, INDEX_HEADER_SIZE + len(items) * 256, allocator)
	magic := INDEX_MAGIC
	append(&buf, ..magic[:])
	bin_put_u32(&buf, INDEX_BIN_VERSION)
	bin_put_u32(&buf, u32(len(items)))
	bin_put_u32(&buf, 0)
	bin_put_u64(&buf, index_stored_bytes(items))

	for item in items {
		flags: u8
		if item.sensitive {
			flags |= 1 << 0
		}
		if item.complete {
			flags |= 1 << 1
		}
		_, has_preview := item.text_preview.?
		_, has_file := item.file.?
		_, has_img := item.image.?
		if has_preview {
			flags |= 1 << 2
		}
		if has_file {
			flags |= 1 << 3
		}
		if has_img {
			flags |= 1 << 4
		}
		if item.text_truncated {
			flags |= 1 << 5
		}

		append(&buf, flags)
		bin_put_u16(&buf, u16(len(item.formats)))
		bin_put_u64(&buf, item.created_at_ms)
		bin_put_u64(&buf, item.last_used_at_ms)
		bin_put_u64(&buf, item.stored_bytes)
		bin_put_str(&buf, item.id)

		for f in item.formats {
			bin_put_str(&buf, f.mime)
			bin_put_str(&buf, f.payload)
			bin_put_u64(&buf, f.size)
			bin_put_str(&buf, f.hash)
		}

		if p, ok := item.text_preview.?; ok {
			bin_put_str(&buf, p)
		}
		if file, ok := item.file.?; ok {
			bin_put_str(&buf, file.path)
			bin_put_str(&buf, file.name)
			bin_put_str(&buf, file.extension)
			bin_put_str(&buf, file.mime)
			bin_put_str(&buf, file.category)
			bin_put_u64(&buf, file.size)
			append(&buf, 1 if file.directory else 0)
		}
		if img, ok := item.image.?; ok {
			bin_put_str(&buf, img.mime)
			bin_put_str(&buf, img.path)
			bin_put_u32(&buf, u32(img.width))
			bin_put_u32(&buf, u32(img.height))
			bin_put_u64(&buf, img.size)
		}
	}
	return buf[:]
}

@(private = "file")
decode_index_header :: proc(data: []u8) -> (hdr: Index_Header, err: Err) {
	if len(data) < INDEX_HEADER_SIZE {
		return {}, errs("corrupt index: truncated header")
	}
	magic := INDEX_MAGIC
	if data[0] != magic[0] || data[1] != magic[1] || data[2] != magic[2] || data[3] != magic[3] {
		return {}, errs("corrupt index: invalid magic")
	}
	ver, _ := endian.get_u32(data[4:8], .Little)
	if ver != INDEX_BIN_VERSION {
		return {}, errf("unsupported index version %d", ver)
	}
	count, _ := endian.get_u32(data[8:12], .Little)
	total, _ := endian.get_u64(data[16:24], .Little)
	return {item_count = int(count), total_stored_bytes = total}, {}
}

@(private = "file")
decode_index_items :: proc(
	data: []u8,
	clone_strings: bool,
	allocator := context.allocator,
) -> (
	items: []History_Item,
	err: Err,
) {
	hdr, herr := decode_index_header(data)
	if !err_is_nil(herr) {
		return nil, herr
	}
	MIN_ITEM_BYTES :: 31
	if hdr.item_count < 0 || hdr.item_count > (len(data) - INDEX_HEADER_SIZE) / MIN_ITEM_BYTES {
		return nil, errs("corrupt index: invalid item count")
	}
	pos := INDEX_HEADER_SIZE
	out := make([]History_Item, hdr.item_count, allocator)
	parsed_count := 0
	defer if !err_is_nil(err) {
		if clone_strings {
			for i in 0 ..< parsed_count {
				history_item_destroy(out[i], allocator)
			}
		} else {
			for i in 0 ..< parsed_count {
				delete(out[i].formats, allocator)
			}
		}
		delete(out, allocator)
	}

	for i in 0 ..< hdr.item_count {
		flags, ok1 := bin_get_u8(data, &pos)
		fmt_count, ok2 := bin_get_u16(data, &pos)
		created, ok3 := bin_get_u64(data, &pos)
		last_used, ok4 := bin_get_u64(data, &pos)
		stored, ok5 := bin_get_u64(data, &pos)
		id, ok6 := bin_get_str(data, &pos, clone_strings, allocator)
		if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 {
			return nil, errs("corrupt index: truncated item")
		}

		fmts := make([]Stored_Format, int(fmt_count), allocator)
		for j in 0 ..< int(fmt_count) {
			mime, okm := bin_get_str(data, &pos, clone_strings, allocator)
			pay, okp := bin_get_str(data, &pos, clone_strings, allocator)
			sz, oks := bin_get_u64(data, &pos)
			hsh, okh := bin_get_str(data, &pos, clone_strings, allocator)
			if !okm || !okp || !oks || !okh {
				if clone_strings {
					delete(id, allocator)
					for k in 0 ..< j {
						stored_format_destroy(fmts[k], allocator)
					}
					delete(mime, allocator)
					delete(pay, allocator)
					delete(hsh, allocator)
				}
				delete(fmts, allocator)
				return nil, errs("corrupt index: truncated format")
			}
			fmts[j] = Stored_Format {
				mime    = mime,
				payload = pay,
				size    = sz,
				hash    = hsh,
			}
		}

		out[i] = History_Item {
			id              = id,
			created_at_ms   = created,
			last_used_at_ms = last_used,
			sensitive       = (flags & (1 << 0)) != 0,
			complete        = (flags & (1 << 1)) != 0,
			stored_bytes    = stored,
			format_count    = int(fmt_count),
			formats         = fmts,
			text_truncated  = (flags & (1 << 5)) != 0,
		}
		parsed_count = i + 1

		if (flags & (1 << 2)) != 0 {
			p, okp := bin_get_str(data, &pos, clone_strings, allocator)
			if !okp {
				return nil, errs("corrupt index: truncated text_preview")
			}
			out[i].text_preview = p
		}
		if (flags & (1 << 3)) != 0 {
			fp, okp := bin_get_str(data, &pos, clone_strings, allocator)
			fn, okn := bin_get_str(data, &pos, clone_strings, allocator)
			fe, oke := bin_get_str(data, &pos, clone_strings, allocator)
			fm, okm := bin_get_str(data, &pos, clone_strings, allocator)
			fc, okc := bin_get_str(data, &pos, clone_strings, allocator)
			fsz, oks := bin_get_u64(data, &pos)
			fdir, okd := bin_get_u8(data, &pos)
			if !okp || !okn || !oke || !okm || !okc || !oks || !okd {
				if clone_strings {
					delete(fp, allocator)
					delete(fn, allocator)
					delete(fe, allocator)
					delete(fm, allocator)
					delete(fc, allocator)
				}
				return nil, errs("corrupt index: truncated file metadata")
			}
			out[i].file = Clipboard_File {
				path      = fp,
				name      = fn,
				extension = fe,
				mime      = fm,
				category  = fc,
				size      = fsz,
				directory = fdir != 0,
			}
		}
		if (flags & (1 << 4)) != 0 {
			im, okm := bin_get_str(data, &pos, clone_strings, allocator)
			ip, okp := bin_get_str(data, &pos, clone_strings, allocator)
			iw, okw := bin_get_u32(data, &pos)
			ih, okh := bin_get_u32(data, &pos)
			isz, oks := bin_get_u64(data, &pos)
			if !okm || !okp || !okw || !okh || !oks {
				if clone_strings {
					delete(im, allocator)
					delete(ip, allocator)
				}
				return nil, errs("corrupt index: truncated image metadata")
			}
			out[i].image = Clipboard_Image {
				mime   = im,
				path   = ip,
				width  = int(iw),
				height = int(ih),
				size   = isz,
			}
		}
	}

	return out, {}
}

// --- Capture-time metadata extraction ---

@(private = "file")
image_extension_for_mime :: proc(mime: string) -> string {
	base := mime
	if semi := strings.index_byte(base, ';'); semi >= 0 {
		base = base[:semi]
	}
	base = strings.trim_space(base)
	switch base {
	case "image/png", "image/x-png":
		return ".png"
	case "image/jpeg", "image/jpg":
		return ".jpg"
	case "image/webp":
		return ".webp"
	case "image/gif":
		return ".gif"
	case "image/bmp", "image/x-ms-bmp":
		return ".bmp"
	case "image/svg+xml":
		return ".svg"
	case "image/tiff":
		return ".tiff"
	case "image/x-icon", "image/vnd.microsoft.icon":
		return ".ico"
	case "image/avif":
		return ".avif"
	case "image/heic":
		return ".heic"
	case "image/heif":
		return ".heif"
	case "image/jxl":
		return ".jxl"
	case "image/qoi":
		return ".qoi"
	case "image/tga", "image/x-tga":
		return ".tga"
	case "image/x-portable-pixmap":
		return ".ppm"
	case "image/x-portable-graymap":
		return ".pgm"
	case "image/x-portable-bitmap":
		return ".pbm"
	case "image/x-portable-anymap":
		return ".pam"
	}
	return ""
}

@(private = "file")
extract_text_preview :: proc(
	incoming: Incoming_Item,
	allocator := context.allocator,
) -> (
	preview: Maybe(string),
	truncated: bool,
) {
	if incoming.sensitive {
		return nil, false
	}
	PRIORITY := [?]string {
		"text/plain;charset=utf-8",
		"text/plain",
		"UTF8_STRING",
		"STRING",
		"TEXT",
		"text/uri-list",
		"x-special/gnome-copied-files",
	}

	chosen: ^Incoming_Format
	outer: for wanted in PRIORITY {
		for &f in incoming.formats {
			if f.mime == wanted {
				chosen = &f
				break outer
			}
		}
	}
	if chosen == nil {
		for &f in incoming.formats {
			if strings.has_prefix(f.mime, "text/") {
				chosen = &f
				break
			}
		}
	}
	if chosen == nil {
		return nil, false
	}

	is_truncated := chosen.size > u64(TEXT_PREVIEW_MAX_BYTES)
	if !chosen.spilled && chosen.path == "" {
		return utf8_lossy_clone(
				chosen.data[:min(len(chosen.data), TEXT_PREVIEW_MAX_BYTES)],
				allocator,
			),
			is_truncated
	}
	if len(chosen.head) >= TEXT_PREVIEW_MAX_BYTES ||
	   (len(chosen.head) > 0 && u64(len(chosen.head)) >= chosen.size) {
		return utf8_lossy_clone(
				chosen.head[:min(len(chosen.head), TEXT_PREVIEW_MAX_BYTES)],
				allocator,
			),
			is_truncated
	}

	f, oerr := os.open(chosen.path)
	if oerr != nil {
		return nil, false
	}
	defer os.close(f)

	buf: [TEXT_PREVIEW_MAX_BYTES]u8
	total := 0
	for total < len(buf) {
		n, rerr := os.read(f, buf[total:])
		if n > 0 {
			total += n
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	return utf8_lossy_clone(buf[:total], allocator), is_truncated
}

@(private = "file")
extract_clipboard_image :: proc(
	incoming: Incoming_Item,
	final_dir: string,
	formats: []Stored_Format,
	allocator := context.allocator,
) -> Maybe(Clipboard_Image) {
	if incoming.sensitive {
		return nil
	}
	for f, i in incoming.formats {
		if !strings.has_prefix(f.mime, "image/") {
			continue
		}
		dims: Image_Dimensions
		dok := false
		if !f.spilled && f.path == "" {
			dims, dok = image_dimensions_from_bytes(f.data)
		} else if len(f.head) > 0 {
			dims, dok = image_dimensions_from_bytes(f.head)
		}
		img_path := ""
		if i < len(formats) {
			if p, jerr := filepath.join({final_dir, formats[i].payload}, context.temp_allocator);
			   jerr == nil {
				img_path = p
				if !dok {
					dims, dok = image_dimensions_from_file(p)
				}
			}
		}
		if dok {
			return Clipboard_Image {
				mime = strings.clone(f.mime, allocator),
				path = strings.clone(img_path, allocator),
				width = dims.width,
				height = dims.height,
				size = f.size,
			}
		}
		return nil
	}
	return nil
}

utf8_lossy_clone :: proc(bytes: []u8, allocator := context.allocator) -> string {
	if utf8.valid_string(string(bytes)) {
		return strings.clone(string(bytes), allocator)
	}
	b := strings.builder_make(0, len(bytes), allocator)
	i := 0
	for i < len(bytes) {
		r, size := utf8.decode_rune(bytes[i:])
		if r == utf8.RUNE_ERROR && size == 1 {
			strings.write_rune(&b, utf8.RUNE_ERROR)
			i += 1
		} else {
			strings.write_bytes(&b, bytes[i:i + size])
			i += size
		}
	}
	return strings.to_string(b)
}

clipboard_file :: proc(preview: string, allocator := context.allocator) -> Maybe(Clipboard_File) {
	rest := preview
	first := ""
	second := ""
	count := 0

	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		count += 1
		if count == 1 {
			first = trimmed
		} else if count == 2 {
			second = trimmed
		} else {
			return nil
		}
	}
	if count == 0 {
		return nil
	}
	value: string
	if first == "copy" || first == "cut" {
		if count != 2 {
			return nil
		}
		value = second
	} else {
		if count != 1 {
			return nil
		}
		value = first
	}

	encoded_path := strings.trim_prefix(value, "file://")
	if !strings.has_prefix(encoded_path, "/") {
		return nil
	}
	decoded, dec_ok := percent_decode_uri_path(encoded_path, context.temp_allocator)
	if !dec_ok {
		return nil
	}

	fi, serr := os.stat(decoded, context.temp_allocator)
	if serr != nil {
		return nil
	}
	defer os.file_info_delete(fi, context.temp_allocator)

	name := filepath.base(decoded)
	if name == "" || name == "/" || name == "." {
		return nil
	}
	ext_lower := strings.to_lower(
		strings.trim_prefix(filepath.ext(decoded), "."),
		context.temp_allocator,
	)
	is_dir := fi.type == .Directory
	mime := "inode/directory" if is_dir else guess_mime_from_extension(ext_lower)
	category := file_category(mime, ext_lower, is_dir)

	return Clipboard_File {
		path = strings.clone(decoded, allocator),
		name = strings.clone(name, allocator),
		extension = strings.clone(ext_lower, allocator),
		mime = strings.clone(mime, allocator),
		category = strings.clone(category, allocator),
		size = u64(max(fi.size, 0)),
		directory = is_dir,
	}
}

@(private = "file")
file_category :: proc(mime: string, extension: string, directory: bool) -> string {
	if directory {
		return "folder"
	}
	top, sep, _ := strings.partition(mime, "/")
	if sep != "" {
		switch top {
		case "audio":
			return "audio"
		case "video":
			return "video"
		case "image":
			return "image"
		case "font":
			return "font"
		case "text":
			return "code" if is_code_extension(extension) else "text"
		}
	}
	switch extension {
	case "zip", "7z", "rar", "tar", "gz", "bz2", "xz", "zst", "tgz", "deb", "rpm", "apk":
		return "archive"
	case "pdf", "doc", "docx", "odt", "rtf", "epub", "xls", "xlsx", "ods", "ppt", "pptx", "odp":
		return "document"
	case "ttf", "otf", "woff", "woff2":
		return "font"
	}
	return "file"
}

@(private = "file")
is_code_extension :: proc(ext: string) -> bool {
	switch ext {
	case "c",
	     "h",
	     "cpp",
	     "hpp",
	     "rs",
	     "go",
	     "py",
	     "js",
	     "ts",
	     "tsx",
	     "jsx",
	     "java",
	     "kt",
	     "lua",
	     "sh",
	     "qml",
	     "odin":
		return true
	}
	return false
}

@(private = "file")
percent_decode_uri_path :: proc(
	value: string,
	allocator := context.allocator,
) -> (
	decoded: string,
	ok: bool,
) {
	if strings.index_byte(value, '%') < 0 {
		if !utf8.valid_string(value) {
			return "", false
		}
		return strings.clone(value, allocator), true
	}
	out := make([dynamic]u8, 0, len(value), allocator)
	i := 0
	for i < len(value) {
		if value[i] == '%' {
			if i + 2 >= len(value) {
				delete(out)
				return "", false
			}
			b, bok := hex.decode_sequence(value[i + 1:i + 3])
			if !bok {
				delete(out)
				return "", false
			}
			append(&out, b)
			i += 3
		} else {
			append(&out, value[i])
			i += 1
		}
	}
	if !utf8.valid_string(string(out[:])) {
		delete(out)
		return "", false
	}
	return string(out[:]), true
}

now_ms :: proc() -> (ms: u64, err: Err) {
	ns := time.time_to_unix_nano(time.now())
	if ns < 0 {
		return 0, errs("system time is before the Unix epoch")
	}
	return u64(ns) / 1_000_000, {}
}
