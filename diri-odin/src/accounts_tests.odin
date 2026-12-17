package diri

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Every test here runs on a scratch HOME and a scratch Diri dir: fake credential stores only.

@(test)
test_accounts_grok_login_and_switch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "grok")
	defer at_free(&s, dir)
	live := fmt.tprintf("%s/.grok/auth.json", s.home)
	at_write(live, `{"https://auth.x.ai::cid":{"key":"fake-key-1","auth_mode":"oidc","user_id":"user-1","email":"one@example.com"}}`)

	id2, cmd, ok := accounts_add(&s, .Grok)
	testing.expect(t, ok)
	testing.expect_value(t, accounts_count(&s, .Grok), 2)
	a1 := accounts_find(&s, s.active[.Grok])
	slot1 := accounts_slot_dir(&s, a1)
	slot2 := accounts_slot_dir(&s, accounts_find(&s, id2))
	testing.expect_value(t, cmd, fmt.tprintf("env GROK_AUTH_PATH='%s/auth.json' grok login", slot2))
	testing.expect(t, a1 != nil && a1.has_login)
	testing.expect_value(t, a1.name, "one@example.com")
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", slot1)), "fake-key-1"))

	at_write(fmt.tprintf("%s/auth.json", slot2), `{"https://auth.x.ai::cid":{"key":"fake-key-2","auth_mode":"oidc","user_id":"user-2","email":"two@example.com"}}`)
	testing.expect(t, accounts_refresh(&s))
	a2 := accounts_find(&s, id2)
	testing.expect(t, a2 != nil && a2.has_login)
	testing.expect_value(t, a2.name, "two@example.com")

	// Switching only selects the slot; the CLI's own live login is never touched.
	testing.expect(t, accounts_activate(&s, a2))
	testing.expect_value(t, s.active[.Grok], id2)
	testing.expect(t, strings.contains(at_read(live), "fake-key-1"))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", slot1)), "fake-key-1"))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", slot2)), "fake-key-2"))

	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("grok"), cstring("acp"), nil)
	testing.expect_value(t, accounts_apply_acp_argv(&s, "acp:grok-build", &argv), id2)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), fmt.tprintf("GROK_AUTH_PATH=%s/auth.json", slot2))

	// Switching back installs nothing into the live file either.
	testing.expect(t, accounts_activate(&s, accounts_find(&s, a1.id)))
	testing.expect(t, strings.contains(at_read(live), "fake-key-1"))

	// Saved and read back; the client copy carries no secrets or slot paths.
	n: Accounts_Store
	n.home = s.home
	accounts_load(&n, s.dir)
	defer {accounts_clear(&n); delete(n.accounts); delete(n.dir)}
	testing.expect_value(t, len(n.accounts), 2)
	testing.expect_value(t, n.active[.Grok], a1.id)
	ev := accounts_build_event(&s)
	testing.expect(t, !strings.contains(ev, "fake-key") && !strings.contains(ev, slot2), ev)
}
@(private = "file")
at_store :: proc(s: ^Accounts_Store, name: string) -> (dir: string) {
	dir = fmt.tprintf("%s/diri-acc-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(fmt.tprintf("%s/home", dir))
	s^ = {}
	s.home = strings.clone(fmt.tprintf("%s/home", dir))
	accounts_load(s, fmt.tprintf("%s/diri", dir))
	return
}

@(private = "file")
at_free :: proc(s: ^Accounts_Store, dir: string) {
	accounts_clear(s)
	delete(s.accounts)
	delete(s.dir)
	delete(s.home)
	os.remove_all(dir)
}

@(private = "file")
at_write :: proc(path, text: string) {
	if i := strings.last_index_byte(path, '/'); i > 0 do _ = os.make_directory_all(path[:i])
	_ = os.write_entire_file(path, text)
}

@(private = "file")
at_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

// A fake Codex auth.json: fake tokens, a real-shaped ID token naming `email`.
@(private = "file")
at_codex_auth :: proc(account_id, email, marker: string) -> string {
	payload := fmt.tprintf(`{{"email":"%s"}}`, email)
	enc, _ := base64.encode(transmute([]u8)payload, allocator = context.temp_allocator)
	enc_s, _ := strings.replace_all(string(enc), "=", "", context.temp_allocator)
	return fmt.tprintf(`{{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{{"id_token":"eyJhbGciOiJub25lIn0.%s.sig","access_token":"fake-access-%s","refresh_token":"fake-refresh-%s","account_id":"%s"}},"last_refresh":"2026-12-08T00:00:00Z"}}`, enc_s, marker, marker, account_id)
}

@(private = "file")
at_mode :: proc(path: string) -> u32 {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil do return 0
	return transmute(u32)fi.mode & 0o777
}

@(test)
test_accounts_claude_store_with_fake_home :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "claude")
	defer at_free(&s, dir)
	at_write(fmt.tprintf("%s/.claude.json", s.home), `{"oauthAccount":{"emailAddress":"me@home.test"}}`)

	id, cmd, ok := accounts_add(&s, .Claude)
	testing.expect(t, ok)
	testing.expect_value(t, len(s.accounts), 2) // the login in use + the new one
	def := accounts_find(&s, "claude-default")
	testing.expect(t, def != nil && def.builtin && def.has_login)
	testing.expect_value(t, def.name, "me@home.test")
	testing.expect_value(t, s.active[.Claude], "claude-default")
	acc := accounts_find(&s, id)
	slot := accounts_slot_dir(&s, acc)
	testing.expect(t, !acc.has_login, "waits for its sign-in")
	testing.expect(t, strings.contains(cmd, fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR='%s'", slot)) && strings.has_suffix(cmd, "claude auth login"), cmd)
	testing.expect_value(t, at_mode(slot), u32(0o700))
	testing.expect_value(t, at_mode(accounts_path(&s)), u32(0o600))

	// The sign-in tab leaves the account record in the slot.
	at_write(fmt.tprintf("%s/.claude.json", slot), `{"oauthAccount":{"emailAddress":"work@corp.test"}}`)
	testing.expect(t, accounts_refresh(&s))
	acc = accounts_find(&s, id)
	testing.expect(t, acc.has_login)
	testing.expect_value(t, acc.name, "work@corp.test")

	// The default login adds nothing to argv; a stored account points Claude at its store.
	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("claude"), cstring("-p"), nil)
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv), "claude-default")
	testing.expect_value(t, len(argv), 3)
	testing.expect(t, accounts_activate(&s, acc))
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv), id)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", slot))
	testing.expect_value(t, string(argv[2]), "claude")

	// Saved and read back; the client copy carries no Codex ids and no paths.
	n: Accounts_Store
	n.home = s.home
	accounts_load(&n, s.dir)
	defer {accounts_clear(&n); delete(n.accounts); delete(n.dir)}
	testing.expect_value(t, len(n.accounts), 2)
	testing.expect_value(t, n.active[.Claude], id)
	ev := accounts_build_event(&s)
	testing.expect(t, !strings.contains(ev, slot), ev)
}

