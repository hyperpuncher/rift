package rift

import "base:runtime"
import "core:container/queue"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_config_creates_and_loads_default :: proc(t: ^testing.T) {
	tmp, mk_err := os.make_directory_temp("", "rift-test-cfg-*", context.allocator)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}

	path, _ := filepath.join({tmp, "rift", "config.json"}, context.allocator)
	defer delete(path)

	created, err1 := config_load_or_create_at(path)
	testing.expect(t, err_is_nil(err1))
	testing.expect_value(t, created, config_default())

	loaded, err2 := config_load_or_create_at(path)
	testing.expect(t, err_is_nil(err2))
	testing.expect_value(t, loaded, created)
}

@(test)
test_config_rejects_unknown_and_invalid_values :: proc(t: ^testing.T) {
	tmp, mk_err := os.make_directory_temp("", "rift-test-cfg-bad-*", context.allocator)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}

	path, _ := filepath.join({tmp, "config.json"}, context.allocator)
	defer delete(path)

	_ = os.write_entire_file(path, transmute([]u8)string("{\"unknown\": 1}\n"))
	_, err1 := config_load_or_create_at(path)
	testing.expect(t, !err_is_nil(err1))

	_ = os.write_entire_file(path, transmute([]u8)string("{\"max_items\": 0}\n"))
	_, err2 := config_load_or_create_at(path)
	testing.expect(t, !err_is_nil(err2))
}

@(test)
test_api_serializes_subscription_protocol :: proc(t: ^testing.T) {
	l1, err1 := marshal_ndjson_line(Api_Request{command = "subscribe"}, context.allocator)
	defer delete(l1)
	testing.expect(t, err_is_nil(err1))
	testing.expect_value(t, string(l1), "{\"command\":\"subscribe\"}\n")

	l1b, err1b := marshal_ndjson_line(
		Api_Request{command = "subscribe", snapshot = true},
		context.allocator,
	)
	defer delete(l1b)
	testing.expect(t, err_is_nil(err1b))
	testing.expect_value(t, string(l1b), "{\"command\":\"subscribe\",\"snapshot\":true}\n")

	l2, err2 := marshal_ndjson_line(
		Api_History_Event {
			event = "history_changed",
			revision = 3,
			action = history_action_str(.Deleted),
			id = "item-id",
		},
		context.allocator,
	)
	defer delete(l2)
	testing.expect(t, err_is_nil(err2))
	testing.expect_value(
		t,
		string(l2),
		"{\"event\":\"history_changed\",\"revision\":3,\"action\":\"deleted\",\"id\":\"item-id\"}\n",
	)

	l3, err3 := marshal_ndjson_line(
		Api_History_Event {
			event = "history_changed",
			revision = 4,
			action = history_action_str(.Cleared),
		},
		context.allocator,
	)
	defer delete(l3)
	testing.expect(t, err_is_nil(err3))
	testing.expect_value(
		t,
		string(l3),
		"{\"event\":\"history_changed\",\"revision\":4,\"action\":\"cleared\"}\n",
	)
}

@(private = "file")
mem_format :: proc(mime: string, data: []u8) -> Incoming_Format {
	return {mime = mime, data = data, size = u64(len(data)), hash = sha256_bytes(data)}
}

