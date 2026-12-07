package rift

import "core:encoding/endian"
import "core:os"
import "core:strconv"

Image_Dimensions :: struct {
	width:  int,
	height: int,
}

image_dimensions_from_file :: proc(path: string) -> (dims: Image_Dimensions, ok: bool) {
	f, err := os.open(path)
	if err != nil {
		return {}, false
	}
	defer os.close(f)

	// Fast path: 256 bytes covers PNG, GIF, WebP, BMP, QOI, ICO, and Netpbm headers in one tiny read.
	small: [256]u8
	n0, rerr0 := os.read(f, small[:])
	if rerr0 != nil && rerr0 != .EOF {
		return {}, false
	}
	if n0 < 8 {
		return {}, false
	}
	if d, parsed := image_dimensions_from_bytes(small[:n0]); parsed {
		return d, true
	}
	if rerr0 == .EOF || n0 < len(small) {
		return {}, false
	}

	// Extended header read (64 KiB) for JPEG EXIF, TIFF, or AVIF/HEIF boxes.
	buf: [64 * 1024]u8
	copy(buf[:n0], small[:n0])
	total := n0
	for total < len(buf) {
		n, rerr := os.read(f, buf[total:])
		if n > 0 {
			total += n
		}
		if rerr == .EOF || n == 0 {
			break
		}
		if rerr != nil {
			return {}, false
		}
	}
	return image_dimensions_from_bytes(buf[:total])
}

image_dimensions_from_bytes :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	if len(data) < 8 {
		return {}, false
	}

	// PNG: 89 50 4E 47 0D 0A 1A 0A, IHDR at offset 12, width/height at 16..24 (big-endian u32)
	if len(data) >= 24 &&
	   data[0] == 0x89 &&
	   data[1] == 'P' &&
	   data[2] == 'N' &&
	   data[3] == 'G' &&
	   data[4] == 0x0d &&
	   data[5] == 0x0a &&
	   data[6] == 0x1a &&
	   data[7] == 0x0a &&
	   data[12] == 'I' &&
	   data[13] == 'H' &&
	   data[14] == 'D' &&
	   data[15] == 'R' {
		w, _ := endian.get_u32(data[16:20], .Big)
		h, _ := endian.get_u32(data[20:24], .Big)
		if w > 0 && h > 0 {
			return {int(w), int(h)}, true
		}
		return {}, false
	}

	// GIF: "GIF87a" or "GIF89a", width/height at 6..10 (little-endian u16)
	if len(data) >= 10 &&
	   data[0] == 'G' &&
	   data[1] == 'I' &&
	   data[2] == 'F' &&
	   data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') &&
	   data[5] == 'a' {
		w, _ := endian.get_u16(data[6:8], .Little)
		h, _ := endian.get_u16(data[8:10], .Little)
		if w > 0 && h > 0 {
			return {int(w), int(h)}, true
		}
		return {}, false
	}

	// WebP: "RIFF" <size> "WEBP"
	if len(data) >= 30 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return parse_webp_dimensions(data)
	}

	// JPEG: FF D8
	if data[0] == 0xff && data[1] == 0xd8 {
		return parse_jpeg_dimensions(data)
	}

	// BMP: "BM"
	if len(data) >= 26 && data[0] == 'B' && data[1] == 'M' {
		dib_size, _ := endian.get_u32(data[14:18], .Little)
		if dib_size == 12 {
			w, _ := endian.get_u16(data[18:20], .Little)
			h, _ := endian.get_u16(data[20:22], .Little)
			if w > 0 && h > 0 {
				return {int(w), int(h)}, true
			}
		} else {
			w, _ := endian.get_i32(data[18:22], .Little)
			h, _ := endian.get_i32(data[22:26], .Little)
			if h < 0 {
				h = -h
			}
			if w > 0 && h > 0 {
				return {int(w), int(h)}, true
			}
		}
		return {}, false
	}

	// QOI: "qoif"
	if len(data) >= 14 && string(data[0:4]) == "qoif" {
		w, _ := endian.get_u32(data[4:8], .Big)
		h, _ := endian.get_u32(data[8:12], .Big)
		if w > 0 && h > 0 {
			return {int(w), int(h)}, true
		}
		return {}, false
	}

	// ICO / CUR: 00 00 (01|02) 00
	if len(data) >= 22 &&
	   data[0] == 0 &&
	   data[1] == 0 &&
	   (data[2] == 1 || data[2] == 2) &&
	   data[3] == 0 {
		count, _ := endian.get_u16(data[4:6], .Little)
		if count > 0 {
			w := int(data[6])
			h := int(data[7])
			if w == 0 {
				w = 256
			}
			if h == 0 {
				h = 256
			}
			return {w, h}, true
		}
		return {}, false
	}

	// TIFF: "II*\x00" or "MM\x00*"
	if len(data) >= 8 &&
	   ((data[0] == 'I' && data[1] == 'I' && data[2] == 42 && data[3] == 0) ||
			   (data[0] == 'M' && data[1] == 'M' && data[2] == 0 && data[3] == 42)) {
		return parse_tiff_dimensions(data)
	}

	// ISO BMFF (AVIF / HEIF / HEIC): "ftyp" at offset 4
	if len(data) >= 16 && string(data[4:8]) == "ftyp" {
		return parse_isobmff_dimensions(data)
	}

	// Netpbm (P1..P6)
	if data[0] == 'P' && data[1] >= '1' && data[1] <= '6' {
		return parse_netpbm_dimensions(data)
	}

	return {}, false
}