@(test)
test_accounts_codex_switch_swaps_auth_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "codex")
	defer at_free(&s, dir)
	live := fmt.tprintf("%s/.codex/auth.json", s.home)
	at_write(live, at_codex_auth("acct-A", "a@team.test", "A1"))
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/config.toml", s.home), "model = \"gpt-5\"\n")

	id2, cmd, ok := accounts_add(&s, .Codex)
	testing.expect(t, ok)
	testing.expect_value(t, len(s.accounts), 2)
	a1 := &s.accounts[0]
	testing.expect(t, a1.has_login && a1.ident == "acct-A" && a1.name == "a@team.test")
	testing.expect_value(t, s.active[.Codex], a1.id)
	slot2 := accounts_slot_dir(&s, accounts_find(&s, id2))
	testing.expect_value(t, cmd, fmt.tprintf("env CODEX_HOME='%s' codex login", slot2))

	at_write(fmt.tprintf("%s/auth.json", slot2), at_codex_auth("acct-B", "b@team.test", "B1"))
	_ = accounts_refresh(&s)
	// Switching selects the slot; the CLI's own auth.json is untouched.
	testing.expect(t, accounts_activate(&s, accounts_find(&s, id2)))
	testing.expect(t, strings.contains(at_read(live), "fake-access-A1"))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", slot2)), "fake-access-B1"))
	// The slot shares config.toml so projects/configuration stay the same.
	testing.expect_value(t, at_read(fmt.tprintf("%s/config.toml", slot2)), "model = \"gpt-5\"\n")

	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("codex"), cstring("app-server"), nil)
	testing.expect_value(t, accounts_apply_argv(&s, .Codex, &argv), id2)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), fmt.tprintf("CODEX_HOME=%s", slot2))

	// A symlinked live file is still refused by the legacy store path.
	legacy := accounts_new_slot(&s, .Codex)
	legacy.store = fmt.tprintf("%s/legacy-store", dir)
	at_write(fmt.tprintf("%s/auth.json", legacy.store), at_codex_auth("acct-C", "c@team.test", "C1"))
	legacy.has_login = true
	replace_str(&s.active[.Codex], legacy.id)
	os.remove(live)
	target := fmt.tprintf("%s/elsewhere.json", dir)
	at_write(target, "{}")
	_ = os.symlink(target, live)
	testing.expect(t, !accounts_activate(&s, legacy))
	testing.expect_value(t, at_read(target), "{}")
}
// The sign-in line for each shell, with a folder whose name has a space and a quote.
@(test)
test_accounts_signin_text_per_shell :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir :: "C:/Users/Ana O'Neil/claude-3"
	ev :: proc(t: ^testing.T, got, want: string, loc := #caller_location) {testing.expect_value(t, got, want, loc)}
	ev(t, accounts_signin_text(.Claude, dir, .Posix), `env CLAUDE_SECURESTORAGE_CONFIG_DIR='C:/Users/Ana O'\''Neil/claude-3' CLAUDE_CONFIG_DIR='C:/Users/Ana O'\''Neil/claude-3' claude auth login`)
	ev(t, accounts_signin_text(.Codex, "/Users/ana/codex-1", .Posix), "env CODEX_HOME='/Users/ana/codex-1' codex login")
	ev(t, accounts_signin_text(.Antigravity, "/Users/ana/gemini-1", .Posix), "env ANTIGRAVITY_APP_DATA_DIR='/Users/ana/gemini-1' AGY_CLI_FORCE_FILE_TOKEN_STORAGE='1' agy login")
	ev(t, accounts_signin_text(.Grok, "/Users/ana/grok-1", .Posix), "env GROK_AUTH_PATH='/Users/ana/grok-1/auth.json' grok login")
	ev(t, accounts_signin_text(.OpenCode, "/Users/ana/opencode-1", .Posix), "env XDG_DATA_HOME='/Users/ana/opencode-1/data' opencode auth login")
	ev(t, accounts_signin_text(.Muse, "/Users/ana/muse-1", .Posix), "env XDG_CONFIG_HOME='/Users/ana/muse-1/config' muse login")
	ev(t, accounts_signin_text(.MiniMax, "/Users/ana/minimax-1", .Posix), "env MINIMAX_DATA_DIR='/Users/ana/minimax-1' mcode login")
	ev(t, accounts_signin_text(.Claude, dir, .PowerShell), "$was = $env:CLAUDE_SECURESTORAGE_CONFIG_DIR, $env:CLAUDE_CONFIG_DIR; try { $env:CLAUDE_SECURESTORAGE_CONFIG_DIR = 'C:/Users/Ana O''Neil/claude-3'; $env:CLAUDE_CONFIG_DIR = 'C:/Users/Ana O''Neil/claude-3'; claude auth login } finally { $env:CLAUDE_SECURESTORAGE_CONFIG_DIR, $env:CLAUDE_CONFIG_DIR = $was }")
	ev(t, accounts_signin_text(.Codex, "C:/Users/O\u2019Neil/codex-1", .PowerShell), "$was = $env:CODEX_HOME; try { $env:CODEX_HOME = 'C:/Users/O\u2019\u2019Neil/codex-1'; codex login } finally { $env:CODEX_HOME = $was }")
	ev(t, accounts_signin_text(.Antigravity, "C:/g", .PowerShell), "$was = $env:ANTIGRAVITY_APP_DATA_DIR, $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE; try { $env:ANTIGRAVITY_APP_DATA_DIR = 'C:/g'; $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1'; agy login } finally { $env:ANTIGRAVITY_APP_DATA_DIR, $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE = $was }")
	ev(t, accounts_signin_text(.Grok, "C:/g", .PowerShell), "$was = $env:GROK_AUTH_PATH; try { $env:GROK_AUTH_PATH = 'C:/g/auth.json'; grok login } finally { $env:GROK_AUTH_PATH = $was }")
	ev(t, accounts_signin_text(.OpenCode, "C:/g", .PowerShell), "$was = $env:XDG_DATA_HOME; try { $env:XDG_DATA_HOME = 'C:/g/data'; opencode auth login } finally { $env:XDG_DATA_HOME = $was }")
	ev(t, accounts_signin_text(.Muse, "C:/g", .PowerShell), "$was = $env:XDG_CONFIG_HOME; try { $env:XDG_CONFIG_HOME = 'C:/g/config'; muse login } finally { $env:XDG_CONFIG_HOME = $was }")
	ev(t, accounts_signin_text(.MiniMax, "C:/g", .PowerShell), "$was = $env:MINIMAX_DATA_DIR; try { $env:MINIMAX_DATA_DIR = 'C:/g'; mcode login } finally { $env:MINIMAX_DATA_DIR = $was }")
}

