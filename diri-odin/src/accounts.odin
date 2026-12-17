package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "core:sync"

// ── Accounts: several logins per agent, switched for every session ──────────
// Same model as Diri 1.0 (diri/ACCOUNTS.md, PR #394): one shared conversation home per agent
// (~/.claude, ~/.codex), so a switch moves no history and every session keeps its conversation id.
// - Claude Code: each extra account owns a private credential store directory, passed to the CLI
//   as CLAUDE_SECURESTORAGE_CONFIG_DIR (Claude names its Keychain item after that path). The
//   default login needs no store. No token is ever copied.
// - Codex: each account keeps its auth.json in a private slot; the active one is swapped into
//   ~/.codex/auth.json (Codex reads it once per launch). Switching away first saves the live file
//   back to its own slot when it still belongs to that account (Codex refreshes tokens in place).
// - Antigravity (agy): the same slot per login for antigravity-oauth-token, swapping the live file.
// - Grok: the same slot per login for auth.json (GROK_HOME during `grok login`), swapping
//   ~/.grok/auth.json so Grok chats and terminals use the chosen OAuth login.
// Odin starts a fresh CLI process per chat turn, so switching the active account moves every open
// session on its next turn; paused sessions of that agent continue at once.
//
// The daemon owns the catalog (accounts.json beside state.json, 0600) and the slots
// (logins/<agent>/<id>, 0700). Credentials are never read into responses, logs or argv. Tests set
// `Accounts_Store.home` to a scratch HOME.

// Every agent whose logins Diri can keep and switch. Claude Code, Codex and Antigravity grow a native
// provider here; Grok is an ACP agent in Diri's chat catalog, but its CLI's OAuth login is the
// same auth.json-per-home shape, so Accounts can keep several Grok logins too.
Account_Provider :: enum {
	Claude,
	Codex,
	Antigravity,
	Grok,
	OpenCode,
	Muse,
	MiniMax,
}

account_provider_name :: proc(p: Account_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Antigravity: return "gemini" // stable key for accounts.json and login slots
	case .Grok:   return "grok"
	case .OpenCode: return "opencode"
	case .Muse:   return "muse"
	case .MiniMax: return "minimax"
	}
	return "claude"
}

account_provider_from :: proc(s: string) -> (Account_Provider, bool) {
	switch s {
	case "claude": return .Claude, true
	case "codex":  return .Codex, true
	case "gemini": return .Antigravity, true
	case "grok":   return .Grok, true
	case "opencode": return .OpenCode, true
	case "muse":   return .Muse, true
	case "minimax": return .MiniMax, true
	}
	return .Claude, false
}

// The login group an Agent_Provider's turns use; ACP agents other than Grok have no Diri logins.
account_provider_from_agent :: proc(p: Agent_Provider) -> (Account_Provider, bool) {
	#partial switch p {
	case .Claude: return .Claude, true
	case .Codex:  return .Codex, true
	case .Antigravity: return .Antigravity, true
	}
	return .Claude, false
}

// Native provider for a login group, for host assignment and remote credential sync. ACP agents
// (including Grok) are not part of the remote sync path.
account_provider_to_agent :: proc(p: Account_Provider) -> (Agent_Provider, bool) {
	#partial switch p {
	case .Claude: return .Claude, true
	case .Codex:  return .Codex, true
	case .Antigravity: return .Antigravity, true
	}
	return .Acp, false
}

// Which account group an ACP agent's model ID uses. Only agents with Diri-managed logins.
account_provider_for_model_id :: proc(model_id: string) -> (Account_Provider, bool) {
	base, _ := acp_model_split(model_id)
	switch base {
	case "acp:grok-build": return .Grok, true
	case "acp:opencode":   return .OpenCode, true
	case "acp:muse":       return .Muse, true
	case "acp:minimax":    return .MiniMax, true
	}
	return .Claude, false
}

Account :: struct {
	id:            string,
	provider:      Account_Provider,
	name:          string, // the login's email when known
	plan:          string, // the subscription plan shown as a tag (Pro, Plus, Max...)
	builtin:       bool,   // Claude: the login Claude uses with no store of its own
	limited_until: i64,    // unix; the account hit a limit that resets then
	ident:         string, // Codex: the account id the slot's auth.json names; Grok: user id/email (not secret)
	has_login:     bool,
	store:         string, // a login store this account reads in place (Diri 1.0's slot); "" = its own slot
	diri1_id:      string, // the Diri 1.0 profile it came from (diri1_accounts.odin)
	named:         bool,   // the name was chosen (in 1.0): sign-ins never rename it to the email
	probe_after:   time.Tick, // in-memory: when a failed plan probe may retry (never persisted)
}

HOST_ACCOUNT_OWN :: "host"

Host_Account_Assign :: struct {
	host:     string,
	provider: Account_Provider,
	account:  string, // account id, or HOST_ACCOUNT_OWN = use the host's own login
}

Accounts_Store :: struct {
	dir:          string, // where accounts.json and logins/ live
	accounts:     [dynamic]Account,
	active:       [Account_Provider]string,
	host_assigns: [dynamic]Host_Account_Assign,
	rotate:       bool,
	loaded:       bool,
	next_seq:     int,
	home:         string, // tests: a scratch HOME ("" = $HOME)
	diri1_done:   [dynamic]string, // Diri 1.0 profiles already brought over (never again, even if removed)
}

g_accounts: Accounts_Store
accounts_home :: proc(s: ^Accounts_Store) -> string {
	if len(s.home) > 0 do return s.home
	when ODIN_TEST {
		return fmt.tprintf("%s/fake-home", diri_data_dir(context.temp_allocator)) // never the person's own
	}
	return os.get_env("HOME", context.temp_allocator)
}

accounts_find :: proc(s: ^Accounts_Store, id: string) -> ^Account {
	if len(id) == 0 do return nil
	for &a in s.accounts do if a.id == id do return &a
	return nil
}

accounts_count :: proc(s: ^Accounts_Store, p: Account_Provider) -> int {
	n := 0
	for &a in s.accounts do if a.provider == p do n += 1
	return n
}

accounts_slot_dir :: proc(s: ^Accounts_Store, a: ^Account, allocator := context.temp_allocator) -> string {
	if len(a.store) > 0 do return strings.clone(a.store, allocator) // read in place, never written
	return accounts_own_slot_dir(s, a, allocator)
}

// Where Odin itself writes this account's login.
accounts_own_slot_dir :: proc(s: ^Accounts_Store, a: ^Account, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/logins/%s/%s", s.dir, account_provider_name(a.provider), a.id, allocator = allocator)
}

// Antigravity accounts run `agy` with ANTIGRAVITY_APP_DATA_DIR at their slot and file token
// storage forced on, so the CLI's own login (Keychain on macOS) is never read or overwritten.
// Non-auth data (conversations, brain, history) is linked to the usual app data folder once so
// every account and the CLI keep sharing it. Best effort: a platform without symlinks simply
// keeps the slot's own data folder.
accounts_prepare_antigravity_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .Antigravity || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	acc_mkdirs(slot)
	home := accounts_home(s)
	main := fmt.tprintf("%s/.gemini/antigravity-cli", home)
	acc_mkdirs(main)
	for d in ([7]string{"brain", "conversations", "annotations", "cache", "log", "mcp", "implicit"}) do acc_mkdirs(fmt.tprintf("%s/%s", main, d))
	shared := [12]string{
		"brain", "conversations", "annotations", "cache", "log", "mcp", "implicit",
		"history.jsonl", "conversation_summaries.db", "jetski_state.pbtxt", "settings.json", "installation_id",
	}
	for name in shared {
		dst := fmt.tprintf("%s/%s", slot, name)
		if _, err := os.lstat(dst, context.temp_allocator); err == nil do continue
		_ = os.symlink(fmt.tprintf("%s/%s", main, name), dst)
	}
}

// Writes an Antigravity token into `slot_dir` (0600), creating the folder.
accounts_gemini_write_slot_token :: proc(slot_dir: string, data: []u8) -> bool {
	acc_mkdirs(slot_dir)
	return acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", slot_dir), data)
}

// Writes a token into an account's own slot (0600), creating the slot folder.
accounts_gemini_store_slot_token :: proc(s: ^Accounts_Store, a: ^Account, data: []u8) -> bool {
	if a == nil || a.provider != .Antigravity do return false
	dir := accounts_slot_dir(s, a)
	ok := accounts_gemini_write_slot_token(dir, data)
	if ok do accounts_prepare_antigravity_slot(s, a)
	return ok
}

// Writes a file below an account slot (0600), creating parent folders.
accounts_write_slot_file :: proc(dir, rel: string, data: []u8) -> bool {
	full := fmt.tprintf("%s/%s", dir, rel)
	if i := strings.last_index_byte(full, '/'); i > 0 do acc_mkdirs(full[:i])
	return acc_write_private(full, data)
}

accounts_write_slot_text :: proc(dir, rel, text: string) -> bool {
	return accounts_write_slot_file(dir, rel, transmute([]u8)text)
}

// Links the shared, non-secret entries of a CLI's config folder into an account slot,
// skipping files that hold a login.
@(private = "file")
acc_link_shared_entries :: proc(slot, main: string, skip: []string, ensure_dirs: []string) {
	acc_mkdirs(slot)
	acc_mkdirs(main)
	for d in ensure_dirs do acc_mkdirs(fmt.tprintf("%s/%s", main, d))
	entries, err := os.read_all_directory_by_path(main, context.temp_allocator)
	if err != nil do return
	for e in entries {
		skip_it := false
		for s in skip {
			if e.name == s || strings.has_suffix(e.name, ".lock") {
				skip_it = true
				break
			}
		}
		if skip_it do continue
		dst := fmt.tprintf("%s/%s", slot, e.name)
		if _, lerr := os.lstat(dst, context.temp_allocator); lerr == nil do continue
		_ = os.symlink(e.fullpath, dst)
	}
}