@(test)
test_storage_binary_index_roundtrip_and_dedup :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-store-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_open(state_path)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	hello := transmute([]u8)string("hello")
	fmts := [2]Incoming_Format {
		mem_format("text/plain", hello),
		mem_format("text/plain;charset=utf-8", hello),
	}
	saved, eerr := store_save_item(&store, Incoming_Item{formats = fmts[:], complete = true})
	defer history_item_destroy(saved)
	testing.expect(t, err_is_nil(eerr))

	testing.expect_value(t, len(saved.formats), 2)
	testing.expect_value(t, saved.formats[0].payload, saved.formats[1].payload)
	testing.expect_value(t, saved.stored_bytes, u64(5))
	testing.expect_value(t, saved.format_count, 2)
	preview, has_preview := saved.text_preview.?
	testing.expect(t, has_preview)
	testing.expect_value(t, preview, "hello")

	// Verify 24-byte header fast path.
	hdr, herr := store_read_header(&store)
	testing.expect(t, err_is_nil(herr))
	testing.expect_value(t, hdr.item_count, 1)
	testing.expect_value(t, hdr.total_stored_bytes, u64(5))

	testing.expect(t, !saved.text_truncated)

	// Verify zero-copy view load + JSON emission.
	view, verr := store_load_view(&store)
	defer index_view_destroy(&view)
	testing.expect(t, err_is_nil(verr))
	testing.expect_value(t, len(view.items), 1)
	testing.expect_value(t, view.items[0].id, saved.id)
	testing.expect(t, !view.items[0].text_truncated)

	encoded, merr := marshal_ndjson_line(view.items, context.allocator)
	defer delete(encoded)
	testing.expect(t, err_is_nil(merr))
	testing.expect(t, strings.contains(string(encoded), "\"text_preview\":\"hello\""))

	// Sensitive entry masks text_preview.
	secret := transmute([]u8)string("secret")
	sec_fmts := [1]Incoming_Format{mem_format("text/plain", secret)}
	sec_saved, serr2 := store_save_item(
		&store,
		Incoming_Item{formats = sec_fmts[:], sensitive = true, complete = true},
	)
	defer history_item_destroy(sec_saved)
	testing.expect(t, err_is_nil(serr2))
	_, sec_has_preview := sec_saved.text_preview.?
	testing.expect(t, !sec_has_preview)
}

@(test)
test_storage_in_memory_index_crud_and_retention :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-crud-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_with_limits(
		state_path,
		Limits{max_items = 2, max_item_bytes = 5, max_history_bytes = 1024},
	)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	idx, lerr := store_load_index(&store)
	defer history_index_destroy(&idx)
	testing.expect(t, err_is_nil(lerr))

	// Over combined limit rejected
	too_big := [2]Incoming_Format {
		mem_format("one", transmute([]u8)string("123")),
		mem_format("two", transmute([]u8)string("456")),
	}
	_, _, berr := store_save_into_index(
		&store,
		&idx,
		Incoming_Item{formats = too_big[:], complete = true},
	)
	testing.expect(t, !err_is_nil(berr))

	f1 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("one"))}
	f2 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("two"))}
	f3 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("three"))}

	p1, ev1, e1 := store_save_into_index(
		&store,
		&idx,
		Incoming_Item{formats = f1[:], complete = true},
	)
	testing.expect(t, err_is_nil(e1))
	testing.expect_value(t, len(ev1), 0)
	id1 := strings.clone(p1.id)
	defer delete(id1)

	p2, ev2, e2 := store_save_into_index(
		&store,
		&idx,
		Incoming_Item{formats = f2[:], complete = true},
	)
	testing.expect(t, err_is_nil(e2))
	testing.expect_value(t, len(ev2), 0)
	id2 := strings.clone(p2.id)
	defer delete(id2)

	// Activate id1 moves it to front
	act, aerr := store_activate_in_index(&store, &idx, id1[:12])
	testing.expect(t, err_is_nil(aerr))
	testing.expect_value(t, act.id, id1)
	testing.expect_value(t, idx.items[0].id, id1)

	// Third item evicts oldest (id2)
	p3, ev3, e3 := store_save_into_index(
		&store,
		&idx,
		Incoming_Item{formats = f3[:], complete = true},
	)
	testing.expect(t, err_is_nil(e3))
	testing.expect_value(t, len(ev3), 1)
	testing.expect_value(t, ev3[0], id2)
	id3 := strings.clone(p3.id)
	defer delete(id3)
	testing.expect_value(t, len(idx.items), 2)
	testing.expect_value(t, idx.items[0].id, id3)
	testing.expect_value(t, idx.items[1].id, id1)

	// Delete id3 and clear
	_, derr := store_delete_in_index(&store, &idx, id3[:12])
	testing.expect(t, err_is_nil(derr))
	testing.expect_value(t, len(idx.items), 1)

	cerr := store_clear_in_index(&store, &idx)
	testing.expect(t, err_is_nil(cerr))
	testing.expect_value(t, len(idx.items), 0)
}

