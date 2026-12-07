package rift

import "core:container/queue"
import "core:encoding/endian"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

WL_DISPLAY_ID :: u32(1)
WL_SERVER_ID_START :: u32(0xff000000)

@(private = "file")
SOL_SOCKET_LINUX :: i32(1)
@(private = "file")
SCM_RIGHTS_LINUX :: i32(1)
@(private = "file")
MAX_FDS_PER_SENDMSG :: 28

Wl_Object_Kind :: enum {
	Display,
	Registry,
	Callback,
	Seat,
	Data_Control_Manager,
	Data_Control_Device,
	Data_Control_Source,
	Data_Control_Offer,
}

Wl_Event_Display_Error :: struct {
	object_id: u32,
	code:      u32,
	message:   string,
}

Wl_Event_Callback_Done :: struct {
	callback_id: u32,
	data:        u32,
}

Wl_Event_Registry_Global :: struct {
	name:      u32,
	interface: string,
	version:   u32,
}

Wl_Event_Registry_Global_Remove :: struct {
	name: u32,
}

Wl_Event_Data_Offer :: struct {
	device_id: u32,
	offer_id:  u32,
}

Wl_Event_Selection :: struct {
	device_id: u32,
	offer_id:  u32,
}

Wl_Event_Primary_Selection :: struct {
	device_id: u32,
	offer_id:  u32,
}

Wl_Event_Device_Finished :: struct {
	device_id: u32,
}

Wl_Event_Offer_Mime :: struct {
	offer_id:  u32,
	mime_type: string,
}

Wl_Event_Source_Send :: struct {
	source_id: u32,
	mime_type: string,
	fd:        linux.Fd,
}

Wl_Event_Source_Cancelled :: struct {
	source_id: u32,
}

Wl_Event :: union {
	Wl_Event_Display_Error,
	Wl_Event_Callback_Done,
	Wl_Event_Registry_Global,
	Wl_Event_Registry_Global_Remove,
	Wl_Event_Data_Offer,
	Wl_Event_Selection,
	Wl_Event_Primary_Selection,
	Wl_Event_Device_Finished,
	Wl_Event_Offer_Mime,
	Wl_Event_Source_Send,
	Wl_Event_Source_Cancelled,
}

Wl_Out_Fd :: struct {
	fd:      linux.Fd,
	msg_end: int,
}

Wl_Conn :: struct {
	fd:         linux.Fd,
	next_id:    u32,
	free_ids:   [dynamic]u32,
	objects:    map[u32]Wl_Object_Kind,
	zombies:    map[u32]Wl_Object_Kind,
	in_buf:     [dynamic]u8,
	in_offset:  int,
	in_fds:     queue.Queue(linux.Fd),
	out_buf:    [dynamic]u8,
	out_offset: int,
	out_fds:    queue.Queue(Wl_Out_Fd),
}

wl_conn_init_fd :: proc(fd: linux.Fd, allocator := context.allocator) -> Wl_Conn {
	c := Wl_Conn {
		fd       = fd,
		next_id  = 2,
		free_ids = make([dynamic]u32, allocator),
		objects  = make(map[u32]Wl_Object_Kind, 32, allocator),
		zombies  = make(map[u32]Wl_Object_Kind, 16, allocator),
		in_buf   = make([dynamic]u8, 0, 4096, allocator),
		out_buf  = make([dynamic]u8, 0, 4096, allocator),
	}
	queue.init(&c.in_fds, 16, allocator)
	queue.init(&c.out_fds, 16, allocator)
	c.objects[WL_DISPLAY_ID] = .Display
	return c
}

wl_conn_destroy :: proc(c: ^Wl_Conn) {
	if c.fd >= 0 {
		linux.close(c.fd)
		c.fd = -1
	}
	for queue.len(c.in_fds) > 0 {
		linux.close(queue.pop_front(&c.in_fds))
	}
	for queue.len(c.out_fds) > 0 {
		linux.close(queue.pop_front(&c.out_fds).fd)
	}
	queue.destroy(&c.in_fds)
	queue.destroy(&c.out_fds)
	delete(c.free_ids)
	delete(c.objects)
	delete(c.zombies)
	delete(c.in_buf)
	delete(c.out_buf)
}

