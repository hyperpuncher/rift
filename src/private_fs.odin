package rift

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"

PRIVATE_DIR_MODE :: linux.Mode{.IRUSR, .IWUSR, .IXUSR} // 0o700
PRIVATE_FILE_MODE :: linux.Mode{.IRUSR, .IWUSR} // 0o600

set_private_dir :: proc(path: string) -> Err {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if errno := linux.chmod(cpath, PRIVATE_DIR_MODE); errno != .NONE {
		return errf("failed to set permissions on directory %q: %v", path, errno)
	}
	return {}
}

set_private_file :: proc(path: string) -> Err {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if errno := linux.chmod(cpath, PRIVATE_FILE_MODE); errno != .NONE {
		return errf("failed to set permissions on file %q: %v", path, errno)
	}
	return {}
}

atomic_write_private_file :: proc(path: string, data: []u8, sync := true) -> Err {
	parent := filepath.dir(path)
	if parent == "" || (parent == "." && !strings.contains_rune(path, '/')) {
		return errf("path %q has no parent directory", path)
	}

	tmp_file, create_err := os.create_temp_file(parent, ".tmp-*")
	if create_err != nil {
		return errf("failed to create temporary file in %q: %v", parent, create_err)
	}
	tmp_path := strings.clone(os.name(tmp_file), context.temp_allocator)
	cleanup := true
	defer if cleanup {
		_ = os.remove(tmp_path)
	}

	{
		defer os.close(tmp_file)
		if _, werr := os.write(tmp_file, data); werr != nil {
			return errf("failed to write temporary file %q: %v", tmp_path, werr)
		}
		if sync {
			if serr := linux.fdatasync(linux.Fd(os.fd(tmp_file))); serr != .NONE {
				return errf("failed to sync temporary file %q: %v", tmp_path, serr)
			}
		}
	}

	if err := set_private_file(tmp_path); !err_is_nil(err) {
		return err
	}
	if rerr := os.rename(tmp_path, path); rerr != nil {
		return errf("failed to replace %q: %v", path, rerr)
	}
	cleanup = false
	return {}
}

write_private_file :: proc(path: string, data: []u8) -> Err {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, oerr := linux.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, PRIVATE_FILE_MODE)
	if oerr != .NONE {
		return errf("failed to create file %q: %v", path, oerr)
	}
	defer linux.close(fd)

	offset := 0
	for offset < len(data) {
		n, werr := linux.write(fd, data[offset:])
		if werr == .EINTR {
			continue
		}
		if werr != .NONE {
			return errf("failed to write %q: %v", path, werr)
		}
		offset += n
	}
	return set_private_file(path)
}

stage_or_copy_payload :: proc(
	src_path, dst_path: string,
	expected_size: u64,
	allow_rename: bool,
) -> Err {
	if allow_rename {
		if fi, serr := os.stat(src_path, context.temp_allocator); serr == nil {
			defer os.file_info_delete(fi, context.temp_allocator)
			if u64(max(fi.size, 0)) != expected_size {
				return errf(
					"captured payload changed size from %d to %d bytes",
					expected_size,
					fi.size,
				)
			}
			if os.rename(src_path, dst_path) == nil {
				return set_private_file(dst_path)
			}
		}
	}

	src, src_err := os.open(src_path)
	if src_err != nil {
		return errf("failed to open payload %q: %v", src_path, src_err)
	}
	defer os.close(src)

	cpath := strings.clone_to_cstring(dst_path, context.temp_allocator)
	dst_fd, dst_err := linux.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, PRIVATE_FILE_MODE)
	if dst_err != .NONE {
		return errf("failed to create payload %q: %v", dst_path, dst_err)
	}
	defer linux.close(dst_fd)

	copied: u64
	buf: [64 * 1024]u8
	for {
		n, rerr := os.read(src, buf[:])
		if n > 0 {
			written := 0
			for written < n {
				w, werr := linux.write(dst_fd, buf[written:n])
				if werr == .EINTR {
					continue
				}
				if werr != .NONE {
					_ = os.remove(dst_path)
					return errf("failed to write payload %q: %v", dst_path, werr)
				}
				written += w
			}
			copied += u64(n)
		}
		if rerr == .EOF {
			break
		}
		if rerr != nil {
			_ = os.remove(dst_path)
			return errf("failed to read payload %q: %v", src_path, rerr)
		}
	}
	if copied != expected_size {
		_ = os.remove(dst_path)
		return errf("captured payload changed size from %d to %d bytes", expected_size, copied)
	}
	return set_private_file(dst_path)
}
