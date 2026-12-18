package rift

import "core:encoding/json"
import "core:strings"
import "core:sys/linux"

Api_Request :: struct {
	command:  string,
	id:       string `json:",omitempty"`,
	snapshot: Maybe(bool) `json:",omitempty"`,
}

History_Action :: enum {
	Stored,
	Activated,
	Deleted,
	Cleared,
}

history_action_str :: proc(action: History_Action) -> string {
	switch action {
	case .Stored:
		return "stored"
	case .Activated:
		return "activated"
	case .Deleted:
		return "deleted"
	case .Cleared:
		return "cleared"
	}
	return "stored"
}

Api_Ok_Response :: struct($T: typeid) {
	ok:   bool,
	data: T,
}

Api_Ok_Empty :: struct {
	ok: bool,
}

Api_Error_Response :: struct {
	ok:    bool,
	error: string,
}

Api_Subscribe_Data :: struct {
	revision: u64,
	items:    Maybe([]History_Item) `json:",omitempty"`,
}

Api_Status_Data :: struct {
	stored_items:     int,
	stored_bytes:     u64,
	assume_ownership: bool,
	config:           Config,
	seats:            int,
}

Api_History_Event :: struct {
	event:    string,
	revision: u64,
	action:   string,
	id:       Maybe(string) `json:",omitempty"`,
	item:     Maybe(History_Item) `json:",omitempty"`,
	evicted:  []string `json:",omitempty"`,
}

Api_Response_Raw :: struct {
	ok:    bool,
	data:  json.Value,
	error: Maybe(string),
}

marshal_ndjson_line :: proc(
	v: any,
	allocator := context.temp_allocator,
) -> (
	line: []u8,
	err: Err,
) {
	b := strings.builder_make(0, 128, allocator)
	if jerr := json.marshal_to_builder(&b, v, opt = {spec = .JSON}); jerr != nil {
		strings.builder_destroy(&b)
		return nil, errf("failed to encode JSON: %v", jerr)
	}
	strings.write_byte(&b, '\n')
	return b.buf[:], {}
}

unix_sockaddr_from_path :: proc(path: string) -> (addr: linux.Sock_Addr_Un, err: Err) {
	if len(path) == 0 || len(path) >= len(addr.sun_path) {
		return {}, errf("invalid Unix socket path %q", path)
	}
	addr.sun_family = .UNIX
	copy(addr.sun_path[:len(path)], transmute([]u8)path)
	addr.sun_path[len(path)] = 0
	return addr, {}
}

set_socket_timeout :: proc(fd: linux.Fd, seconds: int) -> Err {
	tv := linux.Time_Val {
		seconds      = seconds,
		microseconds = 0,
	}
	if err := linux.setsockopt(fd, .SOCKET, .RCVTIMEO, &tv); err != .NONE {
		return errf("failed to set socket read timeout: %v", err)
	}
	if err := linux.setsockopt(fd, .SOCKET, .SNDTIMEO, &tv); err != .NONE {
		return errf("failed to set socket write timeout: %v", err)
	}
	return {}
}

fd_write_all :: proc(fd: linux.Fd, data: []u8) -> Err {
	offset := 0
	for offset < len(data) {
		n, err := linux.send(fd, data[offset:], {.NOSIGNAL})
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return errf("socket write failed: %v", err)
		}
		if n == 0 {
			return errs("socket closed while writing")
		}
		offset += n
	}
	return {}
}

Fd_Line_Reader :: struct {
	fd:    linux.Fd,
	buf:   [16 * 1024]u8,
	start: int,
	end:   int,
}