@(test)
test_image_dimensions_and_file_metadata :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-meta-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_open(state_path)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	png_header := [33]u8 {
		0x89,
		'P',
		'N',
		'G',
		0x0d,
		0x0a,
		0x1a,
		0x0a,
		0,
		0,
		0,
		13,
		'I',
		'H',
		'D',
		'R',
		0,
		0,
		0,
		2,
		0,
		0,
		0,
		3,
		8,
		6,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
	}
	fmts := [1]Incoming_Format{mem_format("image/png", png_header[:])}
	saved, eerr := store_save_item(&store, Incoming_Item{formats = fmts[:], complete = true})
	defer history_item_destroy(saved)
	testing.expect(t, err_is_nil(eerr))

	img, has_img := saved.image.?
	testing.expect(t, has_img)
	testing.expect_value(t, img.mime, "image/png")
	testing.expect(t, strings.has_suffix(img.path, "payload-0.png"))
	testing.expect(t, os.exists(img.path))
	testing.expect_value(t, img.width, 2)
	testing.expect_value(t, img.height, 3)
	testing.expect_value(t, img.size, u64(len(png_header)))

	// Verify image metadata (including path) survives binary index.bin roundtrip!
	view, verr := store_load_view(&store)
	defer index_view_destroy(&view)
	testing.expect(t, err_is_nil(verr))
	vimg, has_vimg := view.items[0].image.?
	testing.expect(t, has_vimg)
	testing.expect_value(t, vimg.path, img.path)
	testing.expect_value(t, vimg.width, 2)
	testing.expect_value(t, vimg.height, 3)

	// Sensitive image item masks image metadata.
	sec_img, sec_err := store_save_item(
		&store,
		Incoming_Item{formats = fmts[:], sensitive = true, complete = true},
	)
	defer history_item_destroy(sec_img)
	testing.expect(t, err_is_nil(sec_err))
	_, sec_has_img := sec_img.image.?
	testing.expect(t, !sec_has_img)

	// File metadata from URI preview
	audio_path, _ := filepath.join({tmp, "sample audio.ogg"}, context.allocator)
	defer delete(audio_path)
	_ = os.write_entire_file(audio_path, transmute([]u8)string("audio bytes"))
	encoded_uri, _ := strings.replace_all(audio_path, " ", "%20", context.temp_allocator)
	preview := strings.concatenate({"copy\nfile://", encoded_uri, "\n"}, context.temp_allocator)

	file_maybe := clipboard_file(preview)
	file, has_file := file_maybe.?
	testing.expect(t, has_file)
	defer clipboard_file_destroy(file)
	testing.expect_value(t, file.name, "sample audio.ogg")
	testing.expect_value(t, file.extension, "ogg")
	testing.expect_value(t, file.mime, "audio/ogg")
	testing.expect_value(t, file.category, "audio")
	testing.expect_value(t, file.size, u64(11))
	testing.expect(t, !file.directory)
}

@(test)
test_replay_excludes_sdl_source_id :: proc(t: ^testing.T) {
	mimes := [?]string {
		"text/uri-list",
		"x-special/gnome-copied-files",
		"application/x-sdl3-source-id",
		"application/x-kde-cutselection",
		"text/plain;charset=utf-8",
	}
	formats := make([]Stored_Format, len(mimes))
	defer delete(formats)
	for m, i in mimes {
		formats[i] = Stored_Format {
			mime    = m,
			payload = "payload-0",
			size    = 1,
		}
	}
	replayed := replay_formats(formats)
	defer delete(replayed)
	testing.expect_value(t, len(replayed), 4)
	testing.expect_value(t, replayed[0].mime, "text/uri-list")
	testing.expect_value(t, replayed[1].mime, "x-special/gnome-copied-files")
	testing.expect_value(t, replayed[2].mime, "application/x-kde-cutselection")
	testing.expect_value(t, replayed[3].mime, "text/plain;charset=utf-8")
}

