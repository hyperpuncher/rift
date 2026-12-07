package rift

import "base:runtime"
import "core:container/queue"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

// Kept in storage, excluded from replayed offers because it identifies the original SDL source.
SDL_SOURCE_ID_MIME :: "application/x-sdl3-source-id"
CAPTURE_SPILL_THRESHOLD :: 64 * 1024
API_MAX_REQUEST_BYTES :: 64 * 1024
API_MAX_WRITE_BYTES :: 16 * 1024 * 1024

@(private = "file")
g_signal_write_fd: linux.Fd = -1

@(private = "file")
handle_shutdown_signal :: proc "c" (sig: posix.Signal) {
	_ = sig
	if g_signal_write_fd >= 0 {
		b := [1]u8{1}
		_, _ = linux.write(g_signal_write_fd, b[:])
	}
}

@(private = "file")
install_signal_handlers :: proc() -> (read_fd: linux.Fd, write_fd: linux.Fd, err: Err) {
	fds: [2]linux.Fd
	if serr := linux.pipe2(&fds, {.CLOEXEC, .NONBLOCK}); serr != .NONE {
		return -1, -1, errf("failed to create signal pipe: %v", serr)
	}
	g_signal_write_fd = fds[1]

	ign: posix.sigaction_t
	ign.sa_handler = transmute(type_of(ign.sa_handler))posix.SIG_IGN
	posix.sigemptyset(&ign.sa_mask)
	_ = posix.sigaction(.SIGPIPE, &ign, nil)

	act: posix.sigaction_t
	act.sa_handler = handle_shutdown_signal
	posix.sigemptyset(&act.sa_mask)
	act.sa_flags = {.RESTART}
	if posix.sigaction(.SIGINT, &act, nil) != .OK || posix.sigaction(.SIGTERM, &act, nil) != .OK {
		g_signal_write_fd = -1
		linux.close(fds[0])
		linux.close(fds[1])
		return -1, -1, errs("failed to install signal handlers")
	}
	return fds[0], fds[1], {}
}

@(private = "file")
remove_signal_handlers :: proc(read_fd, write_fd: linux.Fd) {
	dfl: posix.sigaction_t
	dfl.sa_handler = transmute(type_of(dfl.sa_handler))posix.SIG_DFL
	posix.sigemptyset(&dfl.sa_mask)
	_ = posix.sigaction(.SIGINT, &dfl, nil)
	_ = posix.sigaction(.SIGTERM, &dfl, nil)
	g_signal_write_fd = -1
	if read_fd >= 0 {
		linux.close(read_fd)
	}
	if write_fd >= 0 {
		linux.close(write_fd)
	}
}

Offer :: struct {
	id:         u32,
	mime_types: [dynamic]string,
}

offer_destroy :: proc(o: ^Offer) {
	for m in o.mime_types {
		delete(m)
	}
	delete(o.mime_types)
}

Active_Source :: struct {
	source_id:  u32,
	item_id:    string,
	unique_fds: [dynamic]linux.Fd,
	payloads:   map[string]linux.Fd,
}

active_source_destroy :: proc(s: ^Active_Source) {
	delete(s.item_id)
	for mime in s.payloads {
		delete(mime)
	}
	delete(s.payloads)
	for fd in s.unique_fds {
		if fd >= 0 {
			linux.close(fd)
		}
	}
	delete(s.unique_fds)
}

Seat :: struct {
	name:                  u32,
	seat_id:               u32,
	seat_version:          u32,
	device_id:             u32,
	offers:                map[u32]Offer,
	has_active_source:     bool,
	active_source:         Active_Source,
	ignore_next_selection: bool,
}

Selection_Kind :: enum {
	Offer,
	Clear,
}

Selection_Event :: struct {
	kind:      Selection_Kind,
	seat_name: u32,
	offer:     Offer,
}

@(private = "file")
Pending_Seat :: struct {
	name:    u32,
	version: u32,
}

Api_Client :: struct {
	fd:                linux.Fd,
	read_buf:          [dynamic]u8,
	write_buf:         [dynamic]u8,
	write_offset:      int,
	subscribed:        bool,
	read_eof:          bool,
	close_after_write: bool,
	dead:              bool,
	idle_deadline:     time.Tick,
}

@(private = "file")
Capture_Pipe :: struct {
	position:      int,
	mime:          string,
	pipe_fd:       linux.Fd,
	file_fd:       linux.Fd,
	path:          string,
	mem_buf:       [dynamic]u8,
	spilled:       bool,
	hasher:        sha2.Context_256,
	size:          u64,
	last_activity: time.Tick,
	done:          bool,
	failed:        bool,
	fail_reason:   string,
}

@(private = "file")
Captured_Entry :: struct {
	position: int,
	format:   Incoming_Format,
}

@(private = "file")
Pending_Mime :: struct {
	position: int,
	mime:     string,
}

@(private = "file")
Active_Capture :: struct {
	active:          bool,
	seat_name:       u32,
	offer:           Offer,
	sensitive:       bool,
	stage_dir:       string,
	attempt:         int,
	total_bytes:     u64,
	too_large:       bool,
	pipes:           [dynamic]Capture_Pipe,
	pending_retries: [dynamic]Pending_Mime,
	captured:        [dynamic]Captured_Entry,
}

Daemon_State :: struct {
	registry_id:       u32,
	manager_id:        u32,
	seats:             map[u32]Seat,
	device_to_seat:    map[u32]u32,
	offer_to_seat:     map[u32]u32,
	source_to_seat:    map[u32]u32,
	selections:        queue.Queue(Selection_Event),
	capture:           Active_Capture,
	history:           History_Index,
	history_revision:  u64,
	list_json_cache:   []u8,
	list_json_rev:     u64,
	list_json_valid:   bool,
	clients:           [dynamic]Api_Client,
	has_sensitive_exp: bool,
	sensitive_exp_id:  string,
	sensitive_exp_at:  time.Tick,
	send_threads:      [dynamic]^thread.Thread,
	assume_ownership:  bool,
	config:            Config,
}

@(private = "file")
capture_pipe_cleanup :: proc(p: ^Capture_Pipe) {
	if p.pipe_fd >= 0 {
		linux.close(p.pipe_fd)
		p.pipe_fd = -1
	}
	if p.file_fd >= 0 {
		linux.close(p.file_fd)
		p.file_fd = -1
	}
	delete(p.mem_buf)
	p.mem_buf = nil
	delete(p.path)
	p.path = ""
	delete(p.fail_reason)
	p.fail_reason = ""
}

@(private = "file")
active_capture_abort :: proc(conn: ^Wl_Conn, cap: ^Active_Capture) {
	if !cap.active {
		return
	}
	wl_data_control_offer_destroy(conn, cap.offer.id)
	offer_destroy(&cap.offer)
	for &p in cap.pipes {
		capture_pipe_cleanup(&p)
	}
	delete(cap.pipes)
	delete(cap.pending_retries)
	for &c in cap.captured {
		delete(c.format.mime)
		delete(c.format.data)
		delete(c.format.head)
		delete(c.format.path)
	}
	delete(cap.captured)
	if cap.stage_dir != "" {
		_ = os.remove_all(cap.stage_dir)
		delete(cap.stage_dir)
	}
	cap^ = {}
}