// The same line run by this system's shell, the login swapped for a print of the folder it is given.
@(test)
test_accounts_signin_text_runs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir :: "C:/Users/Ana O'Neil/$HOME `x` 100%/acc-1"
	logins := [?]struct {p: Account_Provider, login, var, suffix: string}{
		{.Claude, "claude auth login", "CLAUDE_SECURESTORAGE_CONFIG_DIR", ""},
		{.Claude, "claude auth login", "CLAUDE_CONFIG_DIR", ""},
		{.Codex, "codex login", "CODEX_HOME", ""},
		{.Antigravity, "agy login", "ANTIGRAVITY_APP_DATA_DIR", ""},
		{.Grok, "grok login", "GROK_AUTH_PATH", "/auth.json"},
		{.OpenCode, "opencode auth login", "XDG_DATA_HOME", "/data"},
		{.Muse, "muse login", "XDG_CONFIG_HOME", "/config"},
		{.MiniMax, "mcode login", "MINIMAX_DATA_DIR", ""},
	}
	for l in logins {
		show := fmt.tprintf("[Console]::Write($env:%s)" when ODIN_OS == .Windows else `sh -c 'printf %%s "$%s"'`, l.var)
		line, _ := strings.replace_all(accounts_signin_text(l.p, dir), l.login, show, context.temp_allocator)
		argv := []string{"powershell.exe", "-NoProfile", "-NonInteractive", "-Command", line} when ODIN_OS == .Windows else []string{"sh", "-c", line}
		when ODIN_OS == .Windows { // and the tab has its own value back afterwards
			argv[4] = fmt.tprintf("$env:%s = 'mine'; %s; [Console]::Write('|' + $env:%s)", l.var, line, l.var)
		}
		st, out, errb, err := proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
		want := fmt.tprintf("%s%s|mine", dir, l.suffix) when ODIN_OS == .Windows else fmt.tprintf("%s%s", dir, l.suffix)
		testing.expectf(t, err == nil && st.exit_code == 0 && string(out) == want, "%s: %q %s", l.var, string(out), string(errb))
	}
}