@(test)
test_send_payload_concurrent_shared_fd :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-send-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	payload_path, _ := filepath.join({tmp, "payload"}, context.allocator)
	defer delete(payload_path)
	expected := "grouped payload"
	_ = os.write_entire_file(payload_path, transmute([]u8)expected)

	cpath := strings.clone_to_cstring(payload_path, context.temp_allocator)
	src_fd, oerr := linux.open(cpath, {.CLOEXEC})
	testing.expect_value(t, oerr, linux.Errno.NONE)
	defer linux.close(src_fd)

	serve_once :: proc(base_fd: linux.Fd) -> string {
		pipe_fds: [2]linux.Fd
		_ = linux.pipe2(&pipe_fds, {.CLOEXEC})
		dup_fd, _ := linux.fcntl(base_fd, linux.F_DUPFD_CLOEXEC, linux.Fd(0))

		Pair :: struct {
			src: linux.Fd,
			dst: linux.Fd,
		}
		p := new(Pair, runtime.default_context().allocator)
		p^ = {
			src = linux.Fd(dup_fd),
			dst = pipe_fds[1],
		}
		th := thread.create(proc(th: ^thread.Thread) {
			context = runtime.default_context()
			defer free_all(context.temp_allocator)
			pair := (^Pair)(th.data)
			defer free(pair, runtime.default_context().allocator)
			_ = send_payload_fd(pair.src, pair.dst)
		})
		th.data = p
		thread.start(th)

		out := make([dynamic]u8)
		buf: [128]u8
		for {
			n, rerr := linux.read(pipe_fds[0], buf[:])
			if rerr == .EINTR {
				continue
			}
			if n <= 0 {
				break
			}
			append(&out, ..buf[:n])
		}
		linux.close(pipe_fds[0])
		thread.destroy(th)
		return string(out[:])
	}

	first := serve_once(src_fd)
	defer delete(first)
	second := serve_once(src_fd)
	defer delete(second)
	testing.expect_value(t, first, expected)
	testing.expect_value(t, second, expected)
}

@(test)
test_wayland_wire_roundtrip_and_fd_passing :: proc(t: ^testing.T) {
	sp: [2]posix.FD
	testing.expect_value(t, posix.socketpair(.UNIX, .STREAM, nil, &sp), posix.result.OK)
	client_conn := wl_conn_init_fd(linux.Fd(sp[0]))
	defer wl_conn_destroy(&client_conn)
	server_fd := linux.Fd(sp[1])
	defer linux.close(server_fd)

	reg_id := wl_display_get_registry(&client_conn)
	sync_id := wl_display_sync(&client_conn)
	testing.expect_value(t, reg_id, u32(2))
	testing.expect_value(t, sync_id, u32(3))

	offer_id := WL_SERVER_ID_START
	client_conn.objects[offer_id] = .Data_Control_Offer
	pipe_fds: [2]linux.Fd
	testing.expect_value(t, linux.pipe2(&pipe_fds, {.CLOEXEC}), linux.Errno.NONE)
	defer linux.close(pipe_fds[0])
	wl_data_control_offer_receive(&client_conn, offer_id, "text/plain", pipe_fds[1])

	ferr := wl_flush(&client_conn)
	testing.expect(t, err_is_nil(ferr))

	server_conn := wl_conn_init_fd(server_fd)
	defer {
		server_conn.fd = -1
		wl_conn_destroy(&server_conn)
	}
	got, rerr := wl_recv(&server_conn, nonblocking = false)
	testing.expect(t, err_is_nil(rerr) && got)
	testing.expect_value(t, queue.len(server_conn.in_fds), 1)

	msg := "hello via scm_rights"
	_, werr := linux.write(queue.front(&server_conn.in_fds), transmute([]u8)msg)
	testing.expect_value(t, werr, linux.Errno.NONE)
	buf: [64]u8
	n, perr := linux.read(pipe_fds[0], buf[:])
	testing.expect_value(t, perr, linux.Errno.NONE)
	testing.expect_value(t, string(buf[:n]), msg)
}

@(test)
test_wayland_wire_batches_more_than_28_fds :: proc(t: ^testing.T) {
	COUNT :: 40
	sp: [2]posix.FD
	testing.expect_value(t, posix.socketpair(.UNIX, .STREAM, nil, &sp), posix.result.OK)
	client_conn := wl_conn_init_fd(linux.Fd(sp[0]))
	defer wl_conn_destroy(&client_conn)
	server_conn := wl_conn_init_fd(linux.Fd(sp[1]))
	defer wl_conn_destroy(&server_conn)

	offer_id := WL_SERVER_ID_START
	client_conn.objects[offer_id] = .Data_Control_Offer

	read_fds: [COUNT]linux.Fd
	for i in 0 ..< COUNT {
		pipe_fds: [2]linux.Fd
		testing.expect_value(t, linux.pipe2(&pipe_fds, {.CLOEXEC}), linux.Errno.NONE)
		read_fds[i] = pipe_fds[0]
		mime := fmt.tprintf("application/x-test-%02d", i)
		wl_data_control_offer_receive(&client_conn, offer_id, mime, pipe_fds[1])
	}
	defer for fd in read_fds {
		linux.close(fd)
	}

	ferr := wl_flush(&client_conn)
	testing.expect(t, err_is_nil(ferr))
	testing.expect(t, !wl_has_pending_write(&client_conn))

	for queue.len(server_conn.in_fds) < COUNT {
		got, rerr := wl_recv(&server_conn, nonblocking = false)
		testing.expect(t, err_is_nil(rerr) && got)
	}
	testing.expect_value(t, queue.len(server_conn.in_fds), COUNT)

	for i in 0 ..< COUNT {
		wfd := queue.pop_front(&server_conn.in_fds)
		msg := fmt.tprintf("msg-%02d", i)
		_, werr := linux.write(wfd, transmute([]u8)msg)
		testing.expect_value(t, werr, linux.Errno.NONE)
		linux.close(wfd)

		buf: [16]u8
		n, rerr := linux.read(read_fds[i], buf[:])
		testing.expect_value(t, rerr, linux.Errno.NONE)
		testing.expect_value(t, string(buf[:n]), msg)
	}
}