daemon_state_destroy :: proc(conn: ^Wl_Conn, state: ^Daemon_State) {
	active_capture_abort(conn, &state.capture)
	for _, &seat in state.seats {
		destroy_seat(conn, state, &seat)
	}
	delete(state.seats)
	delete(state.device_to_seat)
	delete(state.offer_to_seat)
	delete(state.source_to_seat)

	for queue.len(state.selections) > 0 {
		sel := queue.pop_front(&state.selections)
		if sel.kind == .Offer {
			wl_data_control_offer_destroy(conn, sel.offer.id)
			offer_destroy(&sel.offer)
		}
	}
	queue.destroy(&state.selections)

	history_index_destroy(&state.history)
	delete(state.list_json_cache)

	for &c in state.clients {
		api_client_destroy(&c)
	}
	delete(state.clients)

	delete(state.sensitive_exp_id)
	for t in state.send_threads {
		thread.destroy(t)
	}
	delete(state.send_threads)
}

@(private = "file")
reap_finished_send_threads :: proc(state: ^Daemon_State) {
	for i := len(state.send_threads) - 1; i >= 0; i -= 1 {
		if thread.is_done(state.send_threads[i]) {
			thread.destroy(state.send_threads[i])
			ordered_remove(&state.send_threads, i)
		}
	}
}

replay_formats :: proc(
	formats: []Stored_Format,
	allocator := context.allocator,
) -> []Stored_Format {
	out := make([dynamic]Stored_Format, 0, len(formats), allocator)
	for f in formats {
		if f.mime != SDL_SOURCE_ID_MIME {
			append(&out, f)
		}
	}
	return out[:]
}

send_payload_fd :: proc(src_fd: linux.Fd, dst_fd: linux.Fd) -> Err {
	defer linux.close(src_fd)
	defer linux.close(dst_fd)

	buf: [64 * 1024]u8
	offset: i64 = 0
	for {
		n, rerr := linux.pread(src_fd, buf[:], offset)
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			return errf("failed to read clipboard payload: %v", rerr)
		}
		if n == 0 {
			return {}
		}

		written := 0
		for written < n {
			w, werr := linux.write(dst_fd, buf[written:n])
			if werr == .EINTR {
				continue
			}
			if werr != .NONE {
				return errf("failed to write clipboard payload: %v", werr)
			}
			if w == 0 {
				return errs("clipboard receiver closed pipe early")
			}
			written += w
		}
		offset += i64(n)
	}
}

@(private = "file")
Send_Task :: struct {
	src_fd:  linux.Fd,
	dst_fd:  linux.Fd,
	item_id: [12]u8,
	id_len:  int,
}

@(private = "file")
send_worker_proc :: proc(t: ^thread.Thread) {
	task := (^Send_Task)(t.data)
	defer free(task, runtime.default_context().allocator)
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if err := send_payload_fd(task.src_fd, task.dst_fd); !err_is_nil(err) {
		log_warn(
			"failed to serve clipboard payload id=%s error=%s",
			string(task.item_id[:task.id_len]),
			err.msg,
		)
	}
}

@(private = "file")
bind_api_socket :: proc(path: string) -> (fd: linux.Fd, err: Err) {
	addr, aerr := unix_sockaddr_from_path(path)
	if !err_is_nil(aerr) {
		return -1, aerr
	}

	if os.exists(path) {
		probe, perr := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
		if perr == .NONE {
			cerr := linux.connect(probe, &addr)
			linux.close(probe)
			if cerr == .NONE {
				return -1, errs("another rift daemon is already running")
			}
		}
		_ = os.remove(path)
	}

	sock, serr := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .HOPOPT)
	if serr != .NONE {
		return -1, errf("failed to create API socket: %v", serr)
	}
	cleanup := true
	defer if cleanup {
		linux.close(sock)
		_ = os.remove(path)
	}

	if berr := linux.bind(sock, &addr); berr != .NONE {
		return -1, errf("failed to bind API socket %q: %v", path, berr)
	}
	if perr := set_private_file(path); !err_is_nil(perr) {
		return -1, perr
	}
	if lerr := linux.listen(sock, 32); lerr != .NONE {
		return -1, errf("failed to listen on API socket %q: %v", path, lerr)
	}

	cleanup = false
	return sock, {}
}

