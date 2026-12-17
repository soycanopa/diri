package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../sysport/posix"

// The built-in phone tunnel. Diri runs the bundled `tailcat` helper as a userspace WireGuard
// endpoint; the existing loopback HTTP gateway stays where it is and the helper forwards its
// tailcat port 7380 to it. No Tailscale app or account is involved. A saved server key keeps the
// address stable across restarts so paired phones reconnect on their own.
//
// The helper's stdout is one JSON line (`{"listenAddr":"tc..."}`), stderr is drained as
// diagnostics only, and neither the address nor the key file is ever logged.

PHONE_TAILCAT_PORT :: 7380

@(private = "file")
g_phone_tc: struct {
	thread: ^thread.Thread,
	mu:     sync.Mutex,
	addr:   string, // heap
}

@(private = "file")
phone_tailcat_key_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/tailcat-server.private.json", phone_auth_dir(), allocator = allocator)
}

phone_tailcat_bin :: proc(allocator := context.temp_allocator) -> string {
	if v, ok := os.lookup_env("DIRI_TAILCAT_BIN", context.temp_allocator); ok && len(v) > 0 && os.exists(v) {
		return strings.clone(v, allocator)
	}
	exe := daemon_self_exe(context.temp_allocator)
	if i := strings.last_index_byte(exe, '/'); i > 0 {
		next := fmt.tprintf("%s/tailcat", exe[:i])
		if os.exists(next) do return strings.clone(next, allocator)
	}
	for rel in ([3]string{"build/tailcat", "diri-odin/build/tailcat", "../build/tailcat"}) {
		if os.exists(rel) do return strings.clone(rel, allocator)
	}
	return ""
}

phone_tailcat_address :: proc(allocator := context.temp_allocator) -> (string, bool) {
	sync.mutex_lock(&g_phone_tc.mu)
	defer sync.mutex_unlock(&g_phone_tc.mu)
	if len(g_phone_tc.addr) == 0 do return "", false
	return strings.clone(g_phone_tc.addr, allocator), true
}

phone_tailcat_set_addr :: proc(a: string) {
	sync.mutex_lock(&g_phone_tc.mu)
	delete(g_phone_tc.addr)
	g_phone_tc.addr = len(a) > 0 ? strings.clone(a) : ""
	sync.mutex_unlock(&g_phone_tc.mu)
}

@(private = "file")
phone_tailcat_sleep_stop :: proc(ms: int) {
	for _ in 0 ..< max(1, ms / 100) {
		if sync.atomic_load(&g_phone.stopping) do return
		diri_sleep_ms(100)
	}
}

@(private = "file")
phone_tailcat_key_ok :: proc() -> bool {
	path := phone_tailcat_key_path(context.temp_allocator)
	fi, err := os.lstat(path, context.temp_allocator)
	return err == nil && fi.type == .Regular
}

@(private = "file")
phone_tailcat_genkey :: proc(bin: string) -> bool {
	dir := phone_auth_dir()
	if !os.exists(dir) {
		_ = os.make_directory_all(dir)
		_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
	}
	key := phone_tailcat_key_path(context.temp_allocator)
	argv := []string{bin, "genkey", fmt.tprintf("--key=%s", key), "--fixed-region"}
	_, code, ok := phone_run(argv, dir, 1 << 20, 15_000, &g_phone.stopping)
	return ok && code == 0 && phone_tailcat_key_ok()
}

@(private = "file")
phone_tailcat_parse_addr :: proc(line: string) -> (string, bool) {
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return "", false
	root, is_o := v.(json.Object)
	if !is_o do return "", false
	addr := json_obj_str(root, "listenAddr", "")
	if !strings.has_prefix(addr, "tc") || len(addr) > 2048 do return "", false
	return addr, true
}