@(private = "file")
at_claude_trio :: proc(s: ^Accounts_Store) -> (a, b, c: string) {
	at_write(fmt.tprintf("%s/.claude.json", s.home), `{"oauthAccount":{"emailAddress":"one@x.test"}}`)
	b, _, _ = accounts_add(s, .Claude)
	c, _, _ = accounts_add(s, .Claude)
	at_write(fmt.tprintf("%s/.claude.json", accounts_slot_dir(s, accounts_find(s, b))), `{"oauthAccount":{"emailAddress":"two@x.test"}}`)
	at_write(fmt.tprintf("%s/.claude.json", accounts_slot_dir(s, accounts_find(s, c))), `{"oauthAccount":{"emailAddress":"three@x.test"}}`)
	_ = accounts_refresh(s)
	return "claude-default", b, c
}

@(test)
test_accounts_rotation_picks_next_free :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "rot")
	defer at_free(&s, dir)
	a, b, c := at_claude_trio(&s)
	now := LT_NOW

	// Off: the limit is recorded, nobody switches.
	name, ok := accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, !ok)
	testing.expect_value(t, accounts_find(&s, a).limited_until, now + 3600)
	testing.expect_value(t, s.active[.Claude], a)

	s.rotate = true
	accounts_find(&s, a).limited_until = 0
	name, ok = accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, ok)
	testing.expect_value(t, name, "two@x.test")
	testing.expect_value(t, s.active[.Claude], b)

	// b runs out too: c, skipping a (still limited).
	name, ok = accounts_on_limit(&s, .Claude, b, now + 7200, now)
	testing.expect(t, ok && name == "three@x.test")
	testing.expect_value(t, s.active[.Claude], c)

	// A second session that was still on a when the first one moved follows to c.
	name, ok = accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, ok && name == "three@x.test")

	// Wrapping: after c, a is free again once its reset has passed.
	name, ok = accounts_on_limit(&s, .Claude, c, now + 9000, now + 4000)
	testing.expect(t, ok && name == "one@x.test")
	testing.expect_value(t, s.active[.Claude], a)
}