wl_connect :: proc(allocator := context.allocator) -> (conn: Wl_Conn, err: Err) {
	if sock_env := os.get_env("WAYLAND_SOCKET", context.temp_allocator); sock_env != "" {
		raw_fd, parsed := strconv.parse_int(sock_env)
		if !parsed || raw_fd < 0 {
			return {}, errf("invalid WAYLAND_SOCKET value %q", sock_env)
		}
		_ = os.unset_env("WAYLAND_SOCKET")
		return wl_conn_init_fd(linux.Fd(raw_fd), allocator), {}
	}

	display_name := os.get_env("WAYLAND_DISPLAY", context.temp_allocator)
	if display_name == "" {
		display_name = "wayland-0"
	}

	sock_path: string
	if strings.has_prefix(display_name, "/") {
		sock_path = display_name
	} else {
		runtime_dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
		if runtime_dir == "" {
			return {}, errs("failed to connect to Wayland: XDG_RUNTIME_DIR is not set")
		}
		joined, jerr := filepath.join({runtime_dir, display_name}, context.temp_allocator)
		if jerr != nil {
			return {}, errf("failed to build Wayland socket path: %v", jerr)
		}
		sock_path = joined
	}

	addr, aerr := unix_sockaddr_from_path(sock_path)
	if !err_is_nil(aerr) {
		return {}, aerr
	}

	fd, serr := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
	if serr != .NONE {
		return {}, errf("failed to connect to Wayland: socket error %v", serr)
	}
	if cerr := linux.connect(fd, &addr); cerr != .NONE {
		linux.close(fd)
		return {}, errf("failed to connect to Wayland (%s): %v", sock_path, cerr)
	}
	return wl_conn_init_fd(fd, allocator), {}
}

wl_alloc_id :: proc(c: ^Wl_Conn, kind: Wl_Object_Kind) -> u32 {
	id: u32
	if len(c.free_ids) > 0 {
		id = pop(&c.free_ids)
	} else {
		id = c.next_id
		c.next_id += 1
	}
	c.objects[id] = kind
	return id
}

wl_mark_destroyed :: proc(c: ^Wl_Conn, id: u32) {
	if kind, exists := c.objects[id]; exists {
		delete_key(&c.objects, id)
		if id < WL_SERVER_ID_START {
			c.zombies[id] = kind
		}
	}
}

@(private = "file")
wl_append_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
wl_append_string :: proc(buf: ^[dynamic]u8, s: string) {
	str_len := u32(len(s) + 1)
	wl_append_u32(buf, str_len)
	append(buf, ..(transmute([]u8)s))
	append(buf, 0)
	pad := (4 - (int(str_len) & 3)) & 3
	for _ in 0 ..< pad {
		append(buf, 0)
	}
}

@(private = "file")
wl_begin_msg :: proc(c: ^Wl_Conn, object_id: u32, opcode: u16) -> int {
	start := len(c.out_buf)
	wl_append_u32(&c.out_buf, object_id)
	wl_append_u32(&c.out_buf, u32(opcode))
	return start
}

@(private = "file")
wl_end_msg :: proc(c: ^Wl_Conn, start: int, opcode: u16) {
	size := u32(len(c.out_buf) - start)
	endian.put_u32(c.out_buf[start + 4:start + 8], .Little, (size << 16) | u32(opcode))
}

wl_display_sync :: proc(c: ^Wl_Conn) -> u32 {
	cb_id := wl_alloc_id(c, .Callback)
	start := wl_begin_msg(c, WL_DISPLAY_ID, 0)
	wl_append_u32(&c.out_buf, cb_id)
	wl_end_msg(c, start, 0)
	return cb_id
}