@(test)
test_spilled_text_preview_reads_full_prefix_when_head_is_short :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-spill-preview-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_open(state_path)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	payload_path, _ := filepath.join({tmp, "large.txt"}, context.allocator)
	defer delete(payload_path)
	body := make([]u8, 6000)
	defer delete(body)
	for i in 0 ..< len(body) {
		body[i] = 'a' + u8(i % 26)
	}
	_ = os.write_entire_file(payload_path, body)

	f := Incoming_Format {
		mime    = "text/plain",
		head    = body[:16],
		path    = payload_path,
		size    = u64(len(body)),
		hash    = sha256_bytes(body),
		spilled = true,
	}
	fmts := [1]Incoming_Format{f}
	saved, eerr := store_save_item(&store, Incoming_Item{formats = fmts[:], complete = true})
	defer history_item_destroy(saved)
	testing.expect(t, err_is_nil(eerr))

	preview, has_preview := saved.text_preview.?
	testing.expect(t, has_preview)
	testing.expect(t, saved.text_truncated)
	testing.expect_value(t, len(preview), TEXT_PREVIEW_MAX_BYTES)
	testing.expect_value(t, preview, string(body[:TEXT_PREVIEW_MAX_BYTES]))
}

@(test)
test_corrupt_index_rejects_huge_item_count :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-corrupt-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_open(state_path)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	bad: [INDEX_HEADER_SIZE]u8
	magic := INDEX_MAGIC
	copy(bad[0:4], magic[:])
	endian.put_u32(bad[4:8], .Little, INDEX_BIN_VERSION)
	endian.put_u32(bad[8:12], .Little, 0x7fffffff)

	idx_path, _ := store_index_path(&store, context.allocator)
	defer delete(idx_path)
	_ = os.write_entire_file(idx_path, bad[:])

	_, verr := store_load_view(&store)
	testing.expect(t, !err_is_nil(verr))
}

@(test)
test_api_stale_socket_reports_unavailable :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-stale-sock-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	sock_path, _ := filepath.join({tmp, "rift.sock"}, context.allocator)
	defer delete(sock_path)

	addr, aerr := unix_sockaddr_from_path(sock_path)
	testing.expect(t, err_is_nil(aerr))
	sock, serr := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
	testing.expect_value(t, serr, linux.Errno.NONE)
	testing.expect_value(t, linux.bind(sock, &addr), linux.Errno.NONE)
	linux.close(sock)

	_, unavail, rerr := api_request_at(sock_path, Api_Request{command = "status"})
	testing.expect(t, unavail)
	testing.expect(t, !err_is_nil(rerr))
}

