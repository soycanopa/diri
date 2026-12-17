package diri

// Native OAuth sign-in for Diri Accounts (Antigravity first; the other providers move over the
// same way). Tokens live in Diri's own account slot and never touch a CLI's login. If the
// browser flow can't start, the account falls back to the CLI's sign-in, still pointed at its
// own slot (accounts.odin).

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:testing"
import "../sysport/posix"

ACCOUNTS_OAUTH_PORT          :: 51121
ACCOUNTS_OAUTH_TIMEOUT_MS    :: 5 * 60 * 1000
AGY_OAUTH_CLIENT_ID          :: "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
AGY_OAUTH_CLIENT_SECRET      :: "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"
AGY_OAUTH_AUTH_URL           :: "https://accounts.google.com/o/oauth2/v2/auth"
AGY_OAUTH_TOKEN_URL          :: "https://oauth2.googleapis.com/token"
AGY_OAUTH_USERINFO_URL       :: "https://www.googleapis.com/oauth2/v1/userinfo?alt=json"
AGY_OAUTH_REDIRECT_URI       :: "http://localhost:51121/oauth-callback"
AGY_OAUTH_SCOPES             :: "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/aicode"

Accounts_OAuth_Config :: struct {
	auth_url:      string,
	token_url:     string,
	userinfo_url:  string,
	client_id:     string,
	client_secret: string,
	redirect_uri:  string,
	scopes:        string,
}

accounts_oauth_config :: proc(p: Account_Provider) -> (cfg: Accounts_OAuth_Config, ok: bool) {
	#partial switch p {
	case .Antigravity:
		return Accounts_OAuth_Config{
			auth_url      = AGY_OAUTH_AUTH_URL,
			token_url     = AGY_OAUTH_TOKEN_URL,
			userinfo_url  = AGY_OAUTH_USERINFO_URL,
			client_id     = AGY_OAUTH_CLIENT_ID,
			client_secret = AGY_OAUTH_CLIENT_SECRET,
			redirect_uri  = AGY_OAUTH_REDIRECT_URI,
			scopes        = AGY_OAUTH_SCOPES,
		}, true
	case:
		return {}, false
	}
}

Accounts_OAuth_Flow :: struct {
	mu:           sync.Mutex,
	active:       bool,
	gen:          u64,
	lfd:          i32,
	wake_r:       i32,
	wake_w:       i32,
	port:         int,
	started_ms:   i64,
	done:         bool,
	done_id:      string,
	done_ok:      bool,
	done_err:     string,
	daemon_ready: bool,
	daemon_r:     i32,
	daemon_w:     i32,
}

g_acc_oauth: Accounts_OAuth_Flow

accounts_oauth_daemon_init :: proc() {
	g := &g_acc_oauth
	if g.daemon_ready do return
	r, w := mcpx_pipe()
	if r < 0 || w < 0 do return
	g.daemon_r, g.daemon_w = r, w
	g.daemon_ready = true
}

accounts_oauth_daemon_fd :: proc() -> i32 {
	return g_acc_oauth.daemon_ready ? g_acc_oauth.daemon_r : -1
}

@(private = "file")
acc_oauth_b64url :: proc(data: []u8, allocator := context.temp_allocator) -> string {
	return base64.encode(data, base64.ENC_URL_TABLE, allocator, {.No_Padding})
}

@(private = "file")
acc_oauth_random :: proc(n: int, allocator := context.temp_allocator) -> string {
	b := make([]u8, n, context.temp_allocator)
	crypto.rand_bytes(b)
	return acc_oauth_b64url(b, allocator)
}

@(private = "file")
acc_oauth_pkce :: proc(verifier: string) -> string {
	sum := hash.hash_string(.SHA256, verifier, context.temp_allocator)
	return acc_oauth_b64url(sum)
}

// The Google authorization page for one account. `verifier` and `state` are remembered by the
// caller; `url` is what the app opens.
accounts_oauth_authorize_url :: proc(cfg: Accounts_OAuth_Config, verifier, state: string) -> string {
	q := mcpx_form(
		"response_type", "code",
		"client_id", cfg.client_id,
		"redirect_uri", cfg.redirect_uri,
		"scope", cfg.scopes,
		"code_challenge", acc_oauth_pkce(verifier),
		"code_challenge_method", "S256",
		"state", state,
		"access_type", "offline",
		"prompt", "consent",
	)
	return fmt.tprintf("%s?%s", cfg.auth_url, q)
}

Accounts_OAuth_Token :: struct {
	access:     string,
	refresh:    string,
	token_type: string,
	email:      string,
	expires_in: int,
}