// Claude: CLAUDE_CONFIG_DIR is the slot; its projects/settings/history stay shared.
accounts_prepare_claude_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .Claude || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	main := fmt.tprintf("%s/.claude", accounts_home(s))
	acc_link_shared_entries(slot, main, {".credentials.json", ".claude.json"}, {"projects", "todos", "shell-snapshots"})
}

// Codex: CODEX_HOME is the slot; auth.json stays in the slot while sessions/config are shared.
accounts_prepare_codex_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .Codex || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	main := fmt.tprintf("%s/.codex", accounts_home(s))
	acc_link_shared_entries(slot, main, {"auth.json", "auth.json.lock"}, {"sessions", "log"})
}

// OpenCode: XDG_DATA_HOME is <slot>/data; its per-account DB lives in opencode/, while
// snapshots/shell logs stay shared with the main data folder.
accounts_prepare_opencode_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .OpenCode || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	main := fmt.tprintf("%s/.local/share/opencode", accounts_home(s))
	acc_link_shared_entries(fmt.tprintf("%s/data/opencode", slot), main, {"opencode.db", "opencode.db-wal", "opencode.db-shm", "auth.json"}, {"log", "shell", "snapshot", "tool-output", "repos"})
}

// Muse Code: XDG_CONFIG_HOME is <slot>/config; auth.json is per account, settings shared.
accounts_prepare_muse_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .Muse || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	main := fmt.tprintf("%s/.config/muse", accounts_home(s))
	acc_link_shared_entries(fmt.tprintf("%s/config/muse", slot), main, {"auth.json"}, {})
}

accounts_prepare_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil do return
	#partial switch a.provider {
	case .Claude: accounts_prepare_claude_slot(s, a)
	case .Codex: accounts_prepare_codex_slot(s, a)
	case .Antigravity: accounts_prepare_antigravity_slot(s, a)
	case .OpenCode: accounts_prepare_opencode_slot(s, a)
	case .Muse: accounts_prepare_muse_slot(s, a)
	case .MiniMax: accounts_prepare_minimax_slot(s, a)
	}
}

// MiniMax Code: MINIMAX_DATA_DIR is the slot (its auth lives under auth/prod/en/mcode-public);
// config, sessions and skills stay linked to the CLI's usual folder.
accounts_prepare_minimax_slot :: proc(s: ^Accounts_Store, a: ^Account) {
	if a == nil || a.provider != .MiniMax || len(a.store) > 0 do return
	slot := accounts_own_slot_dir(s, a)
	main := fmt.tprintf("%s/.minimax", accounts_home(s))
	acc_link_shared_entries(slot, main, {"auth", "cache", "run", "v2", ".config-state.json"}, {})
	main_v2 := fmt.tprintf("%s/v2", main)
	slot_v2 := fmt.tprintf("%s/v2", slot)
	acc_link_shared_entries(slot_v2, main_v2, {"sqlite", "runtime-owner-leases", "mcode", "plugin-data"}, {"sessions", "observability", "appearance-cache", "plugin-cache", "plugin-hook-cache", "migration"})
}

// New blank account in its own slot, without importing or copying any CLI login.
accounts_new_slot :: proc(s: ^Accounts_Store, p: Account_Provider) -> ^Account {
	n := accounts_count(s, p) + 1
	label: string
	#partial switch p {
	case .Claude: label = fmt.tprintf("Claude account %d", n)
	case .Codex:  label = fmt.tprintf("Codex account %d", n)
	case .Antigravity: label = fmt.tprintf("Antigravity account %d", n)
	case .Grok:   label = fmt.tprintf("Grok account %d", n)
	case .OpenCode: label = fmt.tprintf("OpenCode Go account %d", n)
	case .Muse:   label = fmt.tprintf("Muse Code account %d", n)
	case .MiniMax: label = fmt.tprintf("MiniMax Code account %d", n)
	}
	a := acc_new(s, p, label)
	acc_mkdirs(accounts_slot_dir(s, a))
	accounts_prepare_slot(s, a)
	return a
}

@(private = "file")
acc_mkdirs :: proc(path: string) {
	// Every level we create is owner-only.
	parts := strings.split(path, "/", context.temp_allocator)
	cur := ""
	for p, i in parts {
		if i == 0 && len(p) == 0 do continue
		cur = i == 0 ? p : fmt.tprintf("%s/%s", cur, p) // "C:" on Windows, "" before a leading slash
		if !os.exists(cur) do diri_posix_mkdir_0700(strings.clone_to_cstring(cur, context.temp_allocator))
	}
}

@(private = "file")
acc_read_regular :: proc(path: string, max_bytes := 1 << 20) -> ([]u8, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil do return nil, false
	if fi.type != .Regular || fi.size > i64(max_bytes) do return nil, false // no symlinks, nothing odd
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return nil, false
	return data, true
}

@(private = "file")
acc_write_private :: proc(path: string, data: []u8) -> bool {
	if fi, err := os.lstat(path, context.temp_allocator); err == nil && fi.type == .Symlink do return false
	return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(data), i32(len(data))) == 0
}

// ── Identity (no secrets leave these procs) ──────────────────────────────────

@(private = "file")
acc_b64url :: proc(s: string) -> []u8 {
	out := make([dynamic]u8, 0, len(s) * 3 / 4 + 3, context.temp_allocator)
	acc: u32 = 0
	bits: u32 = 0
	for c in transmute([]u8)s {
		v: u32
		switch c {
		case 'A' ..= 'Z': v = u32(c - 'A')
		case 'a' ..= 'z': v = u32(c - 'a') + 26
		case '0' ..= '9': v = u32(c - '0') + 52
		case '-', '+':    v = 62
		case '_', '/':    v = 63
		case:             continue
		}
		acc = acc << 6 | v
		bits += 6
		if bits >= 8 {
			bits -= 8
			append(&out, u8(acc >> bits))
		}
	}
	return out[:]
}

// Codex auth.json: the account id and the email its ID token names.
accounts_codex_identity :: proc(data: []u8) -> (account_id, email: string) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	tv, has := root["tokens"]
	if !has do return
	tok, is_t := tv.(json.Object)
	if !is_t do return
	account_id = json_obj_str(tok, "account_id", "")
	idt := json_obj_str(tok, "id_token", "")
	parts := strings.split(idt, ".", context.temp_allocator)
	if len(parts) >= 2 {
		pv, perr := json.parse(acc_b64url(parts[1]), allocator = context.temp_allocator)
		if perr == .None {
			if po, is_o := pv.(json.Object); is_o {
				email = json_obj_str(po, "email", "")
				if len(email) == 0 {
					if pr, has_pr := po["https://api.openai.com/profile"]; has_pr {
						if pro, is_pro := pr.(json.Object); is_pro do email = json_obj_str(pro, "email", "")
					}
				}
			}
		}
	}
	return
}

// Claude's account record (`oauthAccount.emailAddress`) in a .claude.json.
accounts_claude_email :: proc(path: string) -> (email: string, signed_in: bool) {
	data, ok := acc_read_regular(path, 8 << 20)
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	ov, has := root["oauthAccount"]
	if !has do return
	oo, is_oo := ov.(json.Object)
	if !is_oo do return
	return json_obj_str(oo, "emailAddress", ""), true
}

// Antigravity (agy) antigravity-oauth-token: the email its ID token names (not secret).
accounts_gemini_email :: proc(data: []u8) -> string {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, ok := val.(json.Object)
	if !ok do return ""
	return json_obj_str(root, "id_token_email", "")
}

// Reads an Antigravity account slot's token file, promoting one written by `env HOME=<slot> agy login`.
accounts_gemini_slot_token :: proc(s: ^Accounts_Store, a: ^Account) -> ([]u8, bool) {
	dir := accounts_slot_dir(s, a)
	direct := fmt.tprintf("%s/antigravity-oauth-token", dir)
	if data, ok := acc_read_regular(direct); ok do return data, true
	nested := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", dir)
	if data, ok := acc_read_regular(nested); ok {
		own := accounts_own_slot_dir(s, a)
		acc_mkdirs(own)
		_ = acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", own), data)
		return data, true
	}
	return nil, false
}

// Claude's file-based login in a slot: `.credentials.json` with `claudeAiOauth.accessToken`.
accounts_claude_slot_email :: proc(s: ^Accounts_Store, a: ^Account) -> (email: string, signed_in: bool) {
	dir := accounts_slot_dir(s, a)
	email, signed_in = accounts_claude_email(fmt.tprintf("%s/.claude.json", dir))
	if data, ok := acc_read_regular(fmt.tprintf("%s/.credentials.json", dir)); ok {
		val, err := json.parse(data, allocator = context.temp_allocator)
		if err == .None {
			if root, is_o := val.(json.Object); is_o {
				if oa, has := root["claudeAiOauth"]; has {
					if oo, is_oo := oa.(json.Object); is_oo && len(json_obj_str(oo, "accessToken", "")) > 0 {
						signed_in = true
						if len(email) == 0 {
							if lv, has_l := oo["loginEmail"]; has_l {
								if ls, is_s := lv.(json.String); is_s do email = string(ls)
							}
						}
					}
				}
			}
		}
	}
	return
}