@(private = "file")
parse_webp_dimensions :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	chunk := string(data[12:16])
	switch chunk {
	case "VP8X":
		if len(data) < 30 {
			return {}, false
		}
		w := int(data[24]) | (int(data[25]) << 8) | (int(data[26]) << 16) + 1
		h := int(data[27]) | (int(data[28]) << 8) | (int(data[29]) << 16) + 1
		return {w, h}, w > 0 && h > 0
	case "VP8 ":
		if len(data) < 30 || data[23] != 0x9d || data[24] != 0x01 || data[25] != 0x2a {
			return {}, false
		}
		raw_w, _ := endian.get_u16(data[26:28], .Little)
		raw_h, _ := endian.get_u16(data[28:30], .Little)
		w := int(raw_w & 0x3fff)
		h := int(raw_h & 0x3fff)
		return {w, h}, w > 0 && h > 0
	case "VP8L":
		if len(data) < 25 || data[20] != 0x2f {
			return {}, false
		}
		b, _ := endian.get_u32(data[21:25], .Little)
		w := int(b & 0x3fff) + 1
		h := int((b >> 14) & 0x3fff) + 1
		return {w, h}, w > 0 && h > 0
	}
	return {}, false
}

@(private = "file")
parse_jpeg_dimensions :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	i := 2
	for i + 1 < len(data) {
		if data[i] != 0xff {
			i += 1
			continue
		}
		for i < len(data) && data[i] == 0xff {
			i += 1
		}
		if i >= len(data) {
			break
		}
		marker := data[i]
		i += 1
		if marker == 0xd9 || marker == 0xda { 	// EOI / SOS
			break
		}
		if marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8) {
			continue
		}
		if i + 1 >= len(data) {
			break
		}
		seg_len_u16, _ := endian.get_u16(data[i:i + 2], .Big)
		seg_len := int(seg_len_u16)
		if seg_len < 2 || i + seg_len > len(data) {
			break
		}
		is_sof :=
			(marker >= 0xc0 && marker <= 0xc3) ||
			(marker >= 0xc5 && marker <= 0xc7) ||
			(marker >= 0xc9 && marker <= 0xcb) ||
			(marker >= 0xcd && marker <= 0xcf)
		if is_sof && seg_len >= 7 {
			h, _ := endian.get_u16(data[i + 3:i + 5], .Big)
			w, _ := endian.get_u16(data[i + 5:i + 7], .Big)
			if w > 0 && h > 0 {
				return {int(w), int(h)}, true
			}
			return {}, false
		}
		i += seg_len
	}
	return {}, false
}

@(private = "file")
parse_tiff_dimensions :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	order: endian.Byte_Order = .Little if data[0] == 'I' else .Big
	ifd_off_u32, _ := endian.get_u32(data[4:8], order)
	ifd_off := int(ifd_off_u32)
	if ifd_off + 2 > len(data) {
		return {}, false
	}
	entries_u16, _ := endian.get_u16(data[ifd_off:ifd_off + 2], order)
	entries := int(entries_u16)
	w, h: int
	pos := ifd_off + 2
	for _ in 0 ..< entries {
		if pos + 12 > len(data) {
			break
		}
		tag, _ := endian.get_u16(data[pos:pos + 2], order)
		field_type, _ := endian.get_u16(data[pos + 2:pos + 4], order)
		val := 0
		if field_type == 3 { 	// SHORT
			v, _ := endian.get_u16(data[pos + 8:pos + 10], order)
			val = int(v)
		} else if field_type == 4 { 	// LONG
			v, _ := endian.get_u32(data[pos + 8:pos + 12], order)
			val = int(v)
		}
		if tag == 256 {
			w = val
		} else if tag == 257 {
			h = val
		}
		pos += 12
	}
	if w > 0 && h > 0 {
		return {w, h}, true
	}
	return {}, false
}

@(private = "file")
parse_isobmff_dimensions :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	// Scan for an 'ispe' box (Image Spatial Extents Property):
	// [4-byte size]['ispe'][4-byte version/flags][4-byte width][4-byte height]
	for i := 0; i + 16 <= len(data); i += 1 {
		if data[i] == 'i' && data[i + 1] == 's' && data[i + 2] == 'p' && data[i + 3] == 'e' {
			if i >= 4 {
				box_size, _ := endian.get_u32(data[i - 4:i], .Big)
				if box_size == 20 && i + 16 <= len(data) {
					w, _ := endian.get_u32(data[i + 8:i + 12], .Big)
					h, _ := endian.get_u32(data[i + 12:i + 16], .Big)
					if w > 0 && h > 0 {
						return {int(w), int(h)}, true
					}
				}
			}
		}
	}
	return {}, false
}

@(private = "file")
parse_netpbm_dimensions :: proc(data: []u8) -> (dims: Image_Dimensions, ok: bool) {
	i := 2
	read_token :: proc(data: []u8, idx: ^int) -> (val: int, ok: bool) {
		for idx^ < len(data) {
			c := data[idx^]
			if c == '#' {
				for idx^ < len(data) && data[idx^] != '\n' {
					idx^ += 1
				}
			} else if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
				idx^ += 1
			} else {
				break
			}
		}
		start := idx^
		for idx^ < len(data) {
			c := data[idx^]
			if c < '0' || c > '9' {
				break
			}
			idx^ += 1
		}
		if idx^ == start {
			return 0, false
		}
		return strconv.parse_int(string(data[start:idx^]))
	}
	w := read_token(data, &i) or_return
	h := read_token(data, &i) or_return
	if w > 0 && h > 0 {
		return {w, h}, true
	}
	return {}, false
}