observe :: proc(
	store: ^Store,
	cfg: Config,
	assume_ownership: bool,
	scratch: ^mem.Dynamic_Arena,
) -> Err {
	store_sweep_staging(store)

	sig_read_fd, sig_write_fd, sig_err := install_signal_handlers()
	if !err_is_nil(sig_err) {
		return sig_err
	}
	defer remove_signal_handlers(sig_read_fd, sig_write_fd)

	conn, wl_err := wl_connect()
	if !err_is_nil(wl_err) {
		return wl_err
	}
	defer wl_conn_destroy(&conn)

	registry_id := wl_display_get_registry(&conn)
	sync_id := wl_display_sync(&conn)
	if ferr := wl_flush(&conn); !err_is_nil(ferr) {
		return ferr
	}

	manager_name: u32
	manager_ver: u32
	pending_seats := make([dynamic]Pending_Seat, context.temp_allocator)

	sync_done := false
	for !sync_done {
		_, rerr := wl_recv(&conn, nonblocking = false)
		if !err_is_nil(rerr) {
			return rerr
		}
		for {
			ev, has_ev, nerr := wl_next_event(&conn)
			if !err_is_nil(nerr) {
				return nerr
			}
			if !has_ev {
				break
			}
			#partial switch e in ev {
			case Wl_Event_Display_Error:
				return errf(
					"Wayland protocol error on object %d (code %d): %s",
					e.object_id,
					e.code,
					e.message,
				)
			case Wl_Event_Callback_Done:
				if e.callback_id == sync_id {
					sync_done = true
				}
			case Wl_Event_Registry_Global:
				if e.interface == "zwlr_data_control_manager_v1" && manager_name == 0 {
					manager_name = e.name
					manager_ver = min(e.version, u32(2))
				} else if e.interface == "wl_seat" {
					append(
						&pending_seats,
						Pending_Seat{name = e.name, version = min(e.version, u32(9))},
					)
				}
			case Wl_Event_Registry_Global_Remove:
				for i := len(pending_seats) - 1; i >= 0; i -= 1 {
					if pending_seats[i].name == e.name {
						ordered_remove(&pending_seats, i)
					}
				}
			}
		}
	}

	if manager_name == 0 {
		return errs("compositor does not expose wlr-data-control")
	}
	manager_id := wl_registry_bind(
		&conn,
		registry_id,
		manager_name,
		"zwlr_data_control_manager_v1",
		manager_ver,
		.Data_Control_Manager,
	)

	history, idx_err := store_load_index(store)
	if !err_is_nil(idx_err) {
		return idx_err
	}

	state := Daemon_State {
		registry_id      = registry_id,
		manager_id       = manager_id,
		seats            = make(map[u32]Seat, 4),
		device_to_seat   = make(map[u32]u32, 4),
		offer_to_seat    = make(map[u32]u32, 16),
		source_to_seat   = make(map[u32]u32, 4),
		history          = history,
		clients          = make([dynamic]Api_Client, 0, 8),
		send_threads     = make([dynamic]^thread.Thread, 0, 8),
		assume_ownership = assume_ownership,
		config           = cfg,
	}
	queue.init(&state.selections, 8)
	defer daemon_state_destroy(&conn, &state)

	for ps in pending_seats {
		bind_seat(&conn, &state, ps.name, ps.version)
	}
	if ferr := wl_flush(&conn); !err_is_nil(ferr) {
		return ferr
	}

	sock_path, sp_err := socket_path()
	if !err_is_nil(sp_err) {
		return sp_err
	}
	defer delete(sock_path)

	api_fd, bind_err := bind_api_socket(sock_path)
	if !err_is_nil(bind_err) {
		return bind_err
	}
	defer {
		linux.close(api_fd)
		_ = os.remove(sock_path)
	}

	mem.dynamic_arena_free_all(scratch)
	log_info("watching the regular clipboard through wlr-data-control")

	poll_fds := make([dynamic]linux.Poll_Fd, 0, 32)
	defer delete(poll_fds)
	pipe_poll_map := make([dynamic]int, 0, 16)
	defer delete(pipe_poll_map)
	io_buf: [64 * 1024]u8

	for {
		mem.dynamic_arena_reset(scratch)
		reap_finished_send_threads(&state)

		now_tick := time.tick_now()

		if state.has_sensitive_exp && time.tick_diff(now_tick, state.sensitive_exp_at) <= 0 {
			expired := state.sensitive_exp_id
			state.sensitive_exp_id = ""
			state.has_sensitive_exp = false
			clear_active_item(&conn, &state, expired)
			delete(expired)
		}

		for &c in state.clients {
			if !c.subscribed &&
			   !c.read_eof &&
			   !c.close_after_write &&
			   !api_client_has_pending_write(&c) &&
			   time.tick_diff(now_tick, c.idle_deadline) <= 0 {
				api_client_queue_error(&c, "API request timed out")
				c.close_after_write = true
			}
		}
		sweep_api_clients(&state)

		if state.capture.active {
			if cerr := advance_capture_state(&conn, &state, store, now_tick); !err_is_nil(cerr) {
				return cerr
			}
		}

		for !state.capture.active && queue.len(state.selections) > 0 {
			sel := queue.pop_front(&state.selections)
			switch sel.kind {
			case .Offer:
				start_capture(&conn, &state, sel.seat_name, sel.offer, now_tick)
				if state.capture.active {
					if cerr := advance_capture_state(&conn, &state, store, now_tick);
					   !err_is_nil(cerr) {
						return cerr
					}
				}
			case .Clear:
				log_info("clipboard cleared seat=%d", sel.seat_name)
			}
		}

		if wl_has_pending_write(&conn) {
			if ferr := wl_flush(&conn, nonblocking = true); !err_is_nil(ferr) {
				return ferr
			}
		}

		clear(&poll_fds)
		clear(&pipe_poll_map)

		wl_events := linux.Fd_Poll_Events{.IN}
		if wl_has_pending_write(&conn) {
			wl_events += {.OUT}
		}
		append(&poll_fds, linux.Poll_Fd{fd = conn.fd, events = wl_events})
		append(&poll_fds, linux.Poll_Fd{fd = api_fd, events = {.IN}})
		append(&poll_fds, linux.Poll_Fd{fd = sig_read_fd, events = {.IN}})

		client_start := len(poll_fds)
		client_count := len(state.clients)
		for &c in state.clients {
			ev: linux.Fd_Poll_Events
			if !c.read_eof && !c.close_after_write {
				ev += {.IN}
			}
			if api_client_has_pending_write(&c) {
				ev += {.OUT}
			}
			append(&poll_fds, linux.Poll_Fd{fd = c.fd, events = ev})
		}

		pipe_start := len(poll_fds)
		if state.capture.active {
			for p, idx in state.capture.pipes {
				if !p.done && p.pipe_fd >= 0 {
					append(&poll_fds, linux.Poll_Fd{fd = p.pipe_fd, events = {.IN}})
					append(&pipe_poll_map, idx)
				}
			}
		}

		timeout_ms := compute_poll_timeout_ms(&state, time.tick_now())

		_, perr := linux.poll(poll_fds[:], timeout_ms)
		if perr == .EINTR {
			continue
		}
		if perr != .NONE {
			return errf("poll failed: %v", perr)
		}

		if .IN in poll_fds[2].revents {
			log_info("clipboard observer stopped")
			return {}
		}

		if client_count > 0 {
			client_now := time.tick_now()
			for i in 0 ..< client_count {
				rev := poll_fds[client_start + i].revents
				if rev == {} {
					continue
				}
				if .OUT in rev {
					api_client_flush_write(&state.clients[i])
				}
				if (.IN in rev || .HUP in rev || .ERR in rev) &&
				   !state.clients[i].dead &&
				   !state.clients[i].read_eof &&
				   !state.clients[i].close_after_write {
					api_client_read_and_handle(i, &conn, &state, store, client_now)
				}
			}
		}

		if .IN in poll_fds[1].revents {
			accept_now := time.tick_now()
			for {
				client_fd, aerr := linux.accept(
					api_fd,
					cast(^linux.Sock_Addr_Un)nil,
					{.CLOEXEC, .NONBLOCK},
				)
				if aerr == .EAGAIN || aerr == .EWOULDBLOCK {
					break
				}
				if aerr == .EINTR {
					continue
				}
				if aerr != .NONE {
					log_warn("failed to accept API client: %v", aerr)
					break
				}
				append(
					&state.clients,
					Api_Client {
						fd = client_fd,
						read_buf = make([dynamic]u8, 0, 128),
						write_buf = make([dynamic]u8, 0, 256),
						idle_deadline = time.tick_add(
							accept_now,
							time.Duration(API_TIMEOUT_SECONDS) * time.Second,
						),
					},
				)
				api_client_read_and_handle(
					len(state.clients) - 1,
					&conn,
					&state,
					store,
					accept_now,
				)
			}
		}
		sweep_api_clients(&state)

		if state.capture.active && len(pipe_poll_map) > 0 {
			cap_now := time.tick_now()
			for j in 0 ..< len(pipe_poll_map) {
				if poll_fds[pipe_start + j].revents == {} {
					continue
				}
				drain_capture_pipe(
					&state.capture,
					pipe_poll_map[j],
					store,
					cfg,
					cap_now,
					io_buf[:],
				)
			}
		}

		if .OUT in poll_fds[0].revents {
			if ferr := wl_flush(&conn, nonblocking = true); !err_is_nil(ferr) {
				return ferr
			}
		}

		if .IN in poll_fds[0].revents ||
		   .HUP in poll_fds[0].revents ||
		   .ERR in poll_fds[0].revents {
			_, rerr := wl_recv(&conn, nonblocking = true)
			if !err_is_nil(rerr) {
				return rerr
			}
			for {
				ev, has_ev, nerr := wl_next_event(&conn)
				if !err_is_nil(nerr) {
					return nerr
				}
				if !has_ev {
					break
				}
				if derr := dispatch_wayland_event(&conn, &state, ev); !err_is_nil(derr) {
					return derr
				}
			}
		}
	}
}