@(test)
test_accounts_never_rotate_to_limited :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "lim")
	defer at_free(&s, dir)
	a, b, c := at_claude_trio(&s)
	now := LT_NOW
	s.rotate = true
	accounts_find(&s, b).limited_until = now + 600
	accounts_find(&s, c).has_login = false // never signed in
	name, ok := accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, !ok, name)
	testing.expect_value(t, s.active[.Claude], a)
	testing.expect(t, accounts_next_free(&s, .Claude, a, now) == nil)
	// An unknown reset still marks the account for a while.
	_, _ = accounts_on_limit(&s, .Claude, a, 0, now)
	testing.expect_value(t, accounts_find(&s, a).limited_until, now + LIMIT_UNKNOWN_RETRY)
	// Gemini has no accounts to rotate.
	_, ok = accounts_on_limit(&s, .Antigravity, "gemini-1", now + 60, now)
	testing.expect(t, !ok)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_accounts_oauth_antigravity_url_and_token_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "oauth")
	defer at_free(&s, dir)
	cfg, ok := accounts_oauth_config(.Antigravity)
	testing.expect(t, ok)
	testing.expect(t, cfg.redirect_host == "localhost" && cfg.redirect_path == "/oauth-callback")
	url := accounts_oauth_authorize_url(cfg, "verifier-test", "state-test", "http://localhost:51121/oauth-callback")
	for need in ([?]string{"accounts.google.com/o/oauth2/v2/auth", "response_type=code", "client_id=", "redirect_uri=", "code_challenge=", "code_challenge_method=S256", "state=state-test", "access_type=offline", "prompt=consent"}) {
		testing.expect(t, strings.contains(url, need), need)
	}

	a := accounts_new_slot(&s, .Antigravity)
	slot := accounts_own_slot_dir(&s, a)
	// The slot carries the token file and links conversation data to the usual app data folder.
	testing.expect(t, os.exists(fmt.tprintf("%s/brain", slot)), "shared brain link exists")
	tok := Accounts_OAuth_Token{access = "fake-access", refresh = "fake-refresh", token_type = "Bearer", email = "oauth@example.com", expires_in = 3600}
	raw := accounts_oauth_token_json_agy(tok, 1800000000)
	testing.expect(t, strings.contains(raw, `"auth_method":"consumer"`) && strings.contains(raw, `"id_token_email":"oauth@example.com"`), raw)
	testing.expect(t, accounts_gemini_write_slot_token(slot, transmute([]u8)raw))
	testing.expect(t, accounts_refresh(&s))
	a = accounts_find(&s, a.id)
	testing.expect(t, a != nil && a.has_login && a.name == "oauth@example.com")
	testing.expect_value(t, at_mode(fmt.tprintf("%s/antigravity-oauth-token", slot)), u32(0o600))

	// Activation never writes the CLI's live token file; the argv points agy at the slot instead.
	live := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", s.home)
	testing.expect(t, accounts_activate(&s, a))
	testing.expect(t, !os.exists(live))
	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("agy"), cstring("acp"), nil)
	testing.expect_value(t, accounts_apply_argv(&s, .Antigravity, &argv), a.id)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), "AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1")
	testing.expect_value(t, string(argv[2]), fmt.tprintf("ANTIGRAVITY_APP_DATA_DIR=%s", slot))
	testing.expect(t, !os.exists(live), "CLI login stays untouched")
}