wl_display_get_registry :: proc(c: ^Wl_Conn) -> u32 {
	reg_id := wl_alloc_id(c, .Registry)
	start := wl_begin_msg(c, WL_DISPLAY_ID, 1)
	wl_append_u32(&c.out_buf, reg_id)
	wl_end_msg(c, start, 1)
	return reg_id
}

wl_registry_bind :: proc(
	c: ^Wl_Conn,
	registry_id: u32,
	name: u32,
	iface: string,
	version: u32,
	kind: Wl_Object_Kind,
) -> u32 {
	obj_id := wl_alloc_id(c, kind)
	start := wl_begin_msg(c, registry_id, 0)
	wl_append_u32(&c.out_buf, name)
	wl_append_string(&c.out_buf, iface)
	wl_append_u32(&c.out_buf, version)
	wl_append_u32(&c.out_buf, obj_id)
	wl_end_msg(c, start, 0)
	return obj_id
}

wl_seat_release :: proc(c: ^Wl_Conn, seat_id: u32, seat_version: u32) {
	if seat_version >= 5 {
		start := wl_begin_msg(c, seat_id, 3)
		wl_end_msg(c, start, 3)
		wl_mark_destroyed(c, seat_id)
	}
}

wl_data_control_manager_create_source :: proc(c: ^Wl_Conn, manager_id: u32) -> u32 {
	source_id := wl_alloc_id(c, .Data_Control_Source)
	start := wl_begin_msg(c, manager_id, 0)
	wl_append_u32(&c.out_buf, source_id)
	wl_end_msg(c, start, 0)
	return source_id
}

wl_data_control_manager_get_device :: proc(c: ^Wl_Conn, manager_id: u32, seat_id: u32) -> u32 {
	device_id := wl_alloc_id(c, .Data_Control_Device)
	start := wl_begin_msg(c, manager_id, 1)
	wl_append_u32(&c.out_buf, device_id)
	wl_append_u32(&c.out_buf, seat_id)
	wl_end_msg(c, start, 1)
	return device_id
}

wl_data_control_device_set_selection :: proc(c: ^Wl_Conn, device_id: u32, source_id: u32) {
	start := wl_begin_msg(c, device_id, 0)
	wl_append_u32(&c.out_buf, source_id)
	wl_end_msg(c, start, 0)
}

wl_data_control_device_destroy :: proc(c: ^Wl_Conn, device_id: u32) {
	start := wl_begin_msg(c, device_id, 1)
	wl_end_msg(c, start, 1)
	wl_mark_destroyed(c, device_id)
}

wl_data_control_source_offer :: proc(c: ^Wl_Conn, source_id: u32, mime: string) {
	start := wl_begin_msg(c, source_id, 0)
	wl_append_string(&c.out_buf, mime)
	wl_end_msg(c, start, 0)
}

wl_data_control_source_destroy :: proc(c: ^Wl_Conn, source_id: u32) {
	start := wl_begin_msg(c, source_id, 1)
	wl_end_msg(c, start, 1)
	wl_mark_destroyed(c, source_id)
}

// Takes ownership of fd and closes it after sending over SCM_RIGHTS.
wl_data_control_offer_receive :: proc(c: ^Wl_Conn, offer_id: u32, mime: string, fd: linux.Fd) {
	start := wl_begin_msg(c, offer_id, 0)
	wl_append_string(&c.out_buf, mime)
	wl_end_msg(c, start, 0)
	queue.push_back(&c.out_fds, Wl_Out_Fd{fd = fd, msg_end = len(c.out_buf)})
}

wl_data_control_offer_destroy :: proc(c: ^Wl_Conn, offer_id: u32) {
	start := wl_begin_msg(c, offer_id, 1)
	wl_end_msg(c, start, 1)
	wl_mark_destroyed(c, offer_id)
}

wl_has_pending_write :: #force_inline proc(c: ^Wl_Conn) -> bool {
	return c.out_offset < len(c.out_buf) || queue.len(c.out_fds) > 0
}