// OpenCode's account slot: `<slot>/data/opencode` is XDG_DATA_HOME's opencode folder.
accounts_opencode_slot_identity :: proc(s: ^Accounts_Store, a: ^Account) -> (email: string, has: bool) {
	dir := accounts_slot_dir(s, a)
	if _, ok := acc_read_regular(fmt.tprintf("%s/profile.json", dir)); ok {
		data, _ := acc_read_regular(fmt.tprintf("%s/profile.json", dir))
		val, err := json.parse(data, allocator = context.temp_allocator)
		if err == .None {
			if o, is_o := val.(json.Object); is_o do email = strings.clone(json_obj_str(o, "email", ""))
		}
	}
	if fi, err := os.stat(fmt.tprintf("%s/data/opencode/opencode.db", dir), context.temp_allocator); err == nil && fi.type == .Regular do has = true
	if _, ok := acc_read_regular(fmt.tprintf("%s/data/opencode/auth.json", dir)); ok do has = true
	return
}

// Muse Code's account slot: `<slot>/config/muse/auth.json` with providers.meta.access_token.
accounts_muse_slot_identity :: proc(s: ^Accounts_Store, a: ^Account) -> (email: string, has: bool) {
	dir := accounts_slot_dir(s, a)
	data, ok := acc_read_regular(fmt.tprintf("%s/config/muse/auth.json", dir))
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	if pv, has_p := root["providers"]; has_p {
		if po, is_po := pv.(json.Object); is_po {
			if mv, has_m := po["meta"]; has_m {
				if mo, is_mo := mv.(json.Object); is_mo {
					has = len(json_obj_str(mo, "access_token", "")) > 0
					email = strings.clone(json_obj_str(mo, "user_email", ""))
				}
			}
		}
	}
	return
}

// MiniMax Code's account slot: `auth/prod/en/mcode-public/{auth.json,auth-state.json}`.
accounts_minimax_slot_identity :: proc(s: ^Accounts_Store, a: ^Account) -> (email: string, has: bool) {
	dir := accounts_slot_dir(s, a)
	core := fmt.tprintf("%s/auth/prod/en/mcode-public", dir)
	data, ok := acc_read_regular(fmt.tprintf("%s/auth.json", core))
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	rv, has_records := root["records"]
	if !has_records do return
	records, is_rec := rv.(json.Object)
	if !is_rec do return
	state_status := ""
	state_gen := -1
	if sd, sok := acc_read_regular(fmt.tprintf("%s/auth-state.json", core)); sok {
		if sv, serr := json.parse(sd, allocator = context.temp_allocator); serr == .None {
			if so, is_so := sv.(json.Object); is_so {
				state_status = json_obj_str(so, "status", "")
				state_gen = json_obj_int(so, "generation", -1)
			}
		}
	}
	if state_status != "authenticated" && state_status != "expired" do return
	for _, rec_v in records {
		rec, is_ro := rec_v.(json.Object)
		if !is_ro do continue
		if json_obj_str(rec, "clientId", "") != "mcode-public" do continue
		if len(json_obj_str(rec, "accessToken", "")) == 0 do continue
		if json_obj_int(rec, "generation", -1) != state_gen do continue
		has = true
		break
	}
	if !has do return
	if pd, pok := acc_read_regular(fmt.tprintf("%s/profile.json", dir)); pok {
		if pv, perr := json.parse(pd, allocator = context.temp_allocator); perr == .None {
			if po, is_po := pv.(json.Object); is_po do email = strings.clone(json_obj_str(po, "email", ""))
		}
	}
	return
}

// Grok auth.json: `{scope: {key, auth_mode, user_id, email, ...}}` (or one credential in an
// older file). Only the email and user id are returned, never the token in `key`.
accounts_grok_identity :: proc(data: []u8) -> (email, ident: string, ok: bool) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	if len(json_obj_str(root, "key", "")) > 0 {
		return json_obj_str(root, "email", ""), json_obj_str(root, "user_id", ""), true
	}
	for _, v in root {
		o, is_oo := v.(json.Object)
		if !is_oo do continue
		if len(json_obj_str(o, "key", "")) == 0 do continue
		ok = true
		if em := json_obj_str(o, "email", ""); len(em) > 0 do email = em
		if id := json_obj_str(o, "user_id", ""); len(id) > 0 do ident = id
		if len(email) > 0 do break
	}
	if len(ident) == 0 do ident = email
	return
}

// Reads a Grok account slot's auth.json, promoting one written under the slot's HOME.
accounts_grok_slot_auth :: proc(s: ^Accounts_Store, a: ^Account) -> ([]u8, bool) {
	dir := accounts_slot_dir(s, a)
	if data, ok := acc_read_regular(fmt.tprintf("%s/auth.json", dir)); ok do return data, true
	nested := fmt.tprintf("%s/.grok/auth.json", dir)
	if data, ok := acc_read_regular(nested); ok {
		own := accounts_own_slot_dir(s, a)
		acc_mkdirs(own)
		_ = acc_write_private(fmt.tprintf("%s/auth.json", own), data)
		return data, true
	}
	return nil, false
}

// Turns provider plan ids into the short tag shown beside an account name.
accounts_plan_label :: proc(raw: string) -> string {
	t := strings.trim_space(raw)
	if len(t) == 0 do return ""
	low := strings.to_lower(t, context.temp_allocator)
	switch low {
	case "claude_pro", "pro":                    return "Pro"
	case "claude_max", "max":                    return "Max"
	case "claude_team", "team":                  return "Team"
	case "claude_enterprise", "enterprise":      return "Enterprise"
	case "claude_free", "free":                  return "Free"
	case "claude_ultra", "ultra":                return "Ultra"
	case "chatgpt_plus", "plus":                 return "Plus"
	case "chatgpt_business", "business":         return "Business"
	case "edu", "education":                     return "Edu"
	case "premium":                              return "Premium"
	case "supergrok", "super_grok":              return "Super Grok"
	case "supergrok_heavy", "heavy":             return "Heavy"
	case "go":                                   return "Go"
	case "coding plan", "coding_plan":           return "Coding Plan"
	case "default_claude_max_20x":               return "Ultra"
	case "default_claude_max_5x":                return "Max"
	case "default_claude_ai":                    return "Pro"
	}
	return t
}

accounts_claude_oauth_plan :: proc(oo: json.Object) -> string {
	for key in ([?]string{"planDisplayName", "subscriptionType", "organizationType", "seatTier"}) {
		v := json_obj_str(oo, key, "")
		if len(v) > 0 do return accounts_plan_label(v)
	}
	if v := json_obj_str(oo, "organizationRateLimitTier", ""); len(v) > 0 do return accounts_plan_label(v)
	return ""
}

accounts_claude_json_plan :: proc(path: string) -> string {
	data, ok := acc_read_regular(path, 8 << 20)
	if !ok do return ""
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	ov, has := root["oauthAccount"]
	if !has do return ""
	oo, is_oo := ov.(json.Object)
	if !is_oo do return ""
	return accounts_claude_oauth_plan(oo)
}

accounts_claude_creds_plan :: proc(path: string) -> string {
	data, ok := acc_read_regular(path)
	if !ok do return ""
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	ov, has := root["claudeAiOauth"]
	if !has do return ""
	oo, is_oo := ov.(json.Object)
	if !is_oo do return ""
	for key in ([?]string{"subscriptionType", "rateLimitTier"}) {
		v := json_obj_str(oo, key, "")
		if len(v) > 0 do return accounts_plan_label(v)
	}
	return ""
}

accounts_claude_slot_plan :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	dir := accounts_slot_dir(s, a)
	plan := accounts_claude_json_plan(fmt.tprintf("%s/.claude.json", dir))
	if len(plan) == 0 do plan = accounts_claude_creds_plan(fmt.tprintf("%s/.credentials.json", dir))
	return plan
}

accounts_codex_plan :: proc(data: []u8) -> string {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, is_o := val.(json.Object)
	if !is_o do return ""
	tv, has := root["tokens"]
	if !has do return ""
	toks, is_t := tv.(json.Object)
	if !is_t do return ""
	for key in ([?]string{"id_token", "access_token"}) {
		o, ok := accounts_oauth_jwt_claims(json_obj_str(toks, key, ""))
		if !ok do continue
		plan := json_obj_str(o, "chatgpt_plan_type", "")
		if len(plan) == 0 do plan = json_obj_str(o, "plan_type", "")
		if len(plan) == 0 do plan = json_obj_str(o, "planType", "")
		if len(plan) == 0 {
			if av, has_a := o["https://api.openai.com/auth"]; has_a {
				if ao, is_ao := av.(json.Object); is_ao {
					plan = json_obj_str(ao, "chatgpt_plan_type", "")
					if len(plan) == 0 do plan = json_obj_str(ao, "plan_type", "")
				}
			}
		}
		if len(plan) > 0 {
			label := accounts_plan_label(plan)
			if len(label) > 0 do return label
		}
	}
	return ""
}

accounts_grok_plan_probe :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	when ODIN_TEST do return ""
	bin := cli_find_bin("grok", wait_shell = true)
	if len(bin) == 0 do return ""
	env := []string{fmt.tprintf("GROK_AUTH_PATH=%s/auth.json", accounts_slot_dir(s, a))}
	text, ok := models_run_capture({bin, "about"}, "", diri_ensure_data_dir(), filepath.dir(bin), 5 * time.Second, env)
	if !ok || len(text) == 0 do return ""
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if !strings.has_prefix(line, "Subscription Tier") do continue
		val := strings.trim_space(line[len("Subscription Tier"):])
		if len(val) > 0 do return accounts_plan_label(val)
	}
	return ""
}

// Antigravity's subscription plan comes from Cloud Code's loadCodeAssist (`paidTier` /
// `currentTier`). Only the public tier label is kept.
ACCOUNTS_PLAN_PROBE_RETRY_S :: 5 * 60

@(private = "file")
acc_probe_due :: proc(a: ^Account) -> bool {
	if a.probe_after == {} do return true
	return time.duration_seconds(time.tick_since(a.probe_after)) >= f64(ACCOUNTS_PLAN_PROBE_RETRY_S)
}