@(private = "file")
compute_poll_timeout_ms :: proc(state: ^Daemon_State, now: time.Tick) -> i32 {
	has_deadline := false
	min_ns: i64 = max(i64)

	consider :: proc(target: time.Tick, now: time.Tick, has_d: ^bool, min_ns: ^i64) {
		rem := max(i64(time.tick_diff(now, target)), i64(0))
		if !has_d^ || rem < min_ns^ {
			has_d^ = true
			min_ns^ = rem
		}
	}

	if state.has_sensitive_exp {
		consider(state.sensitive_exp_at, now, &has_deadline, &min_ns)
	}
	for &c in state.clients {
		if !c.subscribed &&
		   !c.read_eof &&
		   !c.close_after_write &&
		   !api_client_has_pending_write(&c) {
			consider(c.idle_deadline, now, &has_deadline, &min_ns)
		}
	}
	if state.capture.active {
		stream_timeout := time.Duration(state.config.stream_timeout_seconds) * time.Second
		for p in state.capture.pipes {
			if !p.done && p.pipe_fd >= 0 {
				consider(
					time.tick_add(p.last_activity, stream_timeout),
					now,
					&has_deadline,
					&min_ns,
				)
			}
		}
	}

	if !has_deadline {
		return -1
	}
	if min_ns == 0 {
		return 0
	}
	ms := max(min_ns / i64(time.Millisecond), i64(1))
	return i32(min(ms, i64(max(i32))))
}

@(private = "file")
api_client_destroy :: proc(c: ^Api_Client) {
	if c.fd >= 0 {
		linux.close(c.fd)
		c.fd = -1
	}
	delete(c.read_buf)
	delete(c.write_buf)
}

@(private = "file")
api_client_has_pending_write :: #force_inline proc(c: ^Api_Client) -> bool {
	return c.write_offset < len(c.write_buf)
}

@(private = "file")
api_client_should_remove :: #force_inline proc(c: ^Api_Client) -> bool {
	return c.dead || ((c.read_eof || c.close_after_write) && !api_client_has_pending_write(c))
}

@(private = "file")
sweep_api_clients :: proc(state: ^Daemon_State) {
	for i := len(state.clients) - 1; i >= 0; i -= 1 {
		if api_client_should_remove(&state.clients[i]) {
			api_client_destroy(&state.clients[i])
			ordered_remove(&state.clients, i)
		}
	}
}

@(private = "file")
api_client_flush_write :: proc(c: ^Api_Client) {
	if c.dead || c.fd < 0 {
		return
	}
	for c.write_offset < len(c.write_buf) {
		n, serr := linux.send(c.fd, c.write_buf[c.write_offset:], {.NOSIGNAL, .DONTWAIT})
		if serr == .EINTR {
			continue
		}
		if serr == .EAGAIN || serr == .EWOULDBLOCK {
			break
		}
		if serr != .NONE || n == 0 {
			c.dead = true
			return
		}
		c.write_offset += n
	}
	if c.write_offset >= len(c.write_buf) {
		clear(&c.write_buf)
		c.write_offset = 0
	} else if c.write_offset > 4096 {
		rem := len(c.write_buf) - c.write_offset
		copy(c.write_buf[:rem], c.write_buf[c.write_offset:])
		resize(&c.write_buf, rem)
		c.write_offset = 0
	}
}

@(private = "file")
api_client_queue_bytes :: proc(c: ^Api_Client, data: []u8) {
	if c.dead {
		return
	}
	pending := len(c.write_buf) - c.write_offset
	if pending + len(data) > API_MAX_WRITE_BYTES {
		c.dead = true
		return
	}
	append(&c.write_buf, ..data)
	api_client_flush_write(c)
}

@(private = "file")
api_client_queue_json :: proc(c: ^Api_Client, v: any) {
	payload, merr := marshal_ndjson_line(v, context.temp_allocator)
	if !err_is_nil(merr) {
		log_warn("failed to encode API response: %s", merr.msg)
		return
	}
	api_client_queue_bytes(c, payload)
}

@(private = "file")
api_client_queue_error :: proc(c: ^Api_Client, message: string) {
	api_client_queue_json(c, Api_Error_Response{ok = false, error = message})
}

@(private = "file")
start_capture :: proc(
	conn: ^Wl_Conn,
	state: ^Daemon_State,
	seat_name: u32,
	offer: Offer,
	now: time.Tick,
) {
	sensitive := false
	for mime in offer.mime_types {
		if strings.has_suffix(mime, "x-kde-passwordManagerHint") {
			sensitive = true
			break
		}
	}

	cap := Active_Capture {
		active          = true,
		seat_name       = seat_name,
		offer           = offer,
		sensitive       = sensitive,
		pipes           = make([dynamic]Capture_Pipe, 0, len(offer.mime_types)),
		pending_retries = make([dynamic]Pending_Mime, 0, len(offer.mime_types)),
		captured        = make([dynamic]Captured_Entry, 0, len(offer.mime_types)),
	}
	for mime, pos in cap.offer.mime_types {
		append(&cap.pending_retries, Pending_Mime{position = pos, mime = mime})
	}
	state.capture = cap
	begin_capture_round(conn, &state.capture, now)
}

@(private = "file")
begin_capture_round :: proc(conn: ^Wl_Conn, cap: ^Active_Capture, now: time.Tick) {
	for &p in cap.pipes {
		capture_pipe_cleanup(&p)
	}
	clear(&cap.pipes)

	for req in cap.pending_retries {
		if strings.contains_rune(req.mime, 0) {
			append(
				&cap.pipes,
				Capture_Pipe {
					position = req.position,
					mime = req.mime,
					pipe_fd = -1,
					file_fd = -1,
					done = true,
					failed = true,
					fail_reason = strings.clone("clipboard MIME type contains a NUL byte"),
				},
			)
			continue
		}

		pipe_fds: [2]linux.Fd
		if perr := linux.pipe2(&pipe_fds, {.CLOEXEC, .NONBLOCK}); perr != .NONE {
			append(
				&cap.pipes,
				Capture_Pipe {
					position = req.position,
					mime = req.mime,
					pipe_fd = -1,
					file_fd = -1,
					done = true,
					failed = true,
					fail_reason = fmt.aprintf("pipe creation failed: %v", perr),
				},
			)
			continue
		}

		wl_data_control_offer_receive(conn, cap.offer.id, req.mime, pipe_fds[1])

		cp := Capture_Pipe {
			position      = req.position,
			mime          = req.mime,
			pipe_fd       = pipe_fds[0],
			file_fd       = -1,
			last_activity = now,
		}
		sha2.init_256(&cp.hasher)
		append(&cap.pipes, cp)
	}
	clear(&cap.pending_retries)
}