@(test)
test_accounts_oauth_provider_slots :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "oauth-providers")
	defer at_free(&s, dir)

	cases := [?]struct {
		p: Account_Provider,
		tok: Accounts_OAuth_Token,
		file: string,
		env_key: string,
	}{
		{.Claude, {access = "claude-access", refresh = "claude-refresh", email = "claude@example.com", expires_in = 3600}, ".credentials.json", "CLAUDE_CONFIG_DIR"},
		{.Codex, {access = "codex-access", refresh = "codex-refresh", id_token = "eyJhbGciOiJub25lIn0.eyJlbWFpbCI6ImNvZGV4QGV4YW1wbGUuY29tIiwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9hdXRoIjp7ImNoYXRncHRfYWNjb3VudF9pZCI6ImFjY3QtMSJ9fQ.sig", expires_in = 3600}, "auth.json", "CODEX_HOME"},
		{.Grok, {access = "grok-access", refresh = "grok-refresh", email = "grok@example.com", expires_in = 3600}, "auth.json", "GROK_AUTH_PATH"},
		{.OpenCode, {access = "oc-access", refresh = "oc-refresh", email = "oc@example.com", org_id = "org-1", expires_in = 3600}, "data/opencode/auth.json", "XDG_DATA_HOME"},
		{.Muse, {access = "dca:fake", email = "muse@example.com", expires_in = 3600}, "config/muse/auth.json", "XDG_CONFIG_HOME"},
		{.MiniMax, {access = "mm-access", refresh = "mm-refresh", email = "mm@example.com", expires_in = 3600}, "auth/prod/en/mcode-public/auth.json", "MINIMAX_DATA_DIR"},
	}
	for c in cases {
		a := accounts_new_slot(&s, c.p)
		slot := accounts_own_slot_dir(&s, a)
		testing.expect(t, accounts_oauth_store_credential(c.p, slot, c.tok), "store credential")
		testing.expect(t, os.exists(fmt.tprintf("%s/%s", slot, c.file)), c.file)
		testing.expect_value(t, at_mode(fmt.tprintf("%s/%s", slot, c.file)), u32(0o600))
		_ = accounts_refresh(&s)
		a = accounts_find(&s, a.id)
		testing.expect(t, a != nil && a.has_login, "refresh sees login")
		if c.p != .Codex do testing.expect_value(t, a.name, c.tok.email)
		testing.expect(t, accounts_activate(&s, a))
	}
	// MiniMax's state file and hashed record key match its isolated data dir, and its CLI reads it.
	mm := accounts_find(&s, s.active[.MiniMax])
	mm_slot := accounts_own_slot_dir(&s, mm)
	testing.expect(t, mm != nil && mm.name == "mm@example.com" && mm.has_login)
	testing.expect_value(t, at_mode(fmt.tprintf("%s/auth/prod/en/mcode-public/auth-state.json", mm_slot)), u32(0o600))
	mm_state := at_read(fmt.tprintf("%s/auth/prod/en/mcode-public/auth-state.json", mm_slot))
	testing.expect(t, strings.contains(mm_state, `"status":"authenticated"`) && strings.contains(mm_state, `"region":"en"`), mm_state)
	mm_auth := at_read(fmt.tprintf("%s/auth/prod/en/mcode-public/auth.json", mm_slot))
	// The record key is sha256(authDir NUL "mcode-public"), NUL, base64url (oa_pkce is that hash).
	seed := strings.builder_make(context.temp_allocator)
	strings.write_string(&seed, mm_slot)
	strings.write_string(&seed, "/auth")
	strings.write_byte(&seed, 0)
	strings.write_string(&seed, "mcode-public")
	mm_key := oa_pkce(strings.to_string(seed))
	testing.expect(t, strings.contains(mm_auth, mm_key), "record key hashes the slot auth dir")
	testing.expect(t, strings.contains(mm_auth, `"accessToken":"mm-access"`) && strings.contains(mm_auth, `"refreshToken":"mm-refresh"`) && strings.contains(mm_auth, `"clientId":"mcode-public"`), mm_auth)

	// New slots have readable default labels for the newer agents too.
	oc_blank := accounts_new_slot(&s, .OpenCode)
	muse_blank := accounts_new_slot(&s, .Muse)
	mm_blank := accounts_new_slot(&s, .MiniMax)
	testing.expect_value(t, oc_blank.name, "OpenCode Go account 2")
	testing.expect_value(t, muse_blank.name, "Muse Code account 2")
	testing.expect_value(t, mm_blank.name, "MiniMax Code account 2")

	// Claude runs with CLAUDE_CONFIG_DIR at the slot and keeps a shared projects link.
	cl := accounts_find(&s, s.active[.Claude])
	cl_slot := accounts_own_slot_dir(&s, cl)
	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("claude"), cstring("-p"), nil)
	_ = accounts_apply_argv(&s, .Claude, &argv)
	testing.expect_value(t, string(argv[1]), fmt.tprintf("CLAUDE_CONFIG_DIR=%s", cl_slot))
	testing.expect(t, os.exists(fmt.tprintf("%s/projects", cl_slot)), "shared claude projects link")

	// OpenCode/Muse/Grok ACP agents receive their isolated config env.
	oc := accounts_find(&s, s.active[.OpenCode])
	mo := accounts_find(&s, s.active[.Muse])
	for c in ([?]struct {id, want: string}{
		{"acp:opencode/fake/model", fmt.tprintf("XDG_DATA_HOME=%s/data", accounts_own_slot_dir(&s, oc))},
		{"acp:muse", fmt.tprintf("XDG_CONFIG_HOME=%s/config", accounts_own_slot_dir(&s, mo))},
		{"acp:minimax/fake/model", fmt.tprintf("MINIMAX_DATA_DIR=%s", accounts_own_slot_dir(&s, mm))},
	}) {
		av := make([dynamic]cstring, 0, 4, context.temp_allocator)
		append(&av, cstring("/usr/bin/env"), cstring("PATH=x"), cstring("prog"), nil)
		testing.expect(t, len(accounts_apply_acp_argv(&s, c.id, &av)) > 0)
		found := false
		for x in av do if string(x) == c.want do found = true
		testing.expect(t, found, c.want)
	}
}

