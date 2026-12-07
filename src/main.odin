package rift

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"

RIFT_VERSION :: #config(RIFT_VERSION, "0.3.0")

main :: proc() {
	// Replace Odin's default 4 MiB temp ring buffer with a compact 64 KiB arena before any work,
	// keeping CLI startup allocations minimal and daemon idle RSS under 4 MB.
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, block_size = 64 * 1024)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)

	if err := run_cli(os.args[1:], &scratch); !err_is_nil(err) {
		log_error("%s", err.msg)
		os.exit(1)
	}
}

print_usage :: proc() {
	fmt.print(
		`Multi-format Wayland clipboard manager

Usage: rift <COMMAND>

Commands:
  daemon  Run the clipboard daemon
  list    List history items from newest to oldest
  show    Show a history item
  read    Write one MIME payload to standard output
  use     Make a history item the current clipboard selection
  delete  Remove an item from history
  clear   Remove all history items
  watch   Stream history change events as newline-delimited JSON
  status  Show daemon and storage settings

Options:
  -h, --help     Print help
  -V, --version  Print version
`,
	)
}

run_cli :: proc(args: []string, scratch: ^mem.Dynamic_Arena) -> Err {
	if len(args) == 0 {
		print_usage()
		return errs("missing command")
	}

	cmd := args[0]
	rest := args[1:]

	switch cmd {
	case "-h", "--help", "help":
		print_usage()
		return {}
	case "-V", "--version":
		fmt.printfln("rift %s", RIFT_VERSION)
		return {}
	}

	for arg in rest {
		if arg == "-h" || arg == "--help" {
			print_usage()
			return {}
		}
	}

	settings, cfg_path, cfg_err := config_load_or_create()
	if !err_is_nil(cfg_err) {
		return cfg_err
	}
	defer delete(cfg_path)

	sdir, sdir_err := state_dir()
	if !err_is_nil(sdir_err) {
		return sdir_err
	}
	defer delete(sdir)

	store, store_err := store_with_limits(sdir, limits_from_config(settings))
	if !err_is_nil(store_err) {
		return store_err
	}
	defer store_destroy(&store)

	switch cmd {
	case "daemon":
		observe_only := false
		for arg in rest {
			if arg == "--observe-only" {
				observe_only = true
			} else {
				return errf("unknown option for daemon: %q", arg)
			}
		}
		return observe(&store, settings, !observe_only, scratch)

	case "list":
		as_json := false
		for arg in rest {
			if arg == "--json" {
				as_json = true
			} else {
				return errf("unknown option for list: %q", arg)
			}
		}
		return cmd_list(&store, as_json)

	case "show":
		if len(rest) != 1 {
			return errs("usage: rift show <id>")
		}
		return cmd_show(&store, rest[0])

	case "read":
		id := ""
		mime := ""
		has_mime := false
		for i := 0; i < len(rest); {
			arg := rest[i]
			if arg == "--mime" {
				if i + 1 >= len(rest) {
					return errs("--mime requires a value")
				}
				mime = rest[i + 1]
				has_mime = true
				i += 2
			} else if strings.has_prefix(arg, "--mime=") {
				mime = strings.trim_prefix(arg, "--mime=")
				has_mime = true
				i += 1
			} else if id == "" {
				id = arg
				i += 1
			} else {
				return errf("unexpected argument for read: %q", arg)
			}
		}
		if id == "" || !has_mime {
			return errs("usage: rift read <id> --mime <type>")
		}
		return cmd_read(&store, id, mime)

	case "use":
		if len(rest) != 1 {
			return errs("usage: rift use <id>")
		}
		resp, derr := daemon_request(Api_Request{command = "use", id = rest[0]})
		if !err_is_nil(derr) {
			return derr
		}
		api_response_destroy(&resp)
		return {}

	case "delete":
		if len(rest) != 1 {
			return errs("usage: rift delete <id>")
		}
		resp, contacted, derr := daemon_try_request(Api_Request{command = "delete", id = rest[0]})
		if contacted {
			if !err_is_nil(derr) {
				return derr
			}
			api_response_destroy(&resp)
			return {}
		}
		_, derr = store_delete(&store, rest[0])
		return derr

	case "clear":
		if len(rest) != 0 {
			return errs("usage: rift clear")
		}
		resp, contacted, derr := daemon_try_request(Api_Request{command = "clear"})
		if contacted {
			if !err_is_nil(derr) {
				return derr
			}
			api_response_destroy(&resp)
			return {}
		}
		return store_clear(&store)

	case "watch":
		if len(rest) != 0 {
			return errs("usage: rift watch")
		}
		return cmd_watch(scratch)

	case "status":
		if len(rest) != 0 {
			return errs("usage: rift status")
		}
		return cmd_status(&store, settings, cfg_path, sdir)

	case:
		return errf("unknown command %q (run 'rift --help' for usage)", cmd)
	}
}