@(private = "file")
ensure_capture_spill_file :: proc(cap: ^Active_Capture, p: ^Capture_Pipe, store: ^Store) -> bool {
	if p.spilled {
		return true
	}
	if cap.stage_dir == "" {
		items_dir, jerr := filepath.join({store.root, "items"}, context.temp_allocator)
		if jerr != nil {
			return false
		}
		tmp, mk_err := os.make_directory_temp(items_dir, ".capture-tmp-*", context.allocator)
		if mk_err != nil {
			return false
		}
		_ = set_private_dir(tmp)
		cap.stage_dir = tmp
	}

	path, perr := filepath.join(
		{cap.stage_dir, fmt.tprintf("payload-%d", p.position)},
		context.allocator,
	)
	if perr != nil {
		return false
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, oerr := linux.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, PRIVATE_FILE_MODE)
	if oerr != .NONE {
		delete(path)
		return false
	}

	offset := 0
	for offset < len(p.mem_buf) {
		w, werr := linux.write(fd, p.mem_buf[offset:])
		if werr == .EINTR {
			continue
		}
		if werr != .NONE {
			linux.close(fd)
			_ = os.remove(path)
			delete(path)
			return false
		}
		offset += w
	}

	p.path = path
	p.file_fd = fd
	p.spilled = true
	return true
}

@(private = "file")
drain_capture_pipe :: proc(
	cap: ^Active_Capture,
	pipe_idx: int,
	store: ^Store,
	cfg: Config,
	now: time.Tick,
	io_buf: []u8,
) {
	p := &cap.pipes[pipe_idx]
	if p.done || p.pipe_fd < 0 {
		return
	}
	max_item_bytes := config_max_item_bytes(cfg)

	for {
		n, rerr := linux.read(p.pipe_fd, io_buf)
		if rerr == .EINTR {
			continue
		}
		if rerr == .EAGAIN || rerr == .EWOULDBLOCK {
			return
		}
		if rerr != .NONE || n == 0 {
			p.done = true
			if rerr != .NONE {
				p.failed = true
				p.fail_reason = fmt.aprintf("read error %v", rerr)
			}
			linux.close(p.pipe_fd)
			p.pipe_fd = -1
			if p.file_fd >= 0 {
				linux.close(p.file_fd)
				p.file_fd = -1
			}
			return
		}

		count := u64(n)
		if count > max_item_bytes || cap.total_bytes > max_item_bytes - count {
			cap.too_large = true
			return
		}
		cap.total_bytes += count
		p.last_activity = now

		chunk := io_buf[:n]
		if !p.spilled && len(p.mem_buf) + n <= CAPTURE_SPILL_THRESHOLD {
			append(&p.mem_buf, ..chunk)
		} else {
			if !p.spilled && !ensure_capture_spill_file(cap, p, store) {
				p.done = true
				p.failed = true
				p.fail_reason = strings.clone("failed to spill large payload to disk")
				linux.close(p.pipe_fd)
				p.pipe_fd = -1
				return
			}
			if len(p.mem_buf) < TEXT_PREVIEW_MAX_BYTES {
				head_take := min(n, TEXT_PREVIEW_MAX_BYTES - len(p.mem_buf))
				append(&p.mem_buf, ..chunk[:head_take])
			}
			written := 0
			for written < n {
				w, werr := linux.write(p.file_fd, chunk[written:])
				if werr == .EINTR {
					continue
				}
				if werr != .NONE {
					p.done = true
					p.failed = true
					p.fail_reason = fmt.aprintf("write error %v", werr)
					linux.close(p.pipe_fd)
					p.pipe_fd = -1
					linux.close(p.file_fd)
					p.file_fd = -1
					return
				}
				written += w
			}
		}

		sha2.update(&p.hasher, chunk)
		p.size += count
	}
}

@(private = "file")
advance_capture_state :: proc(
	conn: ^Wl_Conn,
	state: ^Daemon_State,
	store: ^Store,
	now: time.Tick,
) -> Err {
	cap := &state.capture
	if !cap.active {
		return {}
	}

	if cap.too_large {
		log_warn(
			"failed to capture clipboard offer seat=%d error=clipboard item exceeded the %d-byte limit",
			cap.seat_name,
			config_max_item_bytes(state.config),
		)
		active_capture_abort(conn, cap)
		return {}
	}

	stream_timeout := time.Duration(state.config.stream_timeout_seconds) * time.Second
	active_pipes := 0
	for &p in cap.pipes {
		if p.done {
			continue
		}
		if time.tick_diff(p.last_activity, now) >= stream_timeout {
			p.done = true
			p.failed = true
			p.fail_reason = strings.clone("stalled")
			if p.pipe_fd >= 0 {
				linux.close(p.pipe_fd)
				p.pipe_fd = -1
			}
			if p.file_fd >= 0 {
				linux.close(p.file_fd)
				p.file_fd = -1
			}
			continue
		}
		active_pipes += 1
	}

	if active_pipes > 0 {
		return {}
	}

	superseded := has_pending_selection_for_seat(state, cap.seat_name)
	final_attempt := cap.attempt >= state.config.mime_retries || superseded
	for &p in cap.pipes {
		if p.failed {
			if final_attempt {
				log_warn(
					"could not read advertised clipboard format mime=%s attempts=%d error=%s",
					p.mime,
					cap.attempt + 1,
					p.fail_reason,
				)
			}
			append(&cap.pending_retries, Pending_Mime{position = p.position, mime = p.mime})
			capture_pipe_cleanup(&p)
		} else {
			digest: [HASH_SIZE]u8
			sha2.final(&p.hasher, digest[:])
			fmt_entry: Incoming_Format
			if p.spilled {
				fmt_entry = Incoming_Format {
					mime    = strings.clone(p.mime),
					head    = p.mem_buf[:],
					path    = p.path,
					size    = p.size,
					hash    = digest,
					spilled = true,
				}
			} else {
				fmt_entry = Incoming_Format {
					mime    = strings.clone(p.mime),
					data    = p.mem_buf[:],
					size    = p.size,
					hash    = digest,
					spilled = false,
				}
			}
			p.mem_buf = nil
			p.path = ""
			capture_pipe_cleanup(&p)
			append(&cap.captured, Captured_Entry{position = p.position, format = fmt_entry})
		}
	}
	clear(&cap.pipes)

	if len(cap.pending_retries) > 0 && !final_attempt {
		cap.attempt += 1
		cap.total_bytes = 0
		for c in cap.captured {
			cap.total_bytes += c.format.size
		}
		begin_capture_round(conn, cap, now)
		return {}
	}

	seat_name := cap.seat_name
	advertised_count := len(cap.offer.mime_types)
	complete := len(cap.pending_retries) == 0
	sensitive := cap.sensitive

	for i in 1 ..< len(cap.captured) {
		j := i
		for j > 0 && cap.captured[j - 1].position > cap.captured[j].position {
			cap.captured[j - 1], cap.captured[j] = cap.captured[j], cap.captured[j - 1]
			j -= 1
		}
	}

	formats := make([]Incoming_Format, len(cap.captured), context.temp_allocator)
	for c, i in cap.captured {
		formats[i] = c.format
	}

	if len(formats) == 0 {
		log_warn("clipboard offer had no readable formats seat=%d", seat_name)
		active_capture_abort(conn, cap)
		return {}
	}

	saved, evicted, serr := store_save_into_index(
		store,
		&state.history,
		Incoming_Item{formats = formats, sensitive = sensitive, complete = complete},
	)
	active_capture_abort(conn, cap)
	if !err_is_nil(serr) {
		return serr
	}
	if saved == nil {
		return {}
	}

	publish_history_event(state, .Stored, saved.id, saved^, evicted)
	log_info(
		"stored clipboard item seat=%d id=%s formats=%d advertised_formats=%d complete=%v",
		seat_name,
		saved.id[:min(12, len(saved.id))],
		saved.format_count,
		advertised_count,
		saved.complete,
	)

	if state.assume_ownership &&
	   saved.complete &&
	   !saved.sensitive &&
	   !has_pending_selection_for_seat(state, seat_name) {
		cancel_sensitive_expiration(state)
		if oerr := own_selection(conn, state, store, seat_name, saved); !err_is_nil(oerr) {
			return oerr
		}
	}
	return {}
}