@(test)
test_accounts_plan_tags_and_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for c in ([?]struct{raw, want: string}{
		{"claude_pro", "Pro"},
		{"claude_max", "Max"},
		{"plus", "Plus"},
		{"pro", "Pro"},
		{"default_claude_max_20x", "Ultra"},
		{"Premium", "Premium"},
		{"coding_plan", "Coding Plan"},
	}) {
		testing.expect_value(t, accounts_plan_label(c.raw), c.want)
	}
	s: Accounts_Store
	dir := at_store(&s, "plans")
	defer at_free(&s, dir)
	at_write(fmt.tprintf("%s/.claude.json", s.home), `{"oauthAccount":{"emailAddress":"me@test.dev","organizationType":"claude_pro"}}`)
	cl := accounts_new_entry(&s, .Claude, "Default login", true)
	_ = accounts_refresh(&s)
	testing.expect_value(t, cl.plan, "Pro")

	slot_cl := accounts_new_slot(&s, .Claude)
	cl_id := strings.clone(slot_cl.id)
	at_write(fmt.tprintf("%s/.claude.json", accounts_slot_dir(&s, slot_cl)), `{"oauthAccount":{"emailAddress":"two@test.dev","planDisplayName":"Ultra"}}`)
	at_write(fmt.tprintf("%s/.credentials.json", accounts_slot_dir(&s, slot_cl)), `{"claudeAiOauth":{"accessToken":"fake","subscriptionType":"max"}}`)
	_ = accounts_refresh(&s)
	testing.expect_value(t, accounts_find(&s, cl_id).plan, "Ultra")

	slot_cx := accounts_new_slot(&s, .Codex)
	cx_id := strings.clone(slot_cx.id)
	at_write(fmt.tprintf("%s/auth.json", accounts_slot_dir(&s, slot_cx)), `{"tokens":{"id_token":"eyJhbGciOiJub25lIn0.eyJjaGF0Z3B0X3BsYW5fdHlwZSI6InBsdXMifQ.sig","access_token":"eyJhbGciOiJub25lIn0.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9wbGFuX3R5cGUiOiJwcm8ifX0.sig","account_id":"acct-1"}}`)
	_ = accounts_refresh(&s)
	testing.expect_value(t, accounts_find(&s, cx_id).plan, "Plus")

	// Claude OAuth writer stores the profile plan instead of inventing Max.
	slot_oa := accounts_new_slot(&s, .Claude)
	oa_id := strings.clone(slot_oa.id)
	tok := Accounts_OAuth_Token{
		access = "a", refresh = "r", email = "oauth@test.dev", expires_in = 3600,
		subscription_type = "pro", organization_type = "claude_pro", plan_display_name = "Pro",
	}
	testing.expect(t, accounts_oauth_store_credential(.Claude, accounts_slot_dir(&s, slot_oa), tok))
	_ = accounts_refresh(&s)
	testing.expect_value(t, accounts_find(&s, oa_id).plan, "Pro")
	creds := at_read(fmt.tprintf("%s/.credentials.json", accounts_slot_dir(&s, accounts_find(&s, oa_id))))
	testing.expect(t, strings.contains(creds, `"subscriptionType":"pro"`) && !strings.contains(creds, `"subscriptionType":"max"`), creds)

	// Plan survives save/load and is part of the client event.
	testing.expect(t, accounts_save(&s))
	n: Accounts_Store
	n.home = s.home
	accounts_load(&n, s.dir)
	defer {accounts_clear(&n); delete(n.accounts); delete(n.dir)}
	testing.expect_value(t, accounts_find(&n, cx_id).plan, "Plus")
	ev := accounts_build_event(&s)
	testing.expect(t, strings.contains(ev, `"plan":"Ultra"`) && strings.contains(ev, `"plan":"Plus"`), ev)
}