accounts_antigravity_tier_label :: proc(name, id: string) -> string {
	hay := strings.to_lower(fmt.tprintf("%s %s", name, id), context.temp_allocator)
	if len(strings.trim_space(hay)) == 0 do return ""
	switch {
	case strings.contains(hay, "ultra"): return "Ultra"
	case strings.contains(hay, "pro"):   return "Pro"
	case strings.contains(hay, "plus"):  return "Plus"
	case strings.contains(hay, "free"):  return "Free"
	}
	n := strings.trim_space(name)
	low := strings.to_lower(n, context.temp_allocator)
	if low == "antigravity" || strings.has_prefix(low, "antigravity ") || strings.contains(low, "standard-tier") do return "Free"
	return accounts_plan_label(n)
}

accounts_antigravity_plan_from_json :: proc(data: []u8) -> string {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, ok := val.(json.Object)
	if !ok do return ""
	paid_name, paid_id := "", ""
	if pv, has := root["paidTier"]; has {
		if po, is_o := pv.(json.Object); is_o {
			paid_name = json_obj_str(po, "name", "")
			paid_id = json_obj_str(po, "id", "")
		}
	}
	cur_name, cur_id := "", ""
	if cv, has := root["currentTier"]; has {
		if co, is_o := cv.(json.Object); is_o {
			cur_name = json_obj_str(co, "name", "")
			cur_id = json_obj_str(co, "id", "")
		}
	}
	paid := accounts_antigravity_tier_label(paid_name, paid_id)
	cur := accounts_antigravity_tier_label(cur_name, cur_id)
	// Prefer a paid tier over the free shell currentTier often reports.
	if len(paid) > 0 && paid != "Free" do return paid
	if len(cur) > 0 && cur != "Free" do return cur
	if len(paid) > 0 do return paid
	return cur
}

accounts_antigravity_token_parse :: proc(data: []u8) -> (info: Accounts_OAuth_Token, auth_method, id_token_email: string, ok: bool) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	auth_method = strings.clone(json_obj_str(root, "auth_method", "consumer"))
	id_token_email = strings.clone(json_obj_str(root, "id_token_email", ""))
	tv, has := root["token"]
	if !has do return
	to, is_t := tv.(json.Object)
	if !is_t do return
	access := json_obj_str(to, "access_token", "")
	refresh := json_obj_str(to, "refresh_token", "")
	if len(access) == 0 && len(refresh) == 0 do return
	info.access = strings.clone(access)
	info.refresh = strings.clone(refresh)
	info.token_type = strings.clone(json_obj_str(to, "token_type", "Bearer"))
	info.token_type = len(info.token_type) > 0 ? info.token_type : "Bearer"
	info.expires_in = json_obj_int(to, "expires_in", 3600)
	ok = true
	return
}

@(private = "file")
accounts_antigravity_token_json :: proc(tok: Accounts_OAuth_Token, auth_method, id_token_email: string, now_unix: i64) -> string {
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
	fmt.sbprintf(&sb, `,"expires_in":%d`, tok.expires_in)
	strings.write_string(&sb, `},"auth_method":`)
	json_write_str(&sb, len(auth_method) > 0 ? auth_method : "consumer")
	strings.write_string(&sb, `,"id_token_email":`)
	json_write_str(&sb, id_token_email)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
accounts_antigravity_refresh :: proc(tok: ^Accounts_OAuth_Token) -> bool {
	if len(tok.refresh) == 0 do return false
	cfg, ok := accounts_oauth_config(.Antigravity)
	if !ok do return false
	fields := []string{
		"client_id", cfg.client_id,
		"client_secret", cfg.client_secret,
		"refresh_token", tok.refresh,
		"grant_type", "refresh_token",
	}
	status, o, parsed := oa_post_fields(cfg, cfg.token_url, fields)
	if !parsed || status < 200 || status >= 300 do return false
	access := oa_json_token_value(o, {"access_token", "accessToken"})
	if len(access) == 0 do return false
	refresh := oa_json_token_value(o, {"refresh_token", "refreshToken"})
	tok.access = strings.clone(access)
	if len(refresh) > 0 {
		delete(tok.refresh)
		tok.refresh = strings.clone(refresh)
	}
	exp := oa_json_int(o, "expires_in", 3600)
	if exp <= 0 do exp = 3600
	tok.expires_in = exp
	return true
}

@(private = "file")
accounts_antigravity_save_token :: proc(s: ^Accounts_Store, a: ^Account, tok: Accounts_OAuth_Token, auth_method, id_email: string, now: i64) {
	if len(a.store) > 0 || len(tok.access) == 0 do return
	updated := accounts_antigravity_token_json(tok, auth_method, id_email, now)
	_ = accounts_gemini_store_slot_token(s, a, transmute([]u8)updated)
}

@(private = "file")
accounts_antigravity_plan_probe :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	when ODIN_TEST do return ""
	data, ok := accounts_gemini_slot_token(s, a)
	if !ok do return ""
	tok, auth_method, id_email, parsed := accounts_antigravity_token_parse(data)
	if !parsed do return ""
	defer {
		delete(tok.access); delete(tok.refresh); delete(tok.token_type)
		delete(auth_method); delete(id_email)
	}
	now := diri_now_unix()
	// Refresh ahead of expiry; a 401 below also forces one refresh and retry.
	need_refresh := len(tok.access) == 0
	if !need_refresh {
		// The file's expiry is checked from the raw JSON (token.expiry).
		val, err := json.parse(data, allocator = context.temp_allocator)
		if err == .None {
			if root, is_o := val.(json.Object); is_o {
				if tv, has := root["token"]; has {
					if to, is_t := tv.(json.Object); is_t {
						exp_s := json_obj_str(to, "expiry", "")
						if exp_unix, ok_exp := usage_parse_rfc3339_unix(exp_s); ok_exp {
							if exp_unix <= now + 60 do need_refresh = true
						}
					}
				}
			}
		}
	}
	if need_refresh {
		if !accounts_antigravity_refresh(&tok) do return ""
		accounts_antigravity_save_token(s, a, tok, auth_method, id_email, now)
	}
	attempt := 0
	for {
		headers := []string{
			"Content-Type: application/json",
			"Accept: application/json",
			"User-Agent: antigravity",
			fmt.tprintf("Authorization: Bearer %s", tok.access),
		}
		plan := ""
		got_unauth := false
		for base in ([2]string{"https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"}) {
			url := fmt.tprintf("%s/v1internal:loadCodeAssist", base)
			r := mcpx_http("POST", url, headers[:], "{}", 10)
			status := r.status
			if status == 200 && len(r.body) > 0 {
				if p := accounts_antigravity_plan_from_json(transmute([]u8)r.body); len(p) > 0 do plan = p
			}
			mcpx_http_resp_destroy(&r)
			if len(plan) > 0 do break
			if status == 401 || status == 403 do got_unauth = true
		}
		if len(plan) > 0 do return plan
		if got_unauth && attempt == 0 && len(tok.refresh) > 0 {
			attempt += 1
			if accounts_antigravity_refresh(&tok) {
				accounts_antigravity_save_token(s, a, tok, auth_method, id_email, now)
				continue
			}
			return ""
		}
		return ""
	}
}

// Muse Code reports subscription plan and account email from the same endpoint the CLI uses to
// mint its inference key. Only the public email and plan label are kept; no key is stored.
accounts_muse_tier_label :: proc(raw: string) -> string {
	t := strings.trim_space(raw)
	if len(t) == 0 do return ""
	if strings.has_prefix(strings.to_lower(t, context.temp_allocator), "muse code ") do t = strings.trim_space(t[len("Muse Code "):])
	for suffix in ([3]string{" usage", " plan", " subscription"}) {
		if strings.has_suffix(strings.to_lower(t, context.temp_allocator), suffix) do t = strings.trim_space(t[:len(t) - len(suffix)])
	}
	low := strings.to_lower(t, context.temp_allocator)
	switch {
	case strings.contains(low, "everyday"):   return "Everyday"
	case strings.contains(low, "ultra"):      return "Ultra"
	case strings.contains(low, "pro"):        return "Pro"
	case strings.contains(low, "max"):        return "Max"
	case strings.contains(low, "plus"):       return "Plus"
	case strings.contains(low, "team"):       return "Team"
	case strings.contains(low, "enterprise"): return "Enterprise"
	}
	return accounts_plan_label(t)
}

accounts_muse_plan_from_json :: proc(data: []u8) -> (email, plan: string) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	email = json_obj_str(root, "user_email", "")
	active := true
	if av, has := root["is_subs_active"]; has {
		if ab, is_b := av.(json.Boolean); is_b do active = bool(ab)
	}
	payment := false
	if pv, has := root["require_payment"]; has {
		if pb, is_b := pv.(json.Boolean); is_b do payment = bool(pb)
	}
	if !active || payment do return
	plan = accounts_muse_tier_label(json_obj_str(root, "subs_tier_name", ""))
	return
}

@(private = "file")
accounts_muse_access_token :: proc(s: ^Accounts_Store, a: ^Account) -> (token: string, ok: bool) {
	data, read := acc_read_regular(fmt.tprintf("%s/config/muse/auth.json", accounts_slot_dir(s, a)))
	if !read do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	pv, has := root["providers"]
	if !has do return
	po, is_po := pv.(json.Object)
	if !is_po do return
	mv, has_m := po["meta"]
	if !has_m do return
	mo, is_mo := mv.(json.Object)
	if !is_mo do return
	tok := json_obj_str(mo, "access_token", "")
	if len(tok) == 0 do return
	return tok, true
}