@(private = "file")
cmsg_align :: #force_inline proc(n: uint) -> uint {
	align :: uint(size_of(uint))
	return (n + align - 1) & ~(align - 1)
}

@(private = "file")
cmsg_hdr_len :: #force_inline proc() -> uint {
	return cmsg_align(size_of(posix.cmsghdr))
}

@(private = "file")
cmsg_len :: #force_inline proc(data_len: uint) -> uint {
	return cmsg_hdr_len() + data_len
}

@(private = "file")
cmsg_space :: #force_inline proc(data_len: uint) -> uint {
	return cmsg_hdr_len() + cmsg_align(data_len)
}

wl_flush :: proc(c: ^Wl_Conn, nonblocking := false) -> Err {
	for c.out_offset < len(c.out_buf) {
		send_end := len(c.out_buf)
		fd_count := queue.len(c.out_fds)
		if fd_count > MAX_FDS_PER_SENDMSG {
			fd_count = MAX_FDS_PER_SENDMSG
			send_end = min(send_end, queue.get(&c.out_fds, fd_count - 1).msg_end)
		}
		remaining := c.out_buf[c.out_offset:send_end]
		iov := [1]linux.IO_Vec{{base = raw_data(remaining), len = len(remaining)}}

		ctrl_words: [64]u64
		ctrl_bytes := mem.slice_data_cast([]u8, ctrl_words[:])

		hdr := linux.Msg_Hdr {
			iov = iov[:],
		}
		if fd_count > 0 {
			data_bytes := uint(fd_count * size_of(linux.Fd))
			chdr := (^posix.cmsghdr)(raw_data(ctrl_bytes))
			chdr.cmsg_len = cmsg_len(data_bytes)
			chdr.cmsg_level = SOL_SOCKET_LINUX
			chdr.cmsg_type = SCM_RIGHTS_LINUX
			dst_fds := ([^]linux.Fd)(
				rawptr(uintptr(raw_data(ctrl_bytes)) + uintptr(cmsg_hdr_len())),
			)
			for i in 0 ..< fd_count {
				dst_fds[i] = queue.get(&c.out_fds, i).fd
			}
			hdr.control = ctrl_bytes[:cmsg_space(data_bytes)]
		}

		flags := linux.Socket_Msg{.NOSIGNAL}
		if nonblocking {
			flags += {.DONTWAIT}
		}

		n, serr := linux.sendmsg(c.fd, &hdr, flags)
		if serr == .EINTR {
			continue
		}
		if nonblocking && (serr == .EAGAIN || serr == .EWOULDBLOCK) {
			break
		}
		if serr != .NONE {
			return errf("Wayland send failed: %v", serr)
		}
		if n == 0 {
			return errs("Wayland connection closed while flushing")
		}

		c.out_offset += n
		for _ in 0 ..< fd_count {
			linux.close(queue.pop_front(&c.out_fds).fd)
		}
	}

	if c.out_offset >= len(c.out_buf) {
		clear(&c.out_buf)
		c.out_offset = 0
	} else if c.out_offset > 4096 {
		shift := c.out_offset
		rem := len(c.out_buf) - shift
		copy(c.out_buf[:rem], c.out_buf[shift:])
		resize(&c.out_buf, rem)
		c.out_offset = 0
		for i in 0 ..< queue.len(c.out_fds) {
			entry := queue.get(&c.out_fds, i)
			entry.msg_end = max(entry.msg_end - shift, 1)
			queue.set(&c.out_fds, i, entry)
		}
	}
	return {}
}