@(test)
test_accounts_plan_probes_parsers_and_autoactivation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Antigravity: paidTier wins over the free currentTier shell.
	testing.expect_value(t, accounts_antigravity_plan_from_json(transmute([]u8)string(`{"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"},"currentTier":{"id":"standard-tier","name":"Antigravity"}}`)), "Pro")
	testing.expect_value(t, accounts_antigravity_plan_from_json(transmute([]u8)string(`{"currentTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}`)), "Ultra")
	testing.expect_value(t, accounts_antigravity_plan_from_json(transmute([]u8)string(`{"currentTier":{"id":"standard-tier","name":"Antigravity"}}`)), "Free")
	testing.expect_value(t, accounts_antigravity_tier_label("Google AI Plus", "g1-plus-tier"), "Plus")

	// Muse Code mint response: only email and short plan label are kept.
	me, mp := accounts_muse_plan_from_json(transmute([]u8)string(`{"is_subs_active":true,"require_payment":false,"subs_tier_name":"Muse Code Everyday Usage","user_email":"muse@example.com","inference_key":"must-not-matter"}`))
	testing.expect_value(t, me, "muse@example.com")
	testing.expect_value(t, mp, "Everyday")
	me2, mp2 := accounts_muse_plan_from_json(transmute([]u8)string(`{"is_subs_active":false,"subs_tier_name":"Muse Code Everyday Usage","user_email":"off@example.com"}`))
	testing.expect_value(t, me2, "off@example.com")
	testing.expect_value(t, mp2, "")
	testing.expect_value(t, accounts_muse_tier_label("Muse Code Pro Plan"), "Pro")
	testing.expect_value(t, accounts_muse_tier_label("Muse Code Max Usage"), "Max")

	s: Accounts_Store
	dir := at_store(&s, "autoactivate")
	defer at_free(&s, dir)

	// Antigravity token from an OAuth sign-in, with no active selection in accounts.json.
	at_write(fmt.tprintf("%s/logins/gemini/gemini-11/antigravity-oauth-token", s.dir), `{"token":{"access_token":"fake-agy-access","token_type":"Bearer","refresh_token":"fake-agy-refresh","expiry":"2027-01-01T00:00:00Z","expires_in":3600},"auth_method":"consumer","id_token_email":"agy@example.com"}`)
	append(&s.accounts, Account{id = strings.clone("gemini-11"), provider = .Antigravity, name = strings.clone("Antigravity account 1")})

	// Muse: active points at a blank account while another slot has a login.
	at_write(fmt.tprintf("%s/logins/muse/muse-blank/config/muse/auth.json", s.dir), `{"providers":{"meta":{"access_token":""}}}`)
	at_write(fmt.tprintf("%s/logins/muse/muse-13/config/muse/auth.json", s.dir), `{"providers":{"meta":{"api_base_url":"https://api.meta.ai/v1","mechanism":"oauth","access_token":"fake-muse-token"}}}`)
	append(&s.accounts, Account{id = strings.clone("muse-blank"), provider = .Muse, name = strings.clone("Muse Code account 1")})
	append(&s.accounts, Account{id = strings.clone("muse-13"), provider = .Muse, name = strings.clone("Muse Code account 2")})
	replace_str(&s.active[.Muse], "muse-blank")

	testing.expect(t, accounts_refresh(&s))
	agy := accounts_find(&s, "gemini-11")
	testing.expect(t, agy != nil && agy.has_login && agy.name == "agy@example.com", "Antigravity login and email read")
	testing.expect_value(t, s.active[.Antigravity], "gemini-11")
	muse := accounts_find(&s, "muse-13")
	testing.expect(t, muse != nil && muse.has_login, "Muse slot login read")
	testing.expect_value(t, s.active[.Muse], "muse-13")
}

@(test)
test_accounts_row_labels_and_status_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, account_provider_label(.EN, .Claude), "Claude Code")
	testing.expect_value(t, account_provider_label(.EN, .Antigravity), "Antigravity")
	testing.expect_value(t, account_provider_label(.EN, .OpenCode), "OpenCode Go")
	testing.expect_value(t, account_provider_label(.ES, .OpenCode), "OpenCode Go")
	testing.expect_value(t, account_provider_label(.EN, .Muse), "Muse Code")
	testing.expect_value(t, account_provider_label(.EN, .MiniMax), "MiniMax Code")

	s: Accounts_Store
	dir := at_store(&s, "rowstatus")
	defer at_free(&s, dir)
	a := Account{id = "muse-1", provider = .Muse, name = "muse@example.com", has_login = true, plan = "Everyday"}
	now := LT_NOW
	// "In use" is drawn as a badge; the status line carries only extra detail.
	testing.expect_value(t, accounts_row_status(.EN, &s, &a, true, now), "")
	a.limited_until = now + 3600
	st := accounts_row_status(.EN, &s, &a, true, now)
	testing.expect(t, strings.has_prefix(st, "Limited until ") && !strings.contains(st, "In use"), st)
	a.limited_until = 0
	a.has_login = false
	testing.expect_value(t, accounts_row_status(.EN, &s, &a, false, now), "Not signed in")
	testing.expect_value(t, accounts_row_status(.EN, &s, &a, false, now, "muse-1", "ABCD-EFGH"), "Waiting for sign-in… · code ABCD-EFGH")
}