@(private = "file")
accounts_muse_plan_probe :: proc(s: ^Accounts_Store, a: ^Account) -> (email, plan: string) {
	when ODIN_TEST do return "", ""
	tok, ok := accounts_muse_access_token(s, a)
	if !ok do return "", ""
	headers := []string{
		fmt.tprintf("Authorization: Bearer %s", tok),
		"x-api-version: 1.0.0",
		"Content-Type: application/json",
		"Accept: application/json",
	}
	r := mcpx_http("POST", "https://api.meta.ai/muse-code/key", headers, "{}", 10)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 || len(r.body) == 0 do return "", ""
	return accounts_muse_plan_from_json(transmute([]u8)r.body)
}

// Re-reads which accounts have a login and whose it is. Cheap: a few small files; network plan
// probes only run while a plan/identity is still missing and at most once per backoff window.
accounts_refresh :: proc(s: ^Accounts_Store) -> (changed: bool) {
	home := accounts_home(s)
	for &a in s.accounts {
		email := ""
		plan := ""
		has := false
		switch a.provider {
		case .Claude:
			if a.builtin {
				email, has = accounts_claude_email(fmt.tprintf("%s/.claude.json", home))
				plan = accounts_claude_json_plan(fmt.tprintf("%s/.claude.json", home))
			} else {
				email, has = accounts_claude_slot_email(s, &a)
				if !has && len(a.store) > 0 do email, has = diri1_claude_store_identity(a.store) // diri1_accounts.odin
				plan = accounts_claude_slot_plan(s, &a)
			}
		case .Codex:
			if data, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, &a))); ok {
				id, em := accounts_codex_identity(data)
				has = true
				email = em
				plan = accounts_codex_plan(data)
				if len(id) > 0 && id != a.ident {
					delete(a.ident)
					a.ident = strings.clone(id)
					changed = true
				}
			}
		case .Antigravity:
			if data, ok := accounts_gemini_slot_token(s, &a); ok {
				em := accounts_gemini_email(data)
				has = true
				email = em
				if len(em) > 0 && em != a.ident {
					delete(a.ident)
					a.ident = strings.clone(em)
					changed = true
				}
				if len(a.plan) == 0 && acc_probe_due(&a) {
					plan = accounts_antigravity_plan_probe(s, &a)
					a.probe_after = time.tick_now()
				}
			}
		case .Grok:
			if data, ok := accounts_grok_slot_auth(s, &a); ok {
				em, id, gok := accounts_grok_identity(data)
				if gok {
					has = true
					email = em
					if len(id) > 0 && id != a.ident {
						delete(a.ident)
						a.ident = strings.clone(id)
						changed = true
					}
				}
			}
			if has && len(a.plan) == 0 do plan = accounts_grok_plan_probe(s, &a)
		case .OpenCode:
			email, has = accounts_opencode_slot_identity(s, &a)
			if has do plan = "Go"
		case .Muse:
			email, has = accounts_muse_slot_identity(s, &a)
			if has && (len(a.plan) == 0 || (!a.named && !strings.contains(a.name, "@"))) && acc_probe_due(&a) {
				pemail, pplan := accounts_muse_plan_probe(s, &a)
				a.probe_after = time.tick_now()
				if len(pemail) > 0 do email = pemail
				if len(pplan) > 0 do plan = pplan
			}
		case .MiniMax:
			email, has = accounts_minimax_slot_identity(s, &a)
			if has do plan = "Coding Plan"
		}
		if has != a.has_login {a.has_login = has; changed = true}
		if len(email) > 0 && email != a.name && !a.named {
			delete(a.name)
			a.name = strings.clone(email)
			changed = true
		}
		if len(plan) > 0 && plan != a.plan {
			delete(a.plan)
			a.plan = strings.clone(plan)
			changed = true
		}
	}
	// A provider whose selected account has no login (or no selection at all) falls back to
	// the first signed-in account, so an existing login is never left unusable after import.
	for p in Account_Provider {
		cur := accounts_find(s, s.active[p])
		if cur != nil && cur.provider == p && cur.has_login do continue
		for &a in s.accounts {
			if a.provider != p || !a.has_login do continue
			replace_str(&s.active[p], a.id)
			changed = true
			break
		}
	}
	return
}

// ── Persistence ──────────────────────────────────────────────────────────────

accounts_write_json :: proc(sb: ^strings.Builder, s: ^Accounts_Store, for_clients: bool) {
	fmt.sbprintf(sb, "{{\"version\":1,\"rotate\":%v,\"active\":{{", s.rotate)
	first := true
	for p in Account_Provider {
		if len(s.active[p]) == 0 do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, account_provider_name(p))
		strings.write_byte(sb, ':')
		json_write_str(sb, s.active[p])
	}
	fmt.sbprintf(sb, "}},\"seq\":%d,\"accounts\":[", s.next_seq)
	for &a, i in s.accounts {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"id\":")
		json_write_str(sb, a.id)
		strings.write_string(sb, ",\"agent\":")
		json_write_str(sb, account_provider_name(a.provider))
		strings.write_string(sb, ",\"name\":")
		json_write_str(sb, a.name)
		if len(a.plan) > 0 {
			strings.write_string(sb, ",\"plan\":")
			json_write_str(sb, a.plan)
		}
		if a.builtin do strings.write_string(sb, ",\"builtin\":true")
		if a.limited_until > 0 do fmt.sbprintf(sb, ",\"limited_until\":%d", a.limited_until)
		if a.has_login do strings.write_string(sb, ",\"has_login\":true")
		if !for_clients && len(a.ident) > 0 {
			strings.write_string(sb, ",\"ident\":")
			json_write_str(sb, a.ident)
		}
		if !for_clients && len(a.store) > 0 {
			strings.write_string(sb, ",\"store\":")
			json_write_str(sb, a.store)
		}
		if len(a.diri1_id) > 0 {
			strings.write_string(sb, ",\"diri1\":")
			json_write_str(sb, a.diri1_id)
		}
		if a.named do strings.write_string(sb, ",\"named\":true")
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
	if len(s.host_assigns) > 0 {
		// Group by host into {"host": {"claude": "id", ...}}.
		seen := make([dynamic]string, 0, len(s.host_assigns), context.temp_allocator)
		for &ha in s.host_assigns {
			dup := false
			for sh in seen do if sh == ha.host { dup = true; break }
			if !dup do append(&seen, ha.host)
		}
		strings.write_string(sb, ",\"host_accounts\":{")
		for h, hi in seen {
			if hi > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, h)
			strings.write_string(sb, ":{")
			pf := true
			for &ha in s.host_assigns {
				if ha.host != h || len(ha.account) == 0 do continue
				if !pf do strings.write_byte(sb, ',')
				pf = false
				json_write_str(sb, account_provider_name(ha.provider))
				strings.write_byte(sb, ':')
				json_write_str(sb, ha.account)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, '}')
	}
	if !for_clients && len(s.diri1_done) > 0 {
		strings.write_string(sb, ",\"diri1_done\":[")
		for d, i in s.diri1_done {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, d)
		}
		strings.write_byte(sb, ']')
	}
	strings.write_byte(sb, '}')
}

accounts_clear :: proc(s: ^Accounts_Store) {
	for &a in s.accounts {
		delete(a.id); delete(a.name); delete(a.plan); delete(a.ident); delete(a.store); delete(a.diri1_id)
	}
	clear(&s.accounts)
	for d in s.diri1_done do delete(d)
	clear(&s.diri1_done)
	for &ha in s.host_assigns {
		delete(ha.host)
		delete(ha.account)
	}
	clear(&s.host_assigns)
	for p in Account_Provider {
		delete(s.active[p])
		s.active[p] = ""
	}
}

accounts_parse_obj :: proc(s: ^Accounts_Store, root: json.Object) {
	accounts_clear(s)
	s.rotate = json_obj_bool(root, "rotate", false)
	s.next_seq = json_obj_int(root, "seq", 0)
	if av, ok := root["active"]; ok {
		if ao, is_o := av.(json.Object); is_o {
			for p in Account_Provider do s.active[p] = strings.clone(json_obj_str(ao, account_provider_name(p), ""))
		}
	}
	if lv, ok := root["accounts"]; ok {
		if arr, is_a := lv.(json.Array); is_a {
			for item in arr {
				o, is_o := item.(json.Object)
				if !is_o do continue
				p, pok := acc_provider_from(json_obj_str(o, "agent", ""))
				id := json_obj_str(o, "id", "")
				if !pok || len(id) == 0 do continue
				append(&s.accounts, Account{
					id            = strings.clone(id),
					provider      = p,
					name          = strings.clone(json_obj_str(o, "name", "")),
					plan          = strings.clone(json_obj_str(o, "plan", "")),
					builtin       = json_obj_bool(o, "builtin", false),
					limited_until = json_obj_i64(o, "limited_until", 0),
					ident         = strings.clone(json_obj_str(o, "ident", "")),
					has_login     = json_obj_bool(o, "has_login", false),
					store         = strings.clone(json_obj_str(o, "store", "")),
					diri1_id      = strings.clone(json_obj_str(o, "diri1", "")),
					named         = json_obj_bool(o, "named", false),
				})
			}
		}
	}
	if dv, ok := root["diri1_done"]; ok {
		if arr, is_a := dv.(json.Array); is_a {
			for item in arr do if str, is_s := item.(json.String); is_s do append(&s.diri1_done, strings.clone(string(str)))
		}
	}
	if hv, ok := root["host_accounts"]; ok {
		if ho, is_o := hv.(json.Object); is_o {
			for hname, pmap in ho {
				if len(hname) == 0 || !remote_valid_target(hname) do continue
				po, is_po := pmap.(json.Object)
				if !is_po do continue
				for pname, aid_v in po {
					p, pok := acc_provider_from(pname)
					aid, is_s := aid_v.(json.String)
					if !pok || !is_s || len(aid) == 0 do continue
					append(&s.host_assigns, Host_Account_Assign{
						host     = strings.clone(hname),
						provider = p,
						account  = strings.clone(string(aid)),
					})
				}
			}
		}
	}
}