@(private = "file")
has_pending_selection_for_seat :: proc(state: ^Daemon_State, seat_name: u32) -> bool {
	for i in 0 ..< queue.len(state.selections) {
		if queue.get(&state.selections, i).seat_name == seat_name {
			return true
		}
	}
	return false
}

@(private = "file")
bind_seat :: proc(conn: ^Wl_Conn, state: ^Daemon_State, seat_name: u32, seat_version: u32) {
	seat_id := wl_registry_bind(conn, state.registry_id, seat_name, "wl_seat", seat_version, .Seat)
	device_id := wl_data_control_manager_get_device(conn, state.manager_id, seat_id)
	state.seats[seat_name] = Seat {
		name         = seat_name,
		seat_id      = seat_id,
		seat_version = seat_version,
		device_id    = device_id,
		offers       = make(map[u32]Offer, 4),
	}
	state.device_to_seat[device_id] = seat_name
}

@(private = "file")
destroy_seat :: proc(conn: ^Wl_Conn, state: ^Daemon_State, seat: ^Seat) {
	if seat.has_active_source {
		delete_key(&state.source_to_seat, seat.active_source.source_id)
		wl_data_control_source_destroy(conn, seat.active_source.source_id)
		active_source_destroy(&seat.active_source)
		seat.has_active_source = false
	}
	for offer_id, &offer in seat.offers {
		delete_key(&state.offer_to_seat, offer_id)
		wl_data_control_offer_destroy(conn, offer_id)
		offer_destroy(&offer)
	}
	delete(seat.offers)
	delete_key(&state.device_to_seat, seat.device_id)
	wl_data_control_device_destroy(conn, seat.device_id)
	wl_seat_release(conn, seat.seat_id, seat.seat_version)
}

@(private = "file")
dispatch_wayland_event :: proc(conn: ^Wl_Conn, state: ^Daemon_State, ev: Wl_Event) -> Err {
	#partial switch e in ev {
	case Wl_Event_Display_Error:
		return errf(
			"Wayland protocol error on object %d (code %d): %s",
			e.object_id,
			e.code,
			e.message,
		)

	case Wl_Event_Registry_Global:
		if e.interface == "wl_seat" {
			bind_seat(conn, state, e.name, min(e.version, u32(9)))
		}

	case Wl_Event_Registry_Global_Remove:
		if seat, exists := &state.seats[e.name]; exists {
			destroy_seat(conn, state, seat)
			delete_key(&state.seats, e.name)
		}

	case Wl_Event_Data_Offer:
		seat_name, found := state.device_to_seat[e.device_id]
		if !found {
			wl_data_control_offer_destroy(conn, e.offer_id)
			return {}
		}
		if seat, exists := &state.seats[seat_name]; exists {
			seat.offers[e.offer_id] = Offer {
				id         = e.offer_id,
				mime_types = make([dynamic]string, 0, 8),
			}
			state.offer_to_seat[e.offer_id] = seat_name
		}

	case Wl_Event_Offer_Mime:
		if seat_name, found := state.offer_to_seat[e.offer_id]; found {
			if seat, exists := &state.seats[seat_name]; exists {
				if offer, has_offer := &seat.offers[e.offer_id]; has_offer {
					if !slice.contains(offer.mime_types[:], e.mime_type) {
						append(&offer.mime_types, strings.clone(e.mime_type))
					}
				}
			}
		}

	case Wl_Event_Selection:
		seat_name, found := state.device_to_seat[e.device_id]
		if !found {
			return {}
		}
		seat, exists := &state.seats[seat_name]
		if !exists {
			return {}
		}
		if e.offer_id == 0 {
			queue.push_back(
				&state.selections,
				Selection_Event{kind = .Clear, seat_name = seat_name},
			)
			return {}
		}
		offer, has_offer := seat.offers[e.offer_id]
		if !has_offer {
			log_warn("selection referenced unknown offer seat=%d offer=%d", seat_name, e.offer_id)
			return {}
		}
		delete_key(&seat.offers, e.offer_id)
		delete_key(&state.offer_to_seat, e.offer_id)

		if seat.ignore_next_selection {
			seat.ignore_next_selection = false
			wl_data_control_offer_destroy(conn, offer.id)
			offer_destroy(&offer)
			return {}
		}
		queue.push_back(
			&state.selections,
			Selection_Event{kind = .Offer, seat_name = seat_name, offer = offer},
		)

	case Wl_Event_Primary_Selection:
		if e.offer_id == 0 {
			return {}
		}
		if seat_name, found := state.device_to_seat[e.device_id]; found {
			if seat, exists := &state.seats[seat_name]; exists {
				if offer, has_offer := seat.offers[e.offer_id]; has_offer {
					delete_key(&seat.offers, e.offer_id)
					delete_key(&state.offer_to_seat, e.offer_id)
					wl_data_control_offer_destroy(conn, offer.id)
					offer_destroy(&offer)
				}
			}
		}

	case Wl_Event_Device_Finished:
		if seat_name, found := state.device_to_seat[e.device_id]; found {
			if seat, exists := &state.seats[seat_name]; exists {
				destroy_seat(conn, state, seat)
				delete_key(&state.seats, seat_name)
			}
		}

	case Wl_Event_Source_Send:
		seat_name, found := state.source_to_seat[e.source_id]
		if !found {
			linux.close(e.fd)
			return {}
		}
		seat, exists := &state.seats[seat_name]
		if !exists || !seat.has_active_source || seat.active_source.source_id != e.source_id {
			linux.close(e.fd)
			return {}
		}
		src_fd, has_mime := seat.active_source.payloads[e.mime_type]
		if !has_mime {
			log_warn(
				"requested unavailable clipboard format seat=%d mime=%s",
				seat_name,
				e.mime_type,
			)
			linux.close(e.fd)
			return {}
		}
		dup_fd, dup_err := linux.fcntl(src_fd, linux.F_DUPFD_CLOEXEC, linux.Fd(0))
		if dup_err != .NONE {
			log_warn(
				"failed to clone clipboard payload seat=%d mime=%s error=%v",
				seat_name,
				e.mime_type,
				dup_err,
			)
			linux.close(e.fd)
			return {}
		}

		task := new(Send_Task, runtime.default_context().allocator)
		task.src_fd = linux.Fd(dup_fd)
		task.dst_fd = e.fd
		id_len := min(12, len(seat.active_source.item_id))
		copy(task.item_id[:id_len], transmute([]u8)seat.active_source.item_id[:id_len])
		task.id_len = id_len

		t := thread.create(send_worker_proc)
		if t == nil {
			linux.close(task.src_fd)
			linux.close(task.dst_fd)
			free(task, runtime.default_context().allocator)
			log_warn("failed to spawn clipboard sender thread")
			return {}
		}
		t.data = task
		thread.start(t)
		append(&state.send_threads, t)

	case Wl_Event_Source_Cancelled:
		if seat_name, found := state.source_to_seat[e.source_id]; found {
			delete_key(&state.source_to_seat, e.source_id)
			if seat, exists := &state.seats[seat_name]; exists {
				if seat.has_active_source && seat.active_source.source_id == e.source_id {
					wl_data_control_source_destroy(conn, seat.active_source.source_id)
					active_source_destroy(&seat.active_source)
					seat.has_active_source = false
				}
			}
		}
	}
	return {}
}

