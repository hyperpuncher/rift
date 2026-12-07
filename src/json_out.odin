package rift

import "core:strconv"
import "core:strings"

// Zero-reflection, zero-fmt JSON emitter for hot paths.

@(private = "file")
write_u64 :: #force_inline proc(b: ^strings.Builder, v: u64) {
	buf: [24]u8
	strings.write_string(b, strconv.write_uint(buf[:], v, 10))
}

@(private = "file")
write_int :: #force_inline proc(b: ^strings.Builder, v: int) {
	buf: [24]u8
	strings.write_string(b, strconv.write_int(buf[:], i64(v), 10))
}

json_write_escaped_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	start := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		if i > start {
			strings.write_string(b, s[start:i])
		}
		switch c {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			hex := "0123456789abcdef"
			strings.write_string(b, "\\u00")
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 0x0f])
		}
		start = i + 1
	}
	if start < len(s) {
		strings.write_string(b, s[start:])
	}
	strings.write_byte(b, '"')
}

json_write_bool :: #force_inline proc(b: ^strings.Builder, v: bool) {
	strings.write_string(b, "true" if v else "false")
}

json_write_stored_format :: proc(b: ^strings.Builder, f: Stored_Format) {
	strings.write_string(b, "{\"mime\":")
	json_write_escaped_string(b, f.mime)
	strings.write_string(b, ",\"payload\":")
	json_write_escaped_string(b, f.payload)
	strings.write_string(b, ",\"size\":")
	write_u64(b, f.size)
	strings.write_string(b, ",\"hash\":")
	json_write_escaped_string(b, f.hash)
	strings.write_byte(b, '}')
}

json_write_history_item :: proc(b: ^strings.Builder, item: History_Item) {
	strings.write_string(b, "{\"id\":")
	json_write_escaped_string(b, item.id)
	strings.write_string(b, ",\"created_at_ms\":")
	write_u64(b, item.created_at_ms)
	strings.write_string(b, ",\"last_used_at_ms\":")
	write_u64(b, item.last_used_at_ms)
	strings.write_string(b, ",\"sensitive\":")
	json_write_bool(b, item.sensitive)
	strings.write_string(b, ",\"complete\":")
	json_write_bool(b, item.complete)
	strings.write_string(b, ",\"stored_bytes\":")
	write_u64(b, item.stored_bytes)
	strings.write_string(b, ",\"format_count\":")
	write_int(b, item.format_count)
	strings.write_string(b, ",\"formats\":[")
	for f, i in item.formats {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		json_write_stored_format(b, f)
	}
	strings.write_byte(b, ']')

	if preview, ok := item.text_preview.?; ok {
		strings.write_string(b, ",\"text_preview\":")
		json_write_escaped_string(b, preview)
	}
	if file, ok := item.file.?; ok {
		strings.write_string(b, ",\"file\":{\"path\":")
		json_write_escaped_string(b, file.path)
		strings.write_string(b, ",\"name\":")
		json_write_escaped_string(b, file.name)
		strings.write_string(b, ",\"extension\":")
		json_write_escaped_string(b, file.extension)
		strings.write_string(b, ",\"mime\":")
		json_write_escaped_string(b, file.mime)
		strings.write_string(b, ",\"category\":")
		json_write_escaped_string(b, file.category)
		strings.write_string(b, ",\"size\":")
		write_u64(b, file.size)
		strings.write_string(b, ",\"directory\":")
		json_write_bool(b, file.directory)
		strings.write_byte(b, '}')
	}
	if img, ok := item.image.?; ok {
		strings.write_string(b, ",\"image\":{\"mime\":")
		json_write_escaped_string(b, img.mime)
		strings.write_string(b, ",\"width\":")
		write_int(b, img.width)
		strings.write_string(b, ",\"height\":")
		write_int(b, img.height)
		strings.write_string(b, ",\"size\":")
		write_u64(b, img.size)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, '}')
}

json_write_history_items :: proc(b: ^strings.Builder, items: []History_Item) {
	strings.write_byte(b, '[')
	for item, i in items {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		json_write_history_item(b, item)
	}
	strings.write_byte(b, ']')
}

json_write_config_compact :: proc(b: ^strings.Builder, c: Config) {
	strings.write_string(b, "{\"max_items\":")
	write_int(b, c.max_items)
	strings.write_string(b, ",\"max_item_mib\":")
	write_u64(b, c.max_item_mib)
	strings.write_string(b, ",\"max_history_mib\":")
	write_u64(b, c.max_history_mib)
	strings.write_string(b, ",\"stream_timeout_seconds\":")
	write_u64(b, c.stream_timeout_seconds)
	strings.write_string(b, ",\"mime_retries\":")
	write_int(b, c.mime_retries)
	strings.write_string(b, ",\"sensitive_timeout_seconds\":")
	write_u64(b, c.sensitive_timeout_seconds)
	strings.write_byte(b, '}')
}

json_write_config_pretty :: proc(b: ^strings.Builder, c: Config) {
	strings.write_string(b, "{\n  \"max_items\": ")
	write_int(b, c.max_items)
	strings.write_string(b, ",\n  \"max_item_mib\": ")
	write_u64(b, c.max_item_mib)
	strings.write_string(b, ",\n  \"max_history_mib\": ")
	write_u64(b, c.max_history_mib)
	strings.write_string(b, ",\n  \"stream_timeout_seconds\": ")
	write_u64(b, c.stream_timeout_seconds)
	strings.write_string(b, ",\n  \"mime_retries\": ")
	write_int(b, c.mime_retries)
	strings.write_string(b, ",\n  \"sensitive_timeout_seconds\": ")
	write_u64(b, c.sensitive_timeout_seconds)
	strings.write_string(b, "\n}\n")
}

json_write_api_event :: proc(
	b: ^strings.Builder,
	revision: u64,
	action: History_Action,
	id: Maybe(string),
) {
	strings.write_string(b, "{\"event\":\"history_changed\",\"revision\":")
	write_u64(b, revision)
	strings.write_string(b, ",\"action\":")
	json_write_escaped_string(b, history_action_str(action))
	if item_id, has_id := id.?; has_id {
		strings.write_string(b, ",\"id\":")
		json_write_escaped_string(b, item_id)
	}
	strings.write_string(b, "}\n")
}

json_write_api_request :: proc(b: ^strings.Builder, req: Api_Request) {
	strings.write_string(b, "{\"command\":")
	json_write_escaped_string(b, req.command)
	if len(req.id) > 0 {
		strings.write_string(b, ",\"id\":")
		json_write_escaped_string(b, req.id)
	}
	strings.write_string(b, "}\n")
}

json_write_subscribe_ok :: proc(b: ^strings.Builder, revision: u64) {
	strings.write_string(b, "{\"ok\":true,\"data\":{\"revision\":")
	write_u64(b, revision)
	strings.write_string(b, "}}\n")
}

json_write_daemon_status_ok :: proc(
	b: ^strings.Builder,
	stored_items: int,
	stored_bytes: u64,
	assume_ownership: bool,
	cfg: Config,
	seats: int,
) {
	strings.write_string(b, "{\"ok\":true,\"data\":{\"stored_items\":")
	write_int(b, stored_items)
	strings.write_string(b, ",\"stored_bytes\":")
	write_u64(b, stored_bytes)
	strings.write_string(b, ",\"assume_ownership\":")
	json_write_bool(b, assume_ownership)
	strings.write_string(b, ",\"config\":")
	json_write_config_compact(b, cfg)
	strings.write_string(b, ",\"seats\":")
	write_int(b, seats)
	strings.write_string(b, "}}\n")
}