fd_line_reader_next :: proc(
	r: ^Fd_Line_Reader,
	max_bytes: int,
	allocator := context.allocator,
) -> (
	line: string,
	eof: bool,
	err: Err,
) {
	out := make([dynamic]u8, 0, 256, allocator)
	for {
		for i in r.start ..< r.end {
			if r.buf[i] == '\n' {
				seg := r.buf[r.start:i]
				if len(out) + len(seg) > max_bytes {
					delete(out)
					return "", false, errs("API line exceeded maximum length")
				}
				append(&out, ..seg)
				r.start = i + 1
				return string(out[:]), false, {}
			}
		}

		if r.end > r.start {
			seg := r.buf[r.start:r.end]
			if len(out) + len(seg) > max_bytes {
				delete(out)
				return "", false, errs("API line exceeded maximum length")
			}
			append(&out, ..seg)
			r.start = 0
			r.end = 0
		}

		n, rerr := linux.read(r.fd, r.buf[:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			delete(out)
			return "", false, errf("socket read failed: %v", rerr)
		}
		if n == 0 {
			if len(out) == 0 {
				delete(out)
				return "", true, {}
			}
			return string(out[:]), false, {}
		}
		r.start = 0
		r.end = n
	}
}

api_connect_at :: proc(
	path: string,
	req: Api_Request,
) -> (
	fd: linux.Fd,
	unavailable: bool,
	err: Err,
) {
	addr, aerr := unix_sockaddr_from_path(path)
	if !err_is_nil(aerr) {
		return -1, false, aerr
	}

	sock, serr := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
	if serr != .NONE {
		return -1, false, errf("failed to create Unix socket: %v", serr)
	}
	cleanup := true
	defer if cleanup {
		linux.close(sock)
	}

	if cerr := linux.connect(sock, &addr); cerr != .NONE {
		is_unavail := cerr == .ENOENT || cerr == .ECONNREFUSED
		return -1, is_unavail, errf("failed to connect to daemon socket %q: %v", path, cerr)
	}
	if terr := set_socket_timeout(sock, API_TIMEOUT_SECONDS); !err_is_nil(terr) {
		return -1, false, terr
	}

	payload, merr := marshal_ndjson_line(req, context.temp_allocator)
	if !err_is_nil(merr) {
		return -1, false, merr
	}
	if werr := fd_write_all(sock, payload); !err_is_nil(werr) {
		return -1, false, werr
	}

	cleanup = false
	return sock, false, {}
}

api_request_at :: proc(
	path: string,
	req: Api_Request,
	allocator := context.allocator,
) -> (
	raw_line: string,
	unavailable: bool,
	err: Err,
) {
	sock, unavail, cerr := api_connect_at(path, req)
	if !err_is_nil(cerr) {
		return "", unavail, cerr
	}
	defer linux.close(sock)

	buf := make([dynamic]u8, 0, 4096, allocator)
	chunk: [64 * 1024]u8
	for {
		n, rerr := linux.read(sock, chunk[:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			delete(buf)
			return "", false, errf("socket read failed: %v", rerr)
		}
		if n == 0 {
			break
		}
		nl_idx := -1
		for i in 0 ..< n {
			if chunk[i] == '\n' {
				nl_idx = i
				break
			}
		}
		payload_len := nl_idx if nl_idx >= 0 else n
		if len(buf) + payload_len > 64 * 1024 * 1024 {
			delete(buf)
			return "", false, errs("API response exceeded maximum length")
		}
		append(&buf, ..chunk[:payload_len])
		if nl_idx >= 0 {
			break
		}
	}
	if len(buf) == 0 {
		delete(buf)
		return "", false, errs("daemon returned an empty response")
	}
	return string(buf[:]), false, {}
}

api_request :: proc(
	req: Api_Request,
	allocator := context.allocator,
) -> (
	raw_line: string,
	unavailable: bool,
	err: Err,
) {
	path, perr := socket_path(context.temp_allocator)
	if !err_is_nil(perr) {
		return "", true, perr
	}
	return api_request_at(path, req, allocator)
}

api_parse_response :: proc(
	raw_line: string,
	allocator := context.allocator,
) -> (
	resp: Api_Response_Raw,
	err: Err,
) {
	val, perr := json.parse(
		transmute([]u8)raw_line,
		spec = .JSON,
		parse_integers = true,
		allocator = allocator,
	)
	if perr != .None {
		return {}, errf("invalid daemon JSON response: %v", perr)
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		json.destroy_value(val, allocator)
		return {}, errs("daemon response was not a JSON object")
	}

	ok_val, has_ok := obj["ok"]
	ok_bool, is_bool := ok_val.(json.Boolean)
	if !has_ok || !is_bool {
		json.destroy_value(val, allocator)
		return {}, errs("daemon response missing boolean 'ok' field")
	}
	resp.ok = ok_bool

	if data_val, has_data := obj["data"]; has_data {
		resp.data = json.clone_value(data_val, allocator)
	}
	if err_val, has_err := obj["error"]; has_err {
		if err_str, is_str := err_val.(json.String); is_str {
			resp.error = strings.clone(err_str, allocator)
		}
	}
	json.destroy_value(val, allocator)
	return resp, {}
}

api_response_destroy :: proc(resp: ^Api_Response_Raw, allocator := context.allocator) {
	if resp.data != nil {
		json.destroy_value(resp.data, allocator)
		resp.data = nil
	}
	if e, has_e := resp.error.?; has_e {
		delete(e, allocator)
		resp.error = nil
	}
}

api_subscribe_at :: proc(path: string) -> (reader: Fd_Line_Reader, err: Err) {
	sock, _, cerr := api_connect_at(path, Api_Request{command = "subscribe"})
	if !err_is_nil(cerr) {
		return {}, cerr
	}
	cleanup := true
	defer if cleanup {
		linux.close(sock)
	}

	reader = Fd_Line_Reader {
		fd = sock,
	}
	line, eof, rerr := fd_line_reader_next(&reader, 64 * 1024 * 1024, context.temp_allocator)
	if !err_is_nil(rerr) {
		return {}, rerr
	}
	if eof {
		return {}, errs("daemon returned an empty response")
	}

	resp, perr := api_parse_response(line, context.temp_allocator)
	if !err_is_nil(perr) {
		return {}, perr
	}
	if !resp.ok {
		if msg, has_msg := resp.error.?; has_msg {
			return {}, errf("daemon error: %s", msg)
		}
		return {}, errs("daemon error: subscription failed")
	}
	if terr := set_socket_timeout(sock, 0); !err_is_nil(terr) {
		return {}, terr
	}

	cleanup = false
	return reader, {}
}

api_subscribe :: proc() -> (reader: Fd_Line_Reader, err: Err) {
	path, perr := socket_path(context.temp_allocator)
	if !err_is_nil(perr) {
		return {}, perr
	}
	return api_subscribe_at(path)
}