wl_recv :: proc(c: ^Wl_Conn, nonblocking := true) -> (got_data: bool, err: Err) {
	read_buf: [8192]u8
	ctrl_words: [128]u64
	ctrl_bytes := mem.slice_data_cast([]u8, ctrl_words[:])

	for {
		iov := [1]linux.IO_Vec{{base = raw_data(read_buf[:]), len = len(read_buf)}}
		hdr := linux.Msg_Hdr {
			iov     = iov[:],
			control = ctrl_bytes,
		}
		flags := linux.Socket_Msg{.CMSG_CLOEXEC}
		if nonblocking {
			flags += {.DONTWAIT}
		}

		n, rerr := linux.recvmsg(c.fd, &hdr, flags)
		if rerr == .EINTR {
			continue
		}
		if rerr == .EAGAIN || rerr == .EWOULDBLOCK {
			return got_data, {}
		}
		if rerr != .NONE {
			return false, errf("Wayland receive failed: %v", rerr)
		}
		if n == 0 {
			return false, errs("Wayland compositor disconnected")
		}
		if .CTRUNC in hdr.flags {
			return false, errs("Wayland control message truncated")
		}

		append(&c.in_buf, ..read_buf[:n])
		got_data = true

		ctrl_len := uint(len(hdr.control))
		off := uint(0)
		for off + size_of(posix.cmsghdr) <= ctrl_len {
			chdr := (^posix.cmsghdr)(rawptr(uintptr(raw_data(ctrl_bytes)) + uintptr(off)))
			if chdr.cmsg_len < cmsg_hdr_len() || off + chdr.cmsg_len > ctrl_len {
				break
			}
			if chdr.cmsg_level == SOL_SOCKET_LINUX && chdr.cmsg_type == SCM_RIGHTS_LINUX {
				data_len := chdr.cmsg_len - cmsg_hdr_len()
				fd_count := int(data_len / size_of(linux.Fd))
				fds := ([^]linux.Fd)(
					rawptr(uintptr(raw_data(ctrl_bytes)) + uintptr(off + cmsg_hdr_len())),
				)
				for i in 0 ..< fd_count {
					queue.push_back(&c.in_fds, fds[i])
				}
			}
			step := cmsg_align(chdr.cmsg_len)
			if step == 0 {
				break
			}
			off += step
		}

		if !nonblocking {
			return true, {}
		}
	}
}

@(private = "file")
wl_read_u32 :: proc(payload: []u8, pos: ^int) -> (val: u32, ok: bool) {
	if pos^ + 4 > len(payload) {
		return 0, false
	}
	val, _ = endian.get_u32(payload[pos^:pos^ + 4], .Little)
	pos^ += 4
	return val, true
}

@(private = "file")
wl_read_string :: proc(
	payload: []u8,
	pos: ^int,
	allocator := context.allocator,
) -> (
	s: string,
	ok: bool,
) {
	raw_len := wl_read_u32(payload, pos) or_return
	if raw_len == 0 {
		return "", true
	}
	padded := int((raw_len + 3) & ~u32(3))
	if pos^ + padded > len(payload) {
		return "", false
	}
	str_bytes := payload[pos^:pos^ + int(raw_len) - 1]
	pos^ += padded
	return strings.clone(string(str_bytes), allocator), true
}