@(private = "file")
write_stdout_line :: proc(line: string) -> Err {
	b := strings.builder_make(0, len(line) + 1, context.temp_allocator)
	strings.write_string(&b, line)
	strings.write_byte(&b, '\n')
	if _, werr := os.write(os.stdout, b.buf[:]); werr != nil {
		return errf("failed to write to stdout: %v", werr)
	}
	return {}
}

@(private = "file")
cmd_list :: proc(store: ^Store, as_json: bool) -> Err {
	if as_json {
		// Warm daemon zero-reparse passthrough.
		if raw, _, rerr := api_request(Api_Request{command = "list"}, context.temp_allocator);
		   err_is_nil(rerr) {
			PREFIX :: "{\"ok\":true,\"data\":"
			if strings.has_prefix(raw, PREFIX) && strings.has_suffix(raw, "}") {
				return write_stdout_line(raw[len(PREFIX):len(raw) - 1])
			}
		}

		view, verr := store_load_view(store, context.temp_allocator)
		if !err_is_nil(verr) {
			return verr
		}
		encoded, merr := marshal_ndjson_line(view.items, context.temp_allocator)
		if !err_is_nil(merr) {
			return merr
		}
		_, _ = os.write(os.stdout, encoded)
		return {}
	}

	view, verr := store_load_view(store, context.temp_allocator)
	if !err_is_nil(verr) {
		return verr
	}
	b := strings.builder_make(0, len(view.items) * 48, context.temp_allocator)
	for item in view.items {
		short_id := item.id[:min(12, len(item.id))]
		incomplete := "" if item.complete else "\tincomplete"
		sensitive := "\tsensitive" if item.sensitive else ""
		fmt.sbprintfln(
			&b,
			"%s\t%d formats\t%d bytes%s%s",
			short_id,
			item.format_count,
			item.stored_bytes,
			incomplete,
			sensitive,
		)
	}
	_, _ = os.write(os.stdout, b.buf[:])
	return {}
}

@(private = "file")
cmd_show :: proc(store: ^Store, prefix: string) -> Err {
	view, verr := store_load_view(store, context.temp_allocator)
	if !err_is_nil(verr) {
		return verr
	}
	pos, ferr := index_find_by_prefix(view.items, prefix)
	if !err_is_nil(ferr) {
		return ferr
	}
	b := strings.builder_make(0, 512, context.temp_allocator)
	if jerr := json.marshal_to_builder(
		&b,
		view.items[pos],
		opt = {spec = .JSON, pretty = true, use_spaces = true, spaces = 2},
	); jerr != nil {
		return errf("failed to encode item JSON: %v", jerr)
	}
	strings.write_byte(&b, '\n')
	_, _ = os.write(os.stdout, b.buf[:])
	return {}
}

@(private = "file")
cmd_read :: proc(store: ^Store, prefix: string, mime: string) -> Err {
	view, verr := store_load_view(store, context.temp_allocator)
	if !err_is_nil(verr) {
		return verr
	}
	pos, ferr := index_find_by_prefix(view.items, prefix)
	if !err_is_nil(ferr) {
		return ferr
	}
	item := view.items[pos]
	payload_name := ""
	for f in item.formats {
		if f.mime == mime {
			payload_name = f.payload
			break
		}
	}
	if payload_name == "" {
		return errf("MIME format %q was not found", mime)
	}

	payload_path, jerr := filepath.join(
		{store.root, "items", item.id, payload_name},
		context.temp_allocator,
	)
	if jerr != nil {
		return errf("failed to build payload path: %v", jerr)
	}
	f, oerr := os.open(payload_path)
	if oerr != nil {
		return errf("failed to open payload %q: %v", payload_path, oerr)
	}
	defer os.close(f)

	buf: [128 * 1024]u8
	for {
		n, read_err := os.read(f, buf[:])
		if n > 0 {
			if _, werr := os.write(os.stdout, buf[:n]); werr != nil {
				return errf("failed to write payload to stdout: %v", werr)
			}
		}
		if read_err == .EOF {
			break
		}
		if read_err != nil {
			return errf("failed to read payload: %v", read_err)
		}
	}
	return {}
}

@(private = "file")
cmd_watch :: proc(scratch: ^mem.Dynamic_Arena) -> Err {
	reader, serr := api_subscribe()
	if !err_is_nil(serr) {
		return serr
	}
	defer linux.close(reader.fd)

	for {
		mem.dynamic_arena_reset(scratch)
		line, eof, rerr := fd_line_reader_next(&reader, 16 * 1024 * 1024, context.temp_allocator)
		if !err_is_nil(rerr) {
			return rerr
		}
		if eof {
			return {}
		}
		if werr := write_stdout_line(line); !err_is_nil(werr) {
			return werr
		}
	}
}