accounts_path :: proc(s: ^Accounts_Store) -> string {
	return fmt.tprintf("%s/accounts.json", s.dir)
}

accounts_load :: proc(s: ^Accounts_Store, dir: string) {
	delete(s.dir)
	s.dir = strings.clone(dir)
	s.loaded = true
	data, ok := acc_read_regular(accounts_path(s))
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	if root, is_o := val.(json.Object); is_o do accounts_parse_obj(s, root)
}

accounts_save :: proc(s: ^Accounts_Store) -> bool {
	if len(s.dir) == 0 do return false
	acc_mkdirs(s.dir)
	sb := strings.builder_make(context.temp_allocator)
	accounts_write_json(&sb, s, false)
	return acc_write_private(accounts_path(s), sb.buf[:])
}

// ── Adding, switching, rotating ──────────────────────────────────────────────

@(private = "file")
acc_new :: proc(s: ^Accounts_Store, p: Account_Provider, name: string, builtin := false) -> ^Account {
	s.next_seq += 1
	append(&s.accounts, Account{
		id       = builtin ? fmt.aprintf("%s-default", account_provider_name(p)) : fmt.aprintf("%s-%d", account_provider_name(p), s.next_seq),
		provider = p,
		name     = strings.clone(name),
		builtin  = builtin,
	})
	return &s.accounts[len(s.accounts) - 1]
}

accounts_new_entry :: proc(s: ^Accounts_Store, p: Account_Provider, name: string, builtin := false) -> ^Account {
	return acc_new(s, p, name, builtin)
}

// The command a sign-in tab runs for `a`. The login lands in Odin's own slot, so an account that
// read Diri 1.0's store in place stops pointing there.
accounts_signin_cmd :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	replace_str(&a.store, "")
	dir := accounts_own_slot_dir(s, a)
	acc_mkdirs(dir)
	if a.provider == .Claude && a.builtin do return "claude auth login"
	return accounts_signin_text(a.provider, dir)
}

Signin_Shell :: enum {
	Posix,
	PowerShell, // 5.1 and 7: what shell_argv (paths.odin) starts on Windows
}

SIGNIN_SHELL :: Signin_Shell.PowerShell when ODIN_OS == .Windows else Signin_Shell.Posix

// The line typed into the fallback sign-in tab's shell: the agent's own login, pointed at `dir`.
// PowerShell has no `env`, so there the variables are set around the login and put back, even
// after Ctrl+C. Antigravity also forces agy's file token storage and points it at the slot, so
// the CLI's own Keychain login is never touched.
accounts_signin_text :: proc(p: Account_Provider, dir: string, shell := SIGNIN_SHELL) -> string {
	Signin_Var :: struct {name: string, value: string} // value "" = the slot path
	vars: [3]Signin_Var
	nvars := 0
	login: string
	slot_path := dir
	#partial switch p {
	case .Claude:
		vars[0] = {"CLAUDE_SECURESTORAGE_CONFIG_DIR", ""}
		vars[1] = {"CLAUDE_CONFIG_DIR", ""}
		nvars, login = 2, "claude auth login"
	case .Codex:
		vars[0] = {"CODEX_HOME", ""}
		nvars, login = 1, "codex login"
	case .Antigravity:
		vars[0] = {"ANTIGRAVITY_APP_DATA_DIR", ""}
		vars[1] = {"AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1"}
		nvars, login = 2, "agy login"
	case .Grok:
		slot_path = fmt.tprintf("%s/auth.json", dir)
		vars[0] = {"GROK_AUTH_PATH", ""}
		nvars, login = 1, "grok login"
	case .OpenCode:
		slot_path = fmt.tprintf("%s/data", dir)
		vars[0] = {"XDG_DATA_HOME", ""}
		nvars, login = 1, "opencode auth login"
	case .Muse:
		slot_path = fmt.tprintf("%s/config", dir)
		vars[0] = {"XDG_CONFIG_HOME", ""}
		nvars, login = 1, "muse login"
	case .MiniMax:
		vars[0] = {"MINIMAX_DATA_DIR", ""}
		nvars, login = 1, "mcode login"
	case: return ""
	}
	val :: proc(v, dir: string) -> string {return len(v) > 0 ? v : dir}
	if shell == .PowerShell {
		ps_quote :: proc(s: string) -> string {
			q := strings.builder_make(context.temp_allocator)
			strings.write_byte(&q, '\'')
			for r in s {
				switch r {
				case '\'', '\u2018', '\u2019', '\u201a', '\u201b': strings.write_rune(&q, r)
				}
				strings.write_rune(&q, r)
			}
			strings.write_byte(&q, '\'')
			return strings.to_string(q)
		}
		list := strings.builder_make(context.temp_allocator)
		set := strings.builder_make(context.temp_allocator)
		for i in 0 ..< nvars {
			if i > 0 {
				strings.write_string(&list, ", ")
				strings.write_string(&set, "; ")
			}
			fmt.sbprintf(&list, "$env:%s", vars[i].name)
			fmt.sbprintf(&set, "$env:%s = %s", vars[i].name, ps_quote(val(vars[i].value, slot_path)))
		}
		return strings.concatenate({"$was = ", strings.to_string(list), "; try { ", strings.to_string(set), "; ", login, " } finally { ", strings.to_string(list), " = $was }"}, context.temp_allocator)
	}
	qdir, _ := strings.replace_all(slot_path, "'", `'\''`, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "env")
	for i in 0 ..< nvars {
		fmt.sbprintf(&sb, " %s='%s'", vars[i].name, val(vars[i].value, qdir))
	}
	fmt.sbprintf(&sb, " %s", login)
	return strings.to_string(sb)
}

// A new account waiting for its sign-in. The first one also records the login in use now, so
// there are two to choose from. Returns the account and the command its sign-in tab runs.
accounts_add :: proc(s: ^Accounts_Store, p: Account_Provider) -> (id: string, cmd: string, ok: bool) {
	home := accounts_home(s)
	if accounts_count(s, p) == 0 {
		#partial switch p {
		case .Claude:
			cur := acc_new(s, .Claude, "Default login", true)
			replace_str(&s.active[.Claude], cur.id)
		case .Codex:
			// Keep the login Codex uses now in a slot of its own.
			if data, rok := acc_read_regular(fmt.tprintf("%s/.codex/auth.json", home)); rok {
				cur := acc_new(s, .Codex, "Codex account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), data) {
					replace_str(&s.active[.Codex], cur.id)
				}
			}
		case .Antigravity:
			// Keep the login agy uses now in a slot of its own.
			if data, rok := acc_read_regular(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", home)); rok {
				cur := acc_new(s, .Antigravity, "Antigravity account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", dir), data) {
					replace_str(&s.active[.Antigravity], cur.id)
				}
			}
		case .Grok:
			// Keep the login grok uses now in a slot of its own.
			if data, rok := acc_read_regular(fmt.tprintf("%s/.grok/auth.json", home)); rok {
				cur := acc_new(s, .Grok, "Grok account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), data) {
					replace_str(&s.active[.Grok], cur.id)
				}
			}
		}
	}
	a := accounts_new_slot(s, p)
	_ = accounts_refresh(s)
	_ = accounts_save(s)
	return a.id, accounts_signin_text(p, accounts_slot_dir(s, a)), true
}

acc_provider_from :: proc(s: string) -> (Account_Provider, bool) {
	return account_provider_from(s)
}

replace_str :: proc(dst: ^string, v: string) {
	delete(dst^)
	dst^ = strings.clone(v)
}

accounts_remove :: proc(s: ^Accounts_Store, id: string) -> bool {
	for &a, i in s.accounts {
		if a.id != id do continue
		p := a.provider
		was_active := s.active[p] == id
		delete(a.id); delete(a.name); delete(a.plan); delete(a.ident); delete(a.store); delete(a.diri1_id)
		ordered_remove(&s.accounts, i)
		accounts_host_clear_account(s, id)
		if was_active {
			replace_str(&s.active[p], "")
			for &b in s.accounts {
				if b.provider == p && b.has_login {
					_ = accounts_activate(s, &b)
					break
				}
			}
		}
		_ = accounts_save(s)
		return true
	}
	return false
}

// Makes `to` the login every next turn of its agent uses.
accounts_activate :: proc(s: ^Accounts_Store, to: ^Account) -> bool {
	if to == nil || !to.has_login do return false
	p := to.provider
	if p == .Codex && len(to.store) > 0 {
		// Diri 1.0 imported Codex store: keep its live-file swap compatibility path.
		home := accounts_home(s)
		live := fmt.tprintf("%s/.codex/auth.json", home)
		cur_data, have_cur := acc_read_regular(live)
		if from := accounts_find(s, s.active[.Codex]); from != nil && from.id != to.id && have_cur {
			id, _ := accounts_codex_identity(cur_data)
			if len(from.ident) == 0 || id == from.ident {
				dir := accounts_own_slot_dir(s, from)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), cur_data) do replace_str(&from.store, "")
			}
		}
		src, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, to)))
		if !ok do return false
		acc_mkdirs(fmt.tprintf("%s/.codex", home))
		if have_cur {
			bdir := fmt.tprintf("%s/logins/codex", s.dir)
			acc_mkdirs(bdir)
			_ = acc_write_private(fmt.tprintf("%s/previous-auth.json", bdir), cur_data)
		}
		if !acc_write_private(live, src) do return false
	} else if p == .Codex {
		if _, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_own_slot_dir(s, to))); !ok do return false
		accounts_prepare_codex_slot(s, to)
	} else if p == .Antigravity {
		// Antigravity accounts keep their login in their own slot and run with that slot as
		// agy's app data dir; switching never touches the CLI's own login.
		if _, ok := accounts_gemini_slot_token(s, to); !ok do return false
		accounts_prepare_antigravity_slot(s, to)
	} else if p == .Grok {
		if _, ok := accounts_grok_slot_auth(s, to); !ok do return false
	} else if p == .OpenCode {
		accounts_prepare_opencode_slot(s, to)
		_, has := accounts_opencode_slot_identity(s, to)
		if !has do return false
	} else if p == .Muse {
		accounts_prepare_muse_slot(s, to)
		_, has := accounts_muse_slot_identity(s, to)
		if !has do return false
	} else if p == .MiniMax {
		accounts_prepare_minimax_slot(s, to)
		_, has := accounts_minimax_slot_identity(s, to)
		if !has do return false
	}
	replace_str(&s.active[p], to.id)
	_ = accounts_save(s)
	return true
}