wl_next_event :: proc(
	c: ^Wl_Conn,
	allocator := context.temp_allocator,
) -> (
	ev: Wl_Event,
	has_event: bool,
	err: Err,
) {
	for {
		avail := len(c.in_buf) - c.in_offset
		if avail < 8 {
			if c.in_offset > 0 {
				if avail > 0 {
					copy(c.in_buf[:avail], c.in_buf[c.in_offset:])
				}
				resize(&c.in_buf, avail)
				c.in_offset = 0
			}
			return nil, false, {}
		}

		hdr_slice := c.in_buf[c.in_offset:c.in_offset + 8]
		object_id, _ := endian.get_u32(hdr_slice[0:4], .Little)
		word1, _ := endian.get_u32(hdr_slice[4:8], .Little)
		msg_size := int(word1 >> 16)
		opcode := u16(word1 & 0xffff)

		if msg_size < 8 {
			return nil, false, errf("invalid Wayland message size %d", msg_size)
		}
		if avail < msg_size {
			return nil, false, {}
		}

		payload := c.in_buf[c.in_offset + 8:c.in_offset + msg_size]
		c.in_offset += msg_size

		kind, alive := c.objects[object_id]
		if !alive {
			if zkind, is_zombie := c.zombies[object_id]; is_zombie {
				if zkind == .Data_Control_Source && opcode == 0 && queue.len(c.in_fds) > 0 {
					linux.close(queue.pop_front(&c.in_fds))
				}
			}
			continue
		}

		pos := 0
		switch kind {
		case .Display:
			switch opcode {
			case 0:
				err_obj, ok1 := wl_read_u32(payload, &pos)
				code, ok2 := wl_read_u32(payload, &pos)
				msg, ok3 := wl_read_string(payload, &pos, allocator)
				if !ok1 || !ok2 || !ok3 {
					return nil, false, errs("malformed wl_display.error event")
				}
				return Wl_Event_Display_Error {
					object_id = err_obj,
					code = code,
					message = msg,
				}, true, {}
			case 1:
				del_id, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed wl_display.delete_id event")
				}
				delete_key(&c.zombies, del_id)
				delete_key(&c.objects, del_id)
				if del_id < WL_SERVER_ID_START {
					append(&c.free_ids, del_id)
				}
				continue
			}

		case .Callback:
			if opcode == 0 {
				data, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed wl_callback.done event")
				}
				wl_mark_destroyed(c, object_id)
				return Wl_Event_Callback_Done{callback_id = object_id, data = data}, true, {}
			}

		case .Registry:
			switch opcode {
			case 0:
				name, ok1 := wl_read_u32(payload, &pos)
				iface, ok2 := wl_read_string(payload, &pos, allocator)
				ver, ok3 := wl_read_u32(payload, &pos)
				if !ok1 || !ok2 || !ok3 {
					return nil, false, errs("malformed wl_registry.global event")
				}
				return Wl_Event_Registry_Global {
					name = name,
					interface = iface,
					version = ver,
				}, true, {}
			case 1:
				name, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed wl_registry.global_remove event")
				}
				return Wl_Event_Registry_Global_Remove{name = name}, true, {}
			}

		case .Seat, .Data_Control_Manager:
			continue

		case .Data_Control_Device:
			switch opcode {
			case 0:
				offer_id, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed data_offer event")
				}
				c.objects[offer_id] = .Data_Control_Offer
				return Wl_Event_Data_Offer{device_id = object_id, offer_id = offer_id}, true, {}
			case 1:
				offer_id, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed selection event")
				}
				return Wl_Event_Selection{device_id = object_id, offer_id = offer_id}, true, {}
			case 2:
				return Wl_Event_Device_Finished{device_id = object_id}, true, {}
			case 3:
				offer_id, ok1 := wl_read_u32(payload, &pos)
				if !ok1 {
					return nil, false, errs("malformed primary_selection event")
				}
				return Wl_Event_Primary_Selection {
					device_id = object_id,
					offer_id = offer_id,
				}, true, {}
			}

		case .Data_Control_Offer:
			if opcode == 0 {
				mime, ok1 := wl_read_string(payload, &pos, allocator)
				if !ok1 {
					return nil, false, errs("malformed offer event")
				}
				return Wl_Event_Offer_Mime{offer_id = object_id, mime_type = mime}, true, {}
			}

		case .Data_Control_Source:
			switch opcode {
			case 0:
				mime, ok1 := wl_read_string(payload, &pos, allocator)
				if !ok1 || queue.len(c.in_fds) == 0 {
					return nil, false, errs("malformed source send event")
				}
				fd := queue.pop_front(&c.in_fds)
				return Wl_Event_Source_Send {
					source_id = object_id,
					mime_type = mime,
					fd = fd,
				}, true, {}
			case 1:
				return Wl_Event_Source_Cancelled{source_id = object_id}, true, {}
			}
		}
	}
}