@(private = "file")
own_selection :: proc(
	conn: ^Wl_Conn,
	state: ^Daemon_State,
	store: ^Store,
	seat_name: u32,
	item: ^History_Item,
) -> Err {
	replayed := replay_formats(item.formats, context.temp_allocator)
	payloads := make(map[string]linux.Fd, len(replayed))
	unique_fds := make([dynamic]linux.Fd, 0, len(replayed))
	opened_by_file := make(map[string]linux.Fd, len(replayed), context.temp_allocator)
	cleanup_payloads := true
	defer if cleanup_payloads {
		for k in payloads {
			delete(k)
		}
		delete(payloads)
		for fd in unique_fds {
			linux.close(fd)
		}
		delete(unique_fds)
	}

	for format in replayed {
		if strings.contains_rune(format.mime, 0) {
			return errs("clipboard MIME type contains a NUL byte")
		}
		fd, already_open := opened_by_file[format.payload]
		if !already_open {
			p, jerr := filepath.join(
				{store.root, "items", item.id, format.payload},
				context.temp_allocator,
			)
			if jerr != nil {
				return errf("failed to build payload path: %v", jerr)
			}
			cpath := strings.clone_to_cstring(p, context.temp_allocator)
			oerr: linux.Errno
			fd, oerr = linux.open(cpath, {.CLOEXEC})
			if oerr != .NONE {
				return errf("failed to open payload %q: %v", p, oerr)
			}
			opened_by_file[format.payload] = fd
			append(&unique_fds, fd)
		}
		payloads[strings.clone(format.mime)] = fd
	}

	seat, exists := &state.seats[seat_name]
	if !exists {
		return {}
	}

	source_id := wl_data_control_manager_create_source(conn, state.manager_id)
	for format in replayed {
		wl_data_control_source_offer(conn, source_id, format.mime)
	}

	if seat.has_active_source {
		delete_key(&state.source_to_seat, seat.active_source.source_id)
		wl_data_control_source_destroy(conn, seat.active_source.source_id)
		active_source_destroy(&seat.active_source)
	}

	seat.active_source = Active_Source {
		source_id  = source_id,
		item_id    = strings.clone(item.id),
		unique_fds = unique_fds,
		payloads   = payloads,
	}
	seat.has_active_source = true
	cleanup_payloads = false

	state.source_to_seat[source_id] = seat_name
	seat.ignore_next_selection = true
	wl_data_control_device_set_selection(conn, seat.device_id, source_id)

	log_info(
		"assumed clipboard ownership seat=%d id=%s",
		seat_name,
		item.id[:min(12, len(item.id))],
	)
	return {}
}

@(private = "file")
cancel_sensitive_expiration :: proc(state: ^Daemon_State) {
	delete(state.sensitive_exp_id)
	state.sensitive_exp_id = ""
	state.has_sensitive_exp = false
}

@(private = "file")
clear_active_item :: proc(conn: ^Wl_Conn, state: ^Daemon_State, item_id: string) {
	for _, &seat in state.seats {
		if seat.has_active_source && seat.active_source.item_id == item_id {
			wl_data_control_device_set_selection(conn, seat.device_id, 0)
			log_info("expired sensitive clipboard item id=%s", item_id[:min(12, len(item_id))])
		}
	}
}