@(test)
test_persistent_socket_subscribe_snapshot_and_deltas :: proc(t: ^testing.T) {
	tmp, _ := os.make_directory_temp("", "rift-test-persist-*", context.allocator)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	state_path, _ := filepath.join({tmp, "state"}, context.allocator)
	defer delete(state_path)

	store, serr := store_with_limits(
		state_path,
		Limits{max_items = 2, max_item_bytes = 1024, max_history_bytes = 4096},
	)
	defer store_destroy(&store)
	testing.expect(t, err_is_nil(serr))

	history, lerr := store_load_index(&store)
	testing.expect(t, err_is_nil(lerr))

	f0 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("initial"))}
	p0, _, e0 := store_save_into_index(
		&store,
		&history,
		Incoming_Item{formats = f0[:], complete = true},
	)
	testing.expect(t, err_is_nil(e0))
	id0 := strings.clone(p0.id)
	defer delete(id0)

	sp: [2]posix.FD
	testing.expect_value(t, posix.socketpair(.UNIX, .STREAM, nil, &sp), posix.result.OK)
	server_fd := linux.Fd(sp[0])
	client_fd := linux.Fd(sp[1])
	defer linux.close(client_fd)
	flags, _ := linux.fcntl(server_fd, linux.F_GETFL)
	_ = linux.fcntl(server_fd, linux.F_SETFL, flags + {.NONBLOCK})

	conn := wl_conn_init_fd(-1)
	defer wl_conn_destroy(&conn)
	state := Daemon_State {
		history          = history,
		clients          = make([dynamic]Api_Client, 0, 2),
		assume_ownership = true,
		config           = config_default(),
	}
	queue.init(&state.selections, 2)
	defer daemon_state_destroy(&conn, &state)

	append(
		&state.clients,
		Api_Client {
			fd = server_fd,
			read_buf = make([dynamic]u8, 0, 128),
			write_buf = make([dynamic]u8, 0, 256),
		},
	)

	// 1. Send subscribe with snapshot=true + status pipelined on the same persistent socket.
	reqs := "{\"command\":\"subscribe\",\"snapshot\":true}\n{\"command\":\"status\"}\n"
	testing.expect(t, err_is_nil(fd_write_all(client_fd, transmute([]u8)reqs)))
	api_client_read_and_handle(0, &conn, &state, &store, time.tick_now())
	testing.expect(t, state.clients[0].subscribed)

	reader := Fd_Line_Reader {
		fd = client_fd,
	}
	sub_line, eof1, rerr1 := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(sub_line)
	testing.expect(t, err_is_nil(rerr1) && !eof1)
	sub_resp, perr1 := api_parse_response(sub_line, context.allocator)
	defer api_response_destroy(&sub_resp)
	testing.expect(t, err_is_nil(perr1) && sub_resp.ok)
	sub_obj := sub_resp.data.(json.Object)
	sub_items := sub_obj["items"].(json.Array)
	testing.expect_value(t, len(sub_items), 1)

	status_line, eof2, rerr2 := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(status_line)
	testing.expect(t, err_is_nil(rerr2) && !eof2)
	status_resp, perr2 := api_parse_response(status_line, context.allocator)
	defer api_response_destroy(&status_resp)
	testing.expect(t, err_is_nil(perr2) && status_resp.ok)

	// 2. Store two more items: second store evicts id0 and pushes item + evicted to subscriber.
	f1 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("second"))}
	p1, ev1, e1 := store_save_into_index(
		&store,
		&state.history,
		Incoming_Item{formats = f1[:], complete = true},
	)
	testing.expect(t, err_is_nil(e1))
	publish_history_event(&state, .Stored, p1.id, p1^, ev1)

	f2 := [1]Incoming_Format{mem_format("text/plain", transmute([]u8)string("third"))}
	p2, ev2, e2 := store_save_into_index(
		&store,
		&state.history,
		Incoming_Item{formats = f2[:], complete = true},
	)
	testing.expect(t, err_is_nil(e2))
	publish_history_event(&state, .Stored, p2.id, p2^, ev2)

	ev_line1, _, _ := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(ev_line1)
	testing.expect(t, strings.contains(ev_line1, "\"action\":\"stored\""))
	testing.expect(t, strings.contains(ev_line1, "\"text_preview\":\"second\""))

	ev_line2, _, _ := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(ev_line2)
	testing.expect(t, strings.contains(ev_line2, "\"text_preview\":\"third\""))
	testing.expect(t, strings.contains(ev_line2, fmt.tprintf("\"evicted\":[\"%s\"]", id0)))

	// 3. Send delete command over the SAME subscribed socket -> gets ok response + deleted event.
	del_req, _ := marshal_ndjson_line(
		Api_Request{command = "delete", id = p2.id[:12]},
		context.allocator,
	)
	defer delete(del_req)
	testing.expect(t, err_is_nil(fd_write_all(client_fd, del_req)))
	api_client_read_and_handle(0, &conn, &state, &store, time.tick_now())

	del_resp_line, _, _ := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(del_resp_line)
	testing.expect_value(t, del_resp_line, "{\"ok\":true}")

	del_ev_line, _, _ := fd_line_reader_next(&reader, 1024 * 1024, context.allocator)
	defer delete(del_ev_line)
	testing.expect(t, strings.contains(del_ev_line, "\"action\":\"deleted\""))
}