@(private = "file")
cmd_status :: proc(store: ^Store, settings: Config, cfg_path: string, sdir: string) -> Err {
	effective := settings
	running := false
	assume_ownership: Maybe(bool)
	stored_items := 0
	stored_bytes: u64 = 0

	if resp, contacted, derr := daemon_try_request(Api_Request{command = "status"});
	   contacted && err_is_nil(derr) {
		defer api_response_destroy(&resp)
		running = true
		if obj, is_obj := resp.data.(json.Object); is_obj {
			if v, ok := obj["stored_items"].(json.Integer); ok {
				stored_items = int(v)
			}
			if v, ok := obj["stored_bytes"].(json.Integer); ok && v >= 0 {
				stored_bytes = u64(v)
			}
			if ao_bool, ok := obj["assume_ownership"].(json.Boolean); ok {
				assume_ownership = ao_bool
			}
			if cfg_val, has_cfg := obj["config"].(json.Object); has_cfg {
				if v, ok := cfg_val["max_items"].(json.Integer); ok {
					effective.max_items = int(v)
				}
				if v, ok := cfg_val["max_item_mib"].(json.Integer); ok && v >= 0 {
					effective.max_item_mib = u64(v)
				}
				if v, ok := cfg_val["max_history_mib"].(json.Integer); ok && v >= 0 {
					effective.max_history_mib = u64(v)
				}
				if v, ok := cfg_val["stream_timeout_seconds"].(json.Integer); ok && v >= 0 {
					effective.stream_timeout_seconds = u64(v)
				}
				if v, ok := cfg_val["mime_retries"].(json.Integer); ok {
					effective.mime_retries = int(v)
				}
				if v, ok := cfg_val["sensitive_timeout_seconds"].(json.Integer); ok && v >= 0 {
					effective.sensitive_timeout_seconds = u64(v)
				}
			}
		}
	}

	if !running {
		hdr, herr := store_read_header(store)
		if !err_is_nil(herr) {
			return herr
		}
		stored_items = hdr.item_count
		stored_bytes = hdr.total_stored_bytes
	}

	Cli_Status :: struct {
		config_file:                          string,
		state_directory:                      string,
		stored_items:                         int,
		stored_bytes:                         u64,
		maximum_items:                        int,
		maximum_item_bytes:                   u64,
		maximum_history_bytes:                u64,
		mime_inactivity_timeout_seconds:      u64,
		mime_retries:                         int,
		sensitive_activation_timeout_seconds: u64,
		daemon_running:                       bool,
		assume_ownership:                     Maybe(bool),
	}
	status_out := Cli_Status {
		config_file                          = cfg_path,
		state_directory                      = sdir,
		stored_items                         = stored_items,
		stored_bytes                         = stored_bytes,
		maximum_items                        = effective.max_items,
		maximum_item_bytes                   = config_max_item_bytes(effective),
		maximum_history_bytes                = config_max_history_bytes(effective),
		mime_inactivity_timeout_seconds      = effective.stream_timeout_seconds,
		mime_retries                         = effective.mime_retries,
		sensitive_activation_timeout_seconds = effective.sensitive_timeout_seconds,
		daemon_running                       = running,
		assume_ownership                     = assume_ownership,
	}
	b := strings.builder_make(0, 512, context.temp_allocator)
	if jerr := json.marshal_to_builder(
		&b,
		status_out,
		opt = {spec = .JSON, pretty = true, use_spaces = true, spaces = 2},
	); jerr != nil {
		return errf("failed to encode status JSON: %v", jerr)
	}
	strings.write_byte(&b, '\n')
	_, _ = os.write(os.stdout, b.buf[:])
	return {}
}

@(private = "file")
daemon_try_request :: proc(
	req: Api_Request,
	allocator := context.allocator,
) -> (
	resp: Api_Response_Raw,
	contacted: bool,
	err: Err,
) {
	raw, unavail, rerr := api_request(req, context.temp_allocator)
	if unavail {
		return {}, false, {}
	}
	if !err_is_nil(rerr) {
		return {}, true, rerr
	}
	resp, err = api_parse_response(raw, allocator)
	if !err_is_nil(err) {
		return {}, true, err
	}
	if !resp.ok {
		msg := "daemon request failed"
		if e, has_e := resp.error.?; has_e {
			msg = strings.clone(e, context.temp_allocator)
		}
		api_response_destroy(&resp, allocator)
		return {}, true, errs(msg)
	}
	return resp, true, {}
}

@(private = "file")
daemon_request :: proc(
	req: Api_Request,
	allocator := context.allocator,
) -> (
	resp: Api_Response_Raw,
	err: Err,
) {
	raw, _, rerr := api_request(req, context.temp_allocator)
	if !err_is_nil(rerr) {
		return {}, rerr
	}
	resp, err = api_parse_response(raw, allocator)
	if !err_is_nil(err) {
		return {}, err
	}
	if !resp.ok {
		msg := "daemon request failed"
		if e, has_e := resp.error.?; has_e {
			msg = strings.clone(e, context.temp_allocator)
		}
		api_response_destroy(&resp, allocator)
		return {}, errs(msg)
	}
	return resp, {}
}