api_client_read_and_handle :: proc(
	client_idx: int,
	conn: ^Wl_Conn,
	state: ^Daemon_State,
	store: ^Store,
	now: time.Tick,
) {
	tmp: [4096]u8
	for {
		c := &state.clients[client_idx]
		if c.dead || c.read_eof || c.close_after_write {
			return
		}
		n, rerr := linux.read(c.fd, tmp[:])
		if rerr == .EINTR {
			continue
		}
		if rerr == .EAGAIN || rerr == .EWOULDBLOCK {
			return
		}
		if rerr != .NONE {
			c.dead = true
			return
		}
		if n == 0 {
			if len(c.read_buf) > 0 {
				line := strings.clone(string(c.read_buf[:]), context.temp_allocator)
				clear(&c.read_buf)
				handle_api_line(client_idx, line, conn, state, store)
			}
			state.clients[client_idx].read_eof = true
			return
		}

		start := 0
		for i in 0 ..< n {
			if tmp[i] != '\n' {
				continue
			}
			c = &state.clients[client_idx]
			line: string
			if len(c.read_buf) == 0 {
				line = string(tmp[start:i])
			} else {
				if len(c.read_buf) + (i - start) > API_MAX_REQUEST_BYTES {
					clear(&c.read_buf)
					api_client_queue_error(c, "API request exceeded maximum length")
					c.close_after_write = true
					return
				}
				append(&c.read_buf, ..tmp[start:i])
				line = strings.clone(string(c.read_buf[:]), context.temp_allocator)
				clear(&c.read_buf)
			}
			c.idle_deadline = time.tick_add(now, time.Duration(API_TIMEOUT_SECONDS) * time.Second)
			handle_api_line(client_idx, line, conn, state, store)
			start = i + 1
			if state.clients[client_idx].dead || state.clients[client_idx].close_after_write {
				return
			}
		}

		if start < n {
			c = &state.clients[client_idx]
			rem := n - start
			if len(c.read_buf) + rem > API_MAX_REQUEST_BYTES {
				clear(&c.read_buf)
				api_client_queue_error(c, "API request exceeded maximum length")
				c.close_after_write = true
				return
			}
			append(&c.read_buf, ..tmp[start:n])
		}
	}
}

@(private = "file")
handle_api_line :: proc(
	client_idx: int,
	line: string,
	conn: ^Wl_Conn,
	state: ^Daemon_State,
	store: ^Store,
) {
	c := &state.clients[client_idx]
	if len(strings.trim_space(line)) == 0 {
		api_client_queue_error(c, "empty API request")
		return
	}

	req: Api_Request
	uerr := json.unmarshal(
		transmute([]u8)line,
		&req,
		spec = .JSON,
		allocator = context.temp_allocator,
		flags = {.Skip_Validation},
	)
	if uerr != nil {
		api_client_queue_error(c, fmt.tprintf("invalid API request: %v", uerr))
		return
	}

	switch req.command {
	case "subscribe":
		c.subscribed = true
		sub_data := Api_Subscribe_Data {
			revision = state.history_revision,
		}
		if want_snap, has_snap := req.snapshot.?; has_snap && want_snap {
			sub_data.items = state.history.items[:]
		}
		api_client_queue_json(c, Api_Ok_Response(Api_Subscribe_Data){ok = true, data = sub_data})

	case "list":
		queue_cached_list(c, state)

	case "show":
		pos, ferr := index_find_by_prefix(state.history.items[:], req.id)
		if !err_is_nil(ferr) {
			api_client_queue_error(c, ferr.msg)
			return
		}
		api_client_queue_json(
			c,
			Api_Ok_Response(History_Item){ok = true, data = state.history.items[pos]},
		)

	case "use":
		item, aerr := store_activate_in_index(store, &state.history, req.id)
		if !err_is_nil(aerr) {
			api_client_queue_error(c, aerr.msg)
			return
		}
		cancel_sensitive_expiration(state)
		if len(state.seats) == 0 {
			api_client_queue_error(c, "no Wayland seats are available")
			return
		}
		seat_names := make([dynamic]u32, 0, len(state.seats), context.temp_allocator)
		for sn in state.seats {
			append(&seat_names, sn)
		}
		for sn in seat_names {
			if oerr := own_selection(conn, state, store, sn, item); !err_is_nil(oerr) {
				api_client_queue_error(c, oerr.msg)
				return
			}
		}
		if item.sensitive {
			state.sensitive_exp_id = strings.clone(item.id)
			state.sensitive_exp_at = time.tick_add(
				time.tick_now(),
				time.Duration(state.config.sensitive_timeout_seconds) * time.Second,
			)
			state.has_sensitive_exp = true
		}
		api_client_queue_json(c, Api_Ok_Response(History_Item){ok = true, data = item^})
		publish_history_event(state, .Activated, item.id, item^, nil)

	case "delete":
		deleted_id, derr := store_delete_in_index(store, &state.history, req.id)
		if !err_is_nil(derr) {
			api_client_queue_error(c, derr.msg)
			return
		}
		api_client_queue_json(c, Api_Ok_Empty{ok = true})
		publish_history_event(state, .Deleted, deleted_id, nil, nil)

	case "clear":
		if cerr := store_clear_in_index(store, &state.history); !err_is_nil(cerr) {
			api_client_queue_error(c, cerr.msg)
			return
		}
		api_client_queue_json(c, Api_Ok_Empty{ok = true})
		publish_history_event(state, .Cleared, nil, nil, nil)

	case "status":
		status_data := Api_Status_Data {
			stored_items     = len(state.history.items),
			stored_bytes     = index_stored_bytes(state.history.items[:]),
			assume_ownership = state.assume_ownership,
			config           = state.config,
			seats            = len(state.seats),
		}
		api_client_queue_json(c, Api_Ok_Response(Api_Status_Data){ok = true, data = status_data})

	case:
		api_client_queue_error(c, fmt.tprintf("unknown API command %q", req.command))
	}
}

@(private = "file")
queue_cached_list :: proc(c: ^Api_Client, state: ^Daemon_State) {
	if !state.list_json_valid || state.list_json_rev != state.history_revision {
		delete(state.list_json_cache)
		state.list_json_cache = nil
		encoded, merr := marshal_ndjson_line(
			Api_Ok_Response([]History_Item){ok = true, data = state.history.items[:]},
			allocator = context.allocator,
		)
		if !err_is_nil(merr) {
			api_client_queue_error(c, merr.msg)
			return
		}
		state.list_json_cache = encoded
		state.list_json_rev = state.history_revision
		state.list_json_valid = true
	}
	api_client_queue_bytes(c, state.list_json_cache)
}

publish_history_event :: proc(
	state: ^Daemon_State,
	action: History_Action,
	id: Maybe(string),
	item: Maybe(History_Item),
	evicted: []string,
) {
	state.history_revision += 1
	has_sub := false
	for &c in state.clients {
		if c.subscribed && !c.dead {
			has_sub = true
			break
		}
	}
	if !has_sub {
		return
	}
	ev := Api_History_Event {
		event    = "history_changed",
		revision = state.history_revision,
		action   = history_action_str(action),
		id       = id,
		item     = item,
		evicted  = evicted,
	}
	bytes, merr := marshal_ndjson_line(ev, context.temp_allocator)
	if !err_is_nil(merr) {
		log_warn("failed to encode history event: %s", merr.msg)
		return
	}
	for &c in state.clients {
		if c.subscribed && !c.dead {
			api_client_queue_bytes(&c, bytes)
		}
	}
}

log_info :: proc(format: string, args: ..any) {
	fmt.eprintf("INFO ")
	fmt.eprintfln(format, ..args)
}

log_warn :: proc(format: string, args: ..any) {
	fmt.eprintf("WARN ")
	fmt.eprintfln(format, ..args)
}

log_error :: proc(format: string, args: ..any) {
	fmt.eprintf("ERROR ")
	fmt.eprintfln(format, ..args)
}
