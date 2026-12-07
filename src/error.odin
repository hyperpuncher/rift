package rift

import "core:fmt"
import "core:strings"

// All error messages returned by rift procedures are allocated using context.temp_allocator
// unless documented otherwise, keeping error paths clean and leak-free.
Err :: struct {
	msg: string,
}

err_none :: proc() -> Err {
	return {}
}

err_is_nil :: #force_inline proc(e: Err) -> bool {
	return len(e.msg) == 0
}

errf :: proc(format: string, args: ..any) -> Err {
	return {msg = fmt.tprintf(format, ..args)}
}

errs :: proc(msg: string) -> Err {
	return {msg = msg}
}

err_clone :: proc(e: Err, allocator := context.allocator) -> string {
	return strings.clone(e.msg, allocator)
}
