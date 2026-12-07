package rift

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strings"

MIB :: u64(1024 * 1024)
DEFAULT_MAX_ITEMS :: 300
DEFAULT_MAX_ITEM_MIB :: u64(256)
DEFAULT_MAX_HISTORY_MIB :: u64(2048)
DEFAULT_STREAM_TIMEOUT_SECONDS :: u64(3)
DEFAULT_MIME_RETRIES :: 1
DEFAULT_SENSITIVE_TIMEOUT_SECONDS :: u64(10 * 60)
MAX_MIME_RETRIES :: 10
API_TIMEOUT_SECONDS :: 3

Config :: struct {
	max_items:                 int,
	max_item_mib:              u64,
	max_history_mib:           u64,
	stream_timeout_seconds:    u64,
	mime_retries:              int,
	sensitive_timeout_seconds: u64,
}

config_default :: proc() -> Config {
	return {
		max_items = DEFAULT_MAX_ITEMS,
		max_item_mib = DEFAULT_MAX_ITEM_MIB,
		max_history_mib = DEFAULT_MAX_HISTORY_MIB,
		stream_timeout_seconds = DEFAULT_STREAM_TIMEOUT_SECONDS,
		mime_retries = DEFAULT_MIME_RETRIES,
		sensitive_timeout_seconds = DEFAULT_SENSITIVE_TIMEOUT_SECONDS,
	}
}

config_max_item_bytes :: #force_inline proc(c: Config) -> u64 {
	return c.max_item_mib * MIB
}

config_max_history_bytes :: #force_inline proc(c: Config) -> u64 {
	return c.max_history_mib * MIB
}

config_validate :: proc(c: Config) -> Err {
	if c.max_items <= 0 {
		return errs("invalid configuration: max_items must be greater than zero")
	}
	if c.max_item_mib == 0 {
		return errs("invalid configuration: max_item_mib must be greater than zero")
	}
	if c.max_history_mib == 0 {
		return errs("invalid configuration: max_history_mib must be greater than zero")
	}
	if c.max_item_mib > c.max_history_mib {
		return errs("invalid configuration: max_item_mib cannot exceed max_history_mib")
	}
	if c.max_item_mib > max(u64) / MIB || c.max_history_mib > max(u64) / MIB {
		return errs("invalid configuration: configured byte limit is too large")
	}
	if c.stream_timeout_seconds == 0 {
		return errs("invalid configuration: stream_timeout_seconds must be greater than zero")
	}
	if c.mime_retries < 0 || c.mime_retries > MAX_MIME_RETRIES {
		return errs("invalid configuration: mime_retries cannot exceed 10")
	}
	if c.sensitive_timeout_seconds == 0 {
		return errs("invalid configuration: sensitive_timeout_seconds must be greater than zero")
	}
	return {}
}

config_load_or_create :: proc(
	allocator := context.allocator,
) -> (
	cfg: Config,
	path: string,
	err: Err,
) {
	path, err = config_path(allocator)
	if !err_is_nil(err) {
		return
	}
	cfg, err = config_load_or_create_at(path)
	if !err_is_nil(err) {
		delete(path, allocator)
		path = ""
	}
	return
}

config_load_or_create_at :: proc(path: string) -> (cfg: Config, err: Err) {
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err == nil {
		cfg = config_default()
		uerr := json.unmarshal(
			data,
			&cfg,
			spec = .JSON,
			allocator = context.temp_allocator,
			flags = {.Skip_Validation, .Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
		)
		if uerr != nil {
			return {}, errf("invalid configuration JSON in %q: %v", path, uerr)
		}
		if verr := config_validate(cfg); !err_is_nil(verr) {
			return {}, verr
		}
		return cfg, {}
	}

	if read_err != .Not_Exist {
		return {}, errf("failed to read configuration %q: %v", path, read_err)
	}

	cfg = config_default()
	if verr := config_validate(cfg); !err_is_nil(verr) {
		return {}, verr
	}
	if werr := config_write_default(path, cfg); !err_is_nil(werr) {
		return {}, werr
	}
	return cfg, {}
}

@(private = "file")
config_write_default :: proc(path: string, cfg: Config) -> Err {
	parent := filepath.dir(path)
	if parent == "" || (parent == "." && !strings.contains_rune(path, '/')) {
		return errs("configuration path has no parent directory")
	}
	if mk_err := os.make_directory_all(parent); mk_err != nil && mk_err != .Exist {
		return errf("failed to create configuration directory %q: %v", parent, mk_err)
	}
	if perr := set_private_dir(parent); !err_is_nil(perr) {
		return perr
	}
	b := strings.builder_make(0, 256, context.temp_allocator)
	if jerr := json.marshal_to_builder(
		&b,
		cfg,
		opt = {spec = .JSON, pretty = true, use_spaces = true, spaces = 2},
	); jerr != nil {
		return errf("failed to encode default configuration: %v", jerr)
	}
	strings.write_byte(&b, '\n')
	return atomic_write_private_file(path, b.buf[:])
}

config_path :: proc(allocator := context.allocator) -> (path: string, err: Err) {
	dir, derr := os.user_config_dir(context.temp_allocator)
	if derr != nil || dir == "" {
		return "", errs("neither XDG_CONFIG_HOME nor HOME is set")
	}
	joined, jerr := filepath.join({dir, "rift", "config.json"}, allocator)
	if jerr != nil {
		return "", errf("failed to build config path: %v", jerr)
	}
	return joined, {}
}

socket_path :: proc(allocator := context.allocator) -> (path: string, err: Err) {
	runtime_dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	if runtime_dir == "" {
		return "", errs("XDG_RUNTIME_DIR is not set")
	}
	joined, jerr := filepath.join({runtime_dir, "rift.sock"}, allocator)
	if jerr != nil {
		return "", errf("failed to build socket path: %v", jerr)
	}
	return joined, {}
}

state_dir :: proc(allocator := context.allocator) -> (path: string, err: Err) {
	dir, derr := os.user_state_dir(context.temp_allocator)
	if derr != nil || dir == "" {
		return "", errs("neither XDG_STATE_HOME nor HOME is set")
	}
	joined, jerr := filepath.join({dir, "rift"}, allocator)
	if jerr != nil {
		return "", errf("failed to build state directory path: %v", jerr)
	}
	return joined, {}
}