// ── Per-host account assignments ─────────────────────────────────────────────

// Assigned account for (host, p): "" = follow this Mac, HOST_ACCOUNT_OWN = host's own login, else account id.
accounts_host_get :: proc(s: ^Accounts_Store, host: string, p: Agent_Provider) -> string {
	lp, ok := account_provider_from_agent(p)
	if !ok do return ""
	for &ha in s.host_assigns {
		if ha.host == host && ha.provider == lp do return ha.account
	}
	return ""
}

accounts_host_set :: proc(s: ^Accounts_Store, host: string, p: Agent_Provider, id: string) -> bool {
	lp, pok := account_provider_from_agent(p)
	if !pok || len(host) == 0 || !remote_valid_target(host) do return false
	if len(id) > 0 && id != HOST_ACCOUNT_OWN {
		a := accounts_find(s, id)
		if a == nil || a.provider != lp do return false
	}
	for &ha, i in s.host_assigns {
		if ha.host == host && ha.provider == lp {
			if len(id) == 0 {
				delete(ha.host)
				delete(ha.account)
				ordered_remove(&s.host_assigns, i)
			} else {
				replace_str(&ha.account, id)
			}
			_ = accounts_save(s)
			return true
		}
	}
	if len(id) == 0 do return true
	append(&s.host_assigns, Host_Account_Assign{
		host     = strings.clone(host),
		provider = lp,
		account  = strings.clone(id),
	})
	_ = accounts_save(s)
	return true
}

accounts_host_clear_account :: proc(s: ^Accounts_Store, id: string) {
	i := 0
	for i < len(s.host_assigns) {
		if s.host_assigns[i].account == id {
			delete(s.host_assigns[i].host)
			delete(s.host_assigns[i].account)
			ordered_remove(&s.host_assigns, i)
			continue
		}
		i += 1
	}
}

// Hosts explicitly assigned to `id` (temp allocator).
accounts_hosts_for_account :: proc(s: ^Accounts_Store, id: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	for &ha in s.host_assigns {
		if ha.account != id do continue
		dup := false
		for h in out do if h == ha.host { dup = true; break }
		if !dup do append(&out, ha.host)
	}
	return out[:]
}

// The next account of `p` after `after` (in list order, wrapping) that has a login and no limit.
accounts_next_free :: proc(s: ^Accounts_Store, p: Agent_Provider, after: string, now: i64) -> ^Account {
	lp, pok := account_provider_from_agent(p)
	if !pok do return nil
	n := len(s.accounts)
	start := 0
	for &a, i in s.accounts do if a.id == after do start = i + 1
	for k in 0 ..< n {
		a := &s.accounts[(start + k) % n]
		if a.provider != lp || a.id == after || !a.has_login do continue
		if a.limited_until > now do continue
		return a
	}
	return nil
}

// Which account a new turn of `p` uses; for Claude, points the CLI at that account's store.
// Returns the account id ("" = the agent's own login, no accounts set up).
accounts_apply_argv :: proc(s: ^Accounts_Store, p: Agent_Provider, argv: ^[dynamic]cstring) -> string {
	lp, pok := account_provider_from_agent(p)
	if !pok do return ""
	a := accounts_find(s, s.active[lp])
	if a == nil do return ""
	if a.provider == .Claude && !a.builtin {
		slot := accounts_slot_dir(s, a)
		if _, file_login := acc_read_regular(fmt.tprintf("%s/.credentials.json", slot)); file_login {
			accounts_prepare_claude_slot(s, a)
			env := fmt.tprintf("CLAUDE_CONFIG_DIR=%s", slot)
			inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring(env, context.temp_allocator), strings.clone_to_cstring(fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", slot), context.temp_allocator))
		} else {
			env := fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", slot)
			inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring(env, context.temp_allocator))
		}
	} else if a.provider == .Codex {
		if len(a.store) == 0 {
			accounts_prepare_codex_slot(s, a)
			env := fmt.tprintf("CODEX_HOME=%s", accounts_slot_dir(s, a))
			inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring(env, context.temp_allocator))
		}
	} else if a.provider == .Antigravity {
		_, _ = accounts_gemini_slot_token(s, a) // promote a nested CLI slot token before launch
		accounts_prepare_antigravity_slot(s, a)
		slot := fmt.tprintf("ANTIGRAVITY_APP_DATA_DIR=%s", accounts_slot_dir(s, a))
		inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1", context.temp_allocator), strings.clone_to_cstring(slot, context.temp_allocator))
	}
	return a.id
}

// Applies the active account of an ACP agent (Grok, OpenCode, Muse Code, MiniMax Code) by pointing its CLI at
// the account slot's config/auth location; the CLI's own login stays untouched as the fallback.
accounts_apply_acp_argv :: proc(s: ^Accounts_Store, model_id: string, argv: ^[dynamic]cstring) -> string {
	lp, ok := account_provider_for_model_id(model_id)
	if !ok do return ""
	a := accounts_find(s, s.active[lp])
	if a == nil || !a.has_login do return ""
	slot := accounts_slot_dir(s, a)
	kv := ""
	switch lp {
	case .Grok:
		if _, good := accounts_grok_slot_auth(s, a); !good do return ""
		kv = fmt.tprintf("GROK_AUTH_PATH=%s/auth.json", slot)
	case .OpenCode:
		accounts_prepare_opencode_slot(s, a)
		kv = fmt.tprintf("XDG_DATA_HOME=%s/data", slot)
	case .Muse:
		accounts_prepare_muse_slot(s, a)
		kv = fmt.tprintf("XDG_CONFIG_HOME=%s/config", slot)
	case .MiniMax:
		accounts_prepare_minimax_slot(s, a)
		kv = fmt.tprintf("MINIMAX_DATA_DIR=%s", slot)
	case .Claude, .Codex, .Antigravity:
		return ""
	}
	inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring(kv, context.temp_allocator))
	return a.id
}

// A turn on `account` hit its limit (reset 0 = unknown). Records it, and with rotation on picks the
// account the session continues on. Returns that account's name.
accounts_on_limit :: proc(s: ^Accounts_Store, p: Agent_Provider, account: string, reset, now: i64) -> (name: string, ok: bool) {
	lp, pok := account_provider_from_agent(p)
	if !s.loaded || !pok || len(account) == 0 do return
	a := accounts_find(s, account)
	if a == nil || a.provider != lp do return
	a.limited_until = reset > now ? reset : now + LIMIT_UNKNOWN_RETRY
	defer _ = accounts_save(s)
	if !s.rotate do return
	// Another session already moved this agent to a free account: follow it.
	if cur := accounts_find(s, s.active[lp]); cur != nil && cur.id != account && cur.has_login && cur.limited_until <= now {
		return cur.name, true
	}
	next := accounts_next_free(s, p, account, now)
	if next == nil || !accounts_activate(s, next) do return
	return next.name, true
}

// ── Daemon wiring ────────────────────────────────────────────────────────────

accounts_daemon_boot :: proc(d: ^Daemon) {
	dir := d.state_path
	if i := strings.last_index_byte(dir, '/'); i > 0 do dir = dir[:i]
	accounts_load(&g_accounts, dir)
	if accounts_refresh(&g_accounts) do _ = accounts_save(&g_accounts)
	accounts_oauth_daemon_init()
}

accounts_build_event :: proc(s: ^Accounts_Store) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"accounts\",\"accounts\":")
	accounts_write_json(&sb, s, true)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

accounts_daemon_broadcast :: proc(d: ^Daemon) {
	daemon_broadcast_line(d, accounts_build_event(&g_accounts))
}

@(private = "file")
acc_send_oauth_event :: proc(client_fd: i32, id, url: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"account_oauth\",\"id\":")
	json_write_str(&sb, id)
	strings.write_string(&sb, ",\"url\":")
	json_write_str(&sb, url)
	strings.write_byte(&sb, '}')
	daemon_send_line(client_fd, strings.to_string(sb))
}

@(private = "file")
acc_send_signin_event :: proc(client_fd: i32, cmd: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"account_signin\",\"cmd\":")
	json_write_str(&sb, cmd)
	strings.write_byte(&sb, '}')
	daemon_send_line(client_fd, strings.to_string(sb))
}

// Starts the browser flow for an account that has no login yet; when it cannot start, falls
// back to the CLI's own sign-in pointed at that account's slot.
@(private = "file")
accounts_start_signin :: proc(s: ^Accounts_Store, client_fd: i32, a: ^Account) {
	if a == nil || a.has_login do return
	if _, has_oauth := accounts_oauth_config(a.provider); has_oauth {
		url, err := accounts_oauth_begin(s, a)
		if len(err) == 0 {
			if len(url) > 0 do acc_send_oauth_event(client_fd, a.id, url)
			return
		}
	}
	if cmd := accounts_signin_cmd(s, a); len(cmd) > 0 {
		_ = accounts_save(s)
		acc_send_signin_event(client_fd, cmd)
	}
}

accounts_daemon_on_limit :: proc(d: ^Daemon, p: Agent_Provider, account: string, reset, now: i64) -> (string, bool) {
	name, ok := accounts_on_limit(&g_accounts, p, account, reset, now)
	if len(account) > 0 do accounts_daemon_broadcast(d)
	return name, ok
}