@(private = "file")
phone_tailcat_watch :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	defer {
		free_all(context.temp_allocator)
		phone_tailcat_set_addr("")
	}
	for !sync.atomic_load(&g_phone.stopping) {
		free_all(context.temp_allocator)
		bin := phone_tailcat_bin(context.temp_allocator)
		if len(bin) == 0 {
			set_state(.Failed)
			phone_tailcat_sleep_stop(2000)
			continue
		}
		if !phone_tailcat_key_ok() && !phone_tailcat_genkey(bin) {
			set_state(.Failed)
			phone_tailcat_sleep_stop(5000)
			continue
		}
		key := phone_tailcat_key_path(context.temp_allocator)
		local_port := sync.atomic_load(&g_phone.port)
		if local_port <= 0 {
			set_state(.Failed)
			phone_tailcat_sleep_stop(1000)
			continue
		}
		spec := fmt.tprintf("%d:127.0.0.1:%d", PHONE_TAILCAT_PORT, local_port)
		args := []string{bin, "--json", "serve", fmt.tprintf("--key=%s", key), spec}
		cargv := make([]cstring, len(args) + 1, context.temp_allocator)
		for a, i in args do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
		pid, ofd, efd: i32
		if diri_proc_spawn_argv(raw_data(cargv), strings.clone_to_cstring(phone_auth_dir(), context.temp_allocator), &pid, &ofd, &efd) != 0 {
			set_state(.Failed)
			phone_tailcat_sleep_stop(2000)
			continue
		}
		set_state(.Starting)
		phone_tailcat_set_addr("")
		out_buf: [2048]u8
		out_len := 0
		got_addr := false
		exited := false
		reaped := false
		for !sync.atomic_load(&g_phone.stopping) && !exited {
			pfds := [2]posix.pollfd{
				{fd = posix.FD(ofd), events = {.IN}},
				{fd = posix.FD(efd), events = {.IN}},
			}
			_ = posix.poll(&pfds[0], 2, 150)
			if pfds[0].revents != {} {
				chunk: [1024]u8 = ---
				for {
					n := diri_fd_read_nonblock(ofd, &chunk[0], len(chunk))
					if n <= 0 do break
					for j in 0 ..< n {
						if chunk[j] == '\n' {
							if !got_addr {
								if addr, ok := phone_tailcat_parse_addr(strings.trim_space(string(out_buf[:out_len]))); ok {
									got_addr = true
									phone_tailcat_set_addr(addr)
									if !sync.atomic_load(&g_phone.stopping) do set_state(.On)
								}
							}
							out_len = 0
						} else if out_len < len(out_buf) - 1 {
							out_buf[out_len] = chunk[j]
							out_len += 1
						}
					}
				}
			}
			if pfds[1].revents != {} {
				chunk: [1024]u8 = ---
				for diri_fd_read_nonblock(efd, &chunk[0], len(chunk)) > 0 {}
			}
			code: i32
			if diri_proc_wait_nonblock(pid, &code) != 0 {
				exited = true
				reaped = true
			}
		}
		if !exited {
			diri_proc_kill_group(pid)
			for _ in 0 ..< 400 {
				code: i32
				if diri_proc_wait_nonblock(pid, &code) != 0 {
					reaped = true
					break
				}
				diri_sleep_ms(5)
			}
			if !reaped do _ = posix.kill(posix.pid_t(pid), .SIGKILL)
		}
		if ofd >= 0 do diri_fd_close(ofd)
		if efd >= 0 do diri_fd_close(efd)
		phone_tailcat_set_addr("")
		if !sync.atomic_load(&g_phone.stopping) {
			set_state(.Failed)
			phone_tailcat_sleep_stop(1500)
		}
	}
}

phone_tailcat_start :: proc() -> bool {
	if g_phone_tc.thread != nil do return true
	phone_tailcat_set_addr("")
	th := thread.create(phone_tailcat_watch)
	if th == nil do return false
	g_phone_tc.thread = th
	thread.start(th)
	return true
}

phone_tailcat_stop :: proc() {
	th := g_phone_tc.thread
	if th != nil {
		thread.join(th)
		thread.destroy(th)
		g_phone_tc.thread = nil
	}
	phone_tailcat_set_addr("")
}