// Exchanges one authorization code and asks Google who signed in. Nothing here logs the
// response: it carries tokens.
accounts_oauth_exchange_code :: proc(cfg: Accounts_OAuth_Config, code, verifier: string) -> (tok: Accounts_OAuth_Token, ok: bool) {
	body := mcpx_form(
		"grant_type", "authorization_code",
		"client_id", cfg.client_id,
		"client_secret", cfg.client_secret,
		"code", code,
		"redirect_uri", cfg.redirect_uri,
		"code_verifier", verifier,
	)
	r := mcpx_http("POST", cfg.token_url, {"Content-Type: application/x-www-form-urlencoded", "Accept: application/json"}, body, 30)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 do return
	v, jerr := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	if jerr != .None do return
	o, is_o := v.(json.Object)
	if !is_o do return
	access := json_obj_str(o, "access_token", "")
	refresh := json_obj_str(o, "refresh_token", "")
	if len(access) == 0 || len(refresh) == 0 do return
	tok.access = strings.clone(access)
	tok.refresh = strings.clone(refresh)
	tok.token_type = strings.clone(json_obj_str(o, "token_type", "Bearer"))
	tok.expires_in = json_obj_int(o, "expires_in", 3600)
	if tok.expires_in <= 0 do tok.expires_in = 3600

	ur := mcpx_http("GET", cfg.userinfo_url, {fmt.tprintf("Authorization: Bearer %s", access), "Accept: application/json"}, "", 20)
	defer mcpx_http_resp_destroy(&ur)
	if ur.status == 200 {
		if uv, uerr := json.parse(transmute([]u8)ur.body, allocator = context.temp_allocator); uerr == .None {
			if uo, is_uo := uv.(json.Object); is_uo do tok.email = strings.clone(json_obj_str(uo, "email", ""))
		}
	}
	return tok, true
}