// Client ops. True when `op` was an accounts op.
accounts_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> bool {
	s := &g_accounts
	switch op {
	case "accounts_get":
		_ = accounts_refresh(s)
		daemon_send_line(client_fd, accounts_build_event(s))
		return true
	case "accounts_refresh":
		if accounts_refresh(s) {
			_ = accounts_save(s)
			accounts_daemon_broadcast(d)
		}
		return true
	case "accounts_rotate":
		s.rotate = json_obj_bool(obj, "on", false)
		_ = accounts_save(s)
		accounts_daemon_broadcast(d)
		return true
	case "accounts_use":
		_ = accounts_refresh(s)
		if a := accounts_find(s, json_obj_str(obj, "id", "")); a != nil && accounts_activate(s, a) {
			if a.limited_until <= diri_now_unix() {
				if ap, aok := account_provider_to_agent(a.provider); aok do limit_daemon_resume_provider(d, ap)
			}
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_add":
		p, ok := acc_provider_from(json_obj_str(obj, "agent", ""))
		if !ok do return true
		// Antigravity signs in with OAuth in the browser, into Diri's own account slot. Only when
		// that can't start does it fall back to the CLI's own sign-in, also into that slot.
		if _, has_oauth := accounts_oauth_config(p); has_oauth {
			id, url, cmd, aok := accounts_oauth_add(s, p)
			if aok {
				if len(url) > 0 do acc_send_oauth_event(client_fd, id, url)
				else if len(cmd) > 0 do acc_send_signin_event(client_fd, cmd)
			}
			accounts_daemon_broadcast(d)
			return true
		}
		if _, cmd, aok := accounts_add(s, p); aok do acc_send_signin_event(client_fd, cmd)
		accounts_daemon_broadcast(d)
		return true
	case "accounts_signin": // sign in again to an account that has no login
		_ = accounts_refresh(s)
		if a := accounts_find(s, json_obj_str(obj, "id", "")); a != nil && !a.has_login {
			accounts_start_signin(s, client_fd, a)
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_import_diri1": // diri1_accounts.odin: once per Diri 1.0 profile
		if accounts_import_diri1_home(s, accounts_home(s)) > 0 do accounts_daemon_broadcast(d)
		return true
	case "accounts_remove":
		_ = accounts_remove(s, json_obj_str(obj, "id", ""))
		accounts_daemon_broadcast(d)
		return true
	case "accounts_host_set":
		host := strings.trim_space(json_obj_str(obj, "host", ""))
		p, pok := acc_provider_from(json_obj_str(obj, "agent", ""))
		ap, aok := account_provider_to_agent(p)
		id := strings.trim_space(json_obj_str(obj, "id", ""))
		if pok && aok && accounts_host_set(s, host, ap, id) {
			accounts_daemon_broadcast(d)
		}
		return true
	}
	return false
}

// ── App side: the daemon's catalog, as last sent ─────────────────────────────

Accounts_View :: struct {
	store:               Accounts_Store,
	version:             u64,
	pending_signin:      string, // a fallback sign-in command to open in a terminal tab
	pending_oauth_url:   string, // an OAuth page to open in the browser
	pending_oauth_id:    string,
	pending_oauth_code:  string,
	pending_oauth_prov:  string,
	oauth_error:         string,
}

g_accounts_view: Accounts_View
// Background model/limit probes read the catalog while the main thread applies daemon events.
g_accounts_view_mu: sync.Mutex

accounts_client_apply :: proc(obj: json.Object) -> bool {
	switch json_obj_str(obj, "ev", "") {
	case "accounts":
		if av, ok := obj["accounts"]; ok {
			if ao, is_o := av.(json.Object); is_o {
				sync.mutex_lock(&g_accounts_view_mu)
				replace_str(&g_accounts_view.store.dir, diri_data_dir(context.temp_allocator))
				accounts_parse_obj(&g_accounts_view.store, ao)
				g_accounts_view.version += 1
				sync.mutex_unlock(&g_accounts_view_mu)
				return true
			}
		}
	case "account_signin":
		replace_str(&g_accounts_view.pending_signin, json_obj_str(obj, "cmd", ""))
		return true
	case "account_oauth":
		replace_str(&g_accounts_view.pending_oauth_url, json_obj_str(obj, "url", ""))
		replace_str(&g_accounts_view.pending_oauth_id, json_obj_str(obj, "id", ""))
		replace_str(&g_accounts_view.pending_oauth_code, "")
		replace_str(&g_accounts_view.pending_oauth_prov, "")
		replace_str(&g_accounts_view.oauth_error, "")
		return true
	case "account_oauth_device":
		replace_str(&g_accounts_view.pending_oauth_url, json_obj_str(obj, "url", ""))
		replace_str(&g_accounts_view.pending_oauth_id, json_obj_str(obj, "id", ""))
		replace_str(&g_accounts_view.pending_oauth_code, json_obj_str(obj, "code", ""))
		replace_str(&g_accounts_view.pending_oauth_prov, json_obj_str(obj, "provider", ""))
		replace_str(&g_accounts_view.oauth_error, "")
		return true
	case "account_oauth_done":
		replace_str(&g_accounts_view.pending_oauth_url, "")
		replace_str(&g_accounts_view.pending_oauth_id, "")
		replace_str(&g_accounts_view.pending_oauth_code, "")
		replace_str(&g_accounts_view.pending_oauth_prov, "")
		replace_str(&g_accounts_view.oauth_error, json_obj_bool(obj, "ok", false) ? "" : json_obj_str(obj, "error", ""))
		return true
	}
	return false
}

accounts_view_active :: proc(p: Agent_Provider) -> string {
	lp, ok := account_provider_from_agent(p)
	if !ok do return ""
	return g_accounts_view.store.active[lp]
}

// Environment pairs for the active Diri account of `p`, for model probes run by the app
// process. Empty when no Diri account is active (the CLI's own login remains in use).
accounts_view_probe_env :: proc(p: Account_Provider, allocator := context.temp_allocator) -> []string {
	sync.mutex_lock(&g_accounts_view_mu)
	defer sync.mutex_unlock(&g_accounts_view_mu)
	s := &g_accounts_view.store
	a := accounts_find(s, s.active[p])
	if a == nil || !a.has_login do return nil
	slot := accounts_slot_dir(s, a)
	out := make([dynamic]string, 0, 3, allocator)
	switch p {
	case .Claude:
		if a.builtin do return nil
		if _, ok := acc_read_regular(fmt.tprintf("%s/.credentials.json", slot)); !ok do return nil
		append(&out, fmt.tprintf("CLAUDE_CONFIG_DIR=%s", slot), fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", slot))
	case .Codex:
		if len(a.store) == 0 do append(&out, fmt.tprintf("CODEX_HOME=%s", slot))
	case .Antigravity:
		append(&out, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1", fmt.tprintf("ANTIGRAVITY_APP_DATA_DIR=%s", slot))
	case .Grok:
		append(&out, fmt.tprintf("GROK_AUTH_PATH=%s/auth.json", slot))
	case .OpenCode:
		append(&out, fmt.tprintf("XDG_DATA_HOME=%s/data", slot))
	case .Muse:
		append(&out, fmt.tprintf("XDG_CONFIG_HOME=%s/config", slot))
	case .MiniMax:
		append(&out, fmt.tprintf("MINIMAX_DATA_DIR=%s", slot))
	}
	return out[:]
}

accounts_view_probe_env_acp :: proc(model_id: string, allocator := context.temp_allocator) -> []string {
	p, ok := account_provider_for_model_id(model_id)
	if !ok do return nil
	return accounts_view_probe_env(p, allocator)
}

// Per-account OpenCode data folders to scan for history, under `data_root`.
accounts_view_opencode_data_dirs :: proc(data_root: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	sync.mutex_lock(&g_accounts_view_mu)
	defer sync.mutex_unlock(&g_accounts_view_mu)
	for &a in g_accounts_view.store.accounts {
		if a.provider != .OpenCode || !a.has_login || len(a.id) == 0 do continue
		dir := fmt.tprintf("%s/logins/opencode/%s/data/opencode", data_root, a.id)
		if os.exists(dir) do append(&out, dir)
	}
	return out[:]
}

// The account a paused session of `p` could switch to now, if any.
accounts_view_next_free :: proc(p: Agent_Provider) -> ^Account {
	s := &g_accounts_view.store
	lp, ok := account_provider_from_agent(p)
	if !ok || accounts_count(s, lp) < 2 do return nil
	return accounts_next_free(s, p, s.active[lp], diri_now_unix())
}

@(private = "file")
acc_send :: proc(c: ^Daemon_Client, line: string) {
	_ = daemon_client_write_line(c, line)
}

accounts_client_use :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_use\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_add :: proc(c: ^Daemon_Client, p: Account_Provider) {
	acc_send(c, fmt.tprintf("{{\"op\":\"accounts_add\",\"agent\":\"%s\"}}", account_provider_name(p)))
}

accounts_client_remove :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_remove\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_signin :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_signin\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_import_diri1 :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_import_diri1\"}")
}

accounts_client_rotate :: proc(c: ^Daemon_Client, on: bool) {
	acc_send(c, fmt.tprintf("{{\"op\":\"accounts_rotate\",\"on\":%v}}", on))
}

accounts_client_refresh :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_refresh\"}")
}

accounts_client_get :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_get\"}")
}

accounts_client_host_set :: proc(c: ^Daemon_Client, host: string, p: Agent_Provider, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_host_set\",\"host\":")
	json_write_str(&sb, host)
	strings.write_string(&sb, ",\"agent\":")
	json_write_str(&sb, provider_name(p))
	strings.write_string(&sb, ",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}