// The file `agy` reads with AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 in its own app data dir.
accounts_oauth_gemini_token_json :: proc(tok: Accounts_OAuth_Token, now_unix: i64) -> string {
	expiry, _ := time.time_to_rfc3339(time.unix(now_unix + i64(tok.expires_in), 0), 0, false, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"token":{"access_token":`)
	json_write_str(&sb, tok.access)
	strings.write_string(&sb, `,"token_type":`)
	json_write_str(&sb, len(tok.token_type) > 0 ? tok.token_type : "Bearer")
	strings.write_string(&sb, `,"refresh_token":`)
	json_write_str(&sb, tok.refresh)
	strings.write_string(&sb, `,"expiry":`)
	json_write_str(&sb, expiry)
	fmt.sbprintf(&sb, `,"expires_in":%d},"auth_method":"consumer","id_token_email":`, tok.expires_in)
	json_write_str(&sb, tok.email)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
Acc_OAuth_Args :: struct {
	lfd, wake_r, wake_w: i32,
	gen:                 u64,
	provider:            Account_Provider,
	account_id:          string,
	slot_dir:            string,
	verifier:            string,
	state:               string,
}

@(private = "file")
acc_oauth_free_args :: proc(a: ^Acc_OAuth_Args) {
	delete(a.account_id)
	delete(a.slot_dir)
	delete(a.verifier)
	delete(a.state)
}

@(private = "file")
acc_oauth_reply :: proc(fd: i32, status: int, body: string) {
	reason := status == 200 ? "OK" : "Bad Request"
	head := fmt.tprintf(
		"HTTP/1.1 %d %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n",
		status, reason, len(body),
	)
	_ = phone_send_all(fd, head)
	if len(body) > 0 do _ = phone_send_all(fd, body)
}

@(private = "file")
acc_oauth_html :: proc(ok: bool) -> string {
	if ok do return "<!doctype html><meta charset=utf-8><title>Signed in</title><style>body{font:15px system-ui;margin:3rem;color:#222}</style><p>Signed in. You can close this tab and return to Diri.</p>"
	return "<!doctype html><meta charset=utf-8><title>Sign-in incomplete</title><style>body{font:15px system-ui;margin:3rem;color:#222}</style><p>Sign-in wasn't completed. Close this tab and try again in Diri.</p>"
}

@(private = "file")
acc_oauth_set_result :: proc(a: ^Acc_OAuth_Args, ok: bool, err: string) {
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	delete(g.done_id)
	delete(g.done_err)
	g.done = true
	g.done_ok = ok
	g.done_id = strings.clone(a.account_id, runtime.heap_allocator())
	g.done_err = strings.clone(err, runtime.heap_allocator())
	w := g.daemon_ready ? g.daemon_w : -1
	sync.mutex_unlock(&g.mu)
	if w >= 0 do phone_wake_fd(w)
}

@(private = "file")
acc_oauth_thread :: proc(a: ^Acc_OAuth_Args) {
	context = runtime.default_context()
	defer {
		diri_fd_close(a.lfd)
		diri_fd_close(a.wake_r)
		diri_fd_close(a.wake_w)
		g := &g_acc_oauth
		sync.mutex_lock(&g.mu)
		if g.gen == a.gen {
			g.active = false
			g.lfd = -1
			g.wake_r = -1
			g.wake_w = -1
		}
		sync.mutex_unlock(&g.mu)
		acc_oauth_free_args(a)
		free(a)
		free_all(context.temp_allocator)
	}
	cfg, has_cfg := accounts_oauth_config(a.provider)
	if !has_cfg {
		acc_oauth_set_result(a, false, "This provider doesn't support browser sign-in yet.")
		return
	}
	deadline := dterm_now_ms() + ACCOUNTS_OAUTH_TIMEOUT_MS
	for {
		free_all(context.temp_allocator)
		left := deadline - dterm_now_ms()
		if left <= 0 {
			acc_oauth_set_result(a, false, "Sign-in timed out. Try again.")
			return
		}
		g := &g_acc_oauth
		sync.mutex_lock(&g.mu)
		stale := g.gen != a.gen
		sync.mutex_unlock(&g.mu)
		if stale do return
		pfds := [2]posix.pollfd{{fd = posix.FD(a.wake_r), events = {.IN}}, {fd = posix.FD(a.lfd), events = {.IN}}}
		if posix.poll(&pfds[0], 2, i32(min(left, 1000))) <= 0 do continue
		if pfds[0].revents != {} {
			phone_drain_fd(a.wake_r)
			return
		}
		if pfds[1].revents == {} do continue
		ip: u32
		fd := diri_phone_accept(a.lfd, &ip)
		if fd < 0 do continue
		if ip != 0x7F000001 {
			diri_fd_close(fd)
			continue
		}
		buf := make([dynamic]u8, 0, 4096, context.temp_allocator)
		rdead := dterm_now_ms() + 5000
		he := 0
		for dterm_now_ms() < rdead {
			pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
			if posix.poll(&pfd, 1, 200) <= 0 do continue
			tmp: [4096]u8 = ---
			n := posix.recv(posix.FD(fd), &tmp[0], len(tmp), {})
			if n <= 0 do break
			append(&buf, ..tmp[:n])
			he = phone_head_end(buf[:])
			if he > 0 || len(buf) > PHONE_HEAD_MAX do break
		}
		if he == 0 {
			diri_fd_close(fd)
			continue
		}
		r: Phone_Request
		_, ok_head := phone_parse_head(string(buf[:he]), &r)
		if !ok_head || r.method != .Get || r.seg_count != 1 || r.segs[0] != "oauth-callback" {
			acc_oauth_reply(fd, 404, "")
			diri_fd_close(fd)
			continue
		}
		code, _ := phone_query(&r, "code")
		state, _ := phone_query(&r, "state")
		oerr, _ := phone_query(&r, "error")
		err_msg := ""
		if len(oerr) > 0 {
			err_msg = oerr == "access_denied" ? "Google sign-in was cancelled." : "Google didn't complete the sign-in."
		} else if len(code) == 0 || state != a.state {
			err_msg = "Diri couldn't verify the sign-in. Try again."
		}
		if len(err_msg) > 0 {
			acc_oauth_reply(fd, 400, acc_oauth_html(false))
			diri_fd_close(fd)
			acc_oauth_set_result(a, false, err_msg)
			return
		}
		tok, tok_ok := accounts_oauth_exchange_code(cfg, code, a.verifier)
		if !tok_ok {
			acc_oauth_reply(fd, 400, acc_oauth_html(false))
			diri_fd_close(fd)
			acc_oauth_set_result(a, false, "Google didn't accept the sign-in. Try again.")
			return
		}
		defer {
			delete(tok.access); delete(tok.refresh); delete(tok.token_type); delete(tok.email)
		}
		json_tok := accounts_oauth_gemini_token_json(tok, diri_now_unix())
		if !accounts_gemini_write_slot_token(a.slot_dir, transmute([]u8)json_tok) {
			acc_oauth_reply(fd, 400, acc_oauth_html(false))
			diri_fd_close(fd)
			acc_oauth_set_result(a, false, "Diri couldn't save the login.")
			return
		}
		acc_oauth_reply(fd, 200, acc_oauth_html(true))
		diri_fd_close(fd)
		acc_oauth_set_result(a, true, "")
		return
	}
}

// Stops a waiting browser flow, if any.
accounts_oauth_cancel :: proc() {
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	if !g.active {
		sync.mutex_unlock(&g.mu)
		return
	}
	g.gen += 1
	w := g.wake_w
	sync.mutex_unlock(&g.mu)
	if w >= 0 do phone_wake_fd(w)
	for _ in 0 ..< 100 {
		sync.mutex_lock(&g.mu)
		still := g.active
		sync.mutex_unlock(&g.mu)
		if !still do break
		diri_sleep_ms(5)
	}
}

// Starts the browser flow for `a`; returns the URL to open or an error to fall back on.
accounts_oauth_begin :: proc(s: ^Accounts_Store, a: ^Account) -> (url: string, err: string) {
	if a == nil do return "", "No account to sign in."
	cfg, ok := accounts_oauth_config(a.provider)
	if !ok do return "", "This provider doesn't support browser sign-in yet."
	accounts_oauth_cancel()
	lfd := diri_phone_listen(0x7F000001, i32(ACCOUNTS_OAUTH_PORT))
	if lfd < 0 do return "", "Port 51121 is in use. Close the other sign-in window and try again."
	wr, ww := mcpx_pipe()
	if wr < 0 || ww < 0 {
		diri_fd_close(lfd)
		return "", "Diri couldn't start the sign-in listener."
	}
	verifier := acc_oauth_random(32)
	state := acc_oauth_random(16)
	url = accounts_oauth_authorize_url(cfg, verifier, state)
	slot_dir := accounts_own_slot_dir(s, a)
	args := new(Acc_OAuth_Args, runtime.heap_allocator())
	args^ = Acc_OAuth_Args{
		lfd        = lfd,
		wake_r     = wr,
		wake_w     = ww,
		provider   = a.provider,
		account_id = strings.clone(a.id, runtime.heap_allocator()),
		slot_dir   = strings.clone(slot_dir, runtime.heap_allocator()),
		verifier   = strings.clone(verifier, runtime.heap_allocator()),
		state      = strings.clone(state, runtime.heap_allocator()),
	}
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	g.gen += 1
	args.gen = g.gen
	g.active = true
	g.lfd, g.wake_r, g.wake_w, g.port = lfd, wr, ww, ACCOUNTS_OAUTH_PORT
	g.started_ms = dterm_now_ms()
	sync.mutex_unlock(&g.mu)
	if thread.create_and_start_with_poly_data(args, acc_oauth_thread, self_cleanup = true) == nil {
		diri_fd_close(lfd)
		diri_fd_close(wr)
		diri_fd_close(ww)
		sync.mutex_lock(&g.mu)
		g.active = false
		sync.mutex_unlock(&g.mu)
		acc_oauth_free_args(args)
		free(args)
		return "", "Diri couldn't start the sign-in listener."
	}
	return strings.clone(url), ""
}

// Creates a blank account and starts Antigravity's browser sign-in, falling back to the CLI's
// own sign-in (into the same slot) when the browser flow can't start.
accounts_oauth_add :: proc(s: ^Accounts_Store, p: Account_Provider) -> (id: string, url: string, cmd: string, ok: bool) {
	if p != .Antigravity do return
	a := accounts_new_slot(s, p)
	_ = accounts_save(s)
	u, err := accounts_oauth_begin(s, a)
	if len(u) > 0 && len(err) == 0 do return a.id, u, "", true
	cmd = accounts_signin_cmd(s, a)
	_ = accounts_save(s)
	return a.id, "", cmd, len(cmd) > 0
}

// Runs on the daemon loop: applies a completed browser sign-in and tells clients.
accounts_oauth_daemon_tick :: proc(d: ^Daemon) {
	g := &g_acc_oauth
	if g.daemon_ready do phone_drain_fd(g.daemon_r)
	sync.mutex_lock(&g.mu)
	done := g.done
	id := g.done_id
	ok := g.done_ok
	err := g.done_err
	g.done = false
	g.done_id = ""
	g.done_err = ""
	g.done_ok = false
	sync.mutex_unlock(&g.mu)
	if !done do return
	defer delete(id)
	defer delete(err)
	_ = ok
	_ = accounts_refresh(&g_accounts)
	if found := accounts_find(&g_accounts, id); found != nil && found.has_login {
		_ = accounts_save(&g_accounts)
		// The new login is ready: wake any paused sessions if it is the active one.
		if g_accounts.active[found.provider] == found.id {
			if ap, aok := account_provider_to_agent(found.provider); aok do limit_daemon_resume_provider(d, ap)
		}
	}
	accounts_daemon_broadcast(d)
}
