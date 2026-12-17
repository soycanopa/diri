package diri

// Native OAuth sign-in for Diri Accounts. Accounts own their credential in Diri's slot; the
// CLI's own login is never read, copied or overwritten, and remains the fallback when the
// browser flow cannot start. Supported flows:
//   - authorization code + PKCE on a loopback callback (Antigravity, Claude, Codex)
//   - device code (Grok, OpenCode, Muse Code)
// Each provider writes its CLI-compatible credential into the account slot; Diri launches the
// CLI with that slot isolated from the CLI's default login.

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

ACCOUNTS_OAUTH_TIMEOUT_MS :: 5 * 60 * 1000
ACCOUNTS_OAUTH_DEVICE_MAX_S :: 15 * 60

Accounts_OAuth_Flow_Kind :: enum u8 {Auth_Code, Device_Code}

Accounts_OAuth_Config :: struct {
	provider:      Account_Provider,
	kind:          Accounts_OAuth_Flow_Kind,
	client_id:     string,
	client_secret: string,
	auth_url:      string,
	token_url:     string,
	device_url:    string,
	userinfo_url:  string,
	verify_base:   string,
	redirect_host: string,
	redirect_path: string,
	scopes:        string,
	token_json:    bool,
	device_pkce:   bool,
	fixed_port:    int,
	fallback_port: int,
	extra_auth:    []string,
	extra_token:   []string,
	extra_device:  []string,
	headers:       []string,
}

@(private = "file")
OA_AGY_SCOPES :: "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/aicode"
@(private = "file")
OA_CLAUDE_SCOPES :: "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"
@(private = "file")
OA_CODEX_SCOPES :: "openid profile email offline_access api.connectors.read api.connectors.invoke"
@(private = "file")
OA_GROK_SCOPES :: "openid email offline_access grok-cli:access"

@(private = "file")
oa_agy_extra_auth := [?]string{"access_type", "offline", "prompt", "consent"}
@(private = "file")
oa_claude_extra_auth := [?]string{"code", "true"}
@(private = "file")
oa_claude_headers := [?]string{"User-Agent: claude-cli/2.1.280 (external, cli)", "anthropic-beta: oauth-2025-04-20"}
@(private = "file")
oa_codex_extra_auth := [?]string{"id_token_add_organizations", "true", "codex_cli_simplified_flow", "true", "originator", "codex_cli_rs"}
@(private = "file")
oa_opencode_extra_device := [?]string{"supports_org_scope", "true"}
@(private = "file")
oa_minimax_extra_device := [?]string{"audience", "agent-backend"}

accounts_oauth_config :: proc(p: Account_Provider) -> (cfg: Accounts_OAuth_Config, ok: bool) {
	switch p {
	case .Antigravity:
		return Accounts_OAuth_Config{
			provider = .Antigravity, kind = .Auth_Code,
			client_id = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com",
			client_secret = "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",
			auth_url = "https://accounts.google.com/o/oauth2/v2/auth",
			token_url = "https://oauth2.googleapis.com/token",
			userinfo_url = "https://www.googleapis.com/oauth2/v1/userinfo?alt=json",
			redirect_host = "localhost", redirect_path = "/oauth-callback",
			scopes = OA_AGY_SCOPES,
			extra_auth = oa_agy_extra_auth[:],
		}, true
	case .Claude:
		return Accounts_OAuth_Config{
			provider = .Claude, kind = .Auth_Code,
			client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
			auth_url = "https://platform.claude.com/oauth/authorize",
			token_url = "https://platform.claude.com/v1/oauth/token",
			redirect_host = "localhost", redirect_path = "/callback",
			scopes = OA_CLAUDE_SCOPES, token_json = true,
			extra_auth = oa_claude_extra_auth[:], headers = oa_claude_headers[:],
		}, true
	case .Codex:
		return Accounts_OAuth_Config{
			provider = .Codex, kind = .Auth_Code,
			client_id = "app_EMoamEEZ73f0CkXaXp7hrann",
			auth_url = "https://auth.openai.com/oauth/authorize",
			token_url = "https://auth.openai.com/oauth/token",
			redirect_host = "127.0.0.1", redirect_path = "/auth/callback",
			scopes = OA_CODEX_SCOPES, fixed_port = 1455, fallback_port = 1457,
			extra_auth = oa_codex_extra_auth[:],
		}, true
	case .Grok:
		return Accounts_OAuth_Config{
			provider = .Grok, kind = .Device_Code,
			client_id = "b1a00492-073a-47ea-816f-4c329264a828",
			device_url = "https://auth.x.ai/oauth2/device/code",
			token_url = "https://auth.x.ai/oauth2/token",
			verify_base = "https://auth.x.ai",
			scopes = OA_GROK_SCOPES,
		}, true
	case .OpenCode:
		return Accounts_OAuth_Config{
			provider = .OpenCode, kind = .Device_Code,
			client_id = "opencode-cli",
			device_url = "https://opencode.ai/console/auth/device/code",
			token_url = "https://opencode.ai/console/auth/device/token",
			userinfo_url = "https://opencode.ai/console/api/user",
			verify_base = "https://opencode.ai",
			extra_device = oa_opencode_extra_device[:],
		}, true
	case .Muse:
		return Accounts_OAuth_Config{
			provider = .Muse, kind = .Device_Code,
			client_id = "1031625952748946",
			device_url = "https://auth.meta.com/oidc/device/authorization/",
			token_url = "https://auth.meta.com/oidc/device/token/",
			verify_base = "https://auth.meta.com",
		}, true
	case .MiniMax:
		return Accounts_OAuth_Config{
			provider = .MiniMax, kind = .Device_Code,
			client_id = "mcode-public",
			device_url = "https://account.minimax.io/oauth2/device/code",
			token_url = "https://account.minimax.io/oauth2/token",
			verify_base = "https://account.minimax.io",
			scopes = "agent.default",
			device_pkce = true,
			extra_device = oa_minimax_extra_device[:],
		}, true
	}
	return {}, false
}

accounts_oauth_provider_label :: proc(p: Account_Provider) -> string {
	switch p {
	case .Claude: return "Claude Code"
	case .Codex: return "Codex"
	case .Antigravity: return "Antigravity"
	case .Grok: return "Grok"
	case .OpenCode: return "OpenCode Go"
	case .Muse: return "Muse Code"
	case .MiniMax: return "MiniMax Code"
	}
	return "Provider"
}

// ── Small encoding / JSON helpers ───────────────────────────────────────────

@(private = "file")
oa_b64url :: proc(data: []u8, allocator := context.temp_allocator) -> string {
	return base64.encode(data, base64.ENC_URL_TABLE, allocator, {.No_Padding})
}

@(private = "file")
oa_random :: proc(n: int, allocator := context.temp_allocator) -> string {
	b := make([]u8, n, context.temp_allocator)
	crypto.rand_bytes(b)
	return oa_b64url(b, allocator)
}

oa_pkce :: proc(verifier: string) -> string {
	sum := hash.hash_string(.SHA256, verifier, context.temp_allocator)
	return oa_b64url(sum)
}

@(private = "file")
oa_b64url_decode :: proc(s: string, allocator := context.temp_allocator) -> ([]u8, bool) {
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
		case '=':         continue
		case:             return nil, false
		}
		acc = acc << 6 | v
		bits += 6
		if bits >= 8 {
			bits -= 8
			append(&out, u8(acc >> bits))
		}
	}
	return out[:], true
}

// Claims of a JWT payload, or nil when `token` is not a JWT.
accounts_oauth_jwt_claims :: proc(token: string) -> (json.Object, bool) {
	parts := strings.split(token, ".", context.temp_allocator)
	if len(parts) < 2 || len(parts[1]) == 0 do return nil, false
	raw, ok := oa_b64url_decode(parts[1], context.temp_allocator)
	if !ok do return nil, false
	v, err := json.parse(raw, allocator = context.temp_allocator)
	if err != .None do return nil, false
	o, is_o := v.(json.Object)
	return o, is_o
}

accounts_oauth_jwt_string :: proc(token, key: string) -> string {
	o, ok := accounts_oauth_jwt_claims(token)
	if !ok do return ""
	return json_obj_str(o, key, "")
}

oa_json_int :: proc(o: json.Object, key: string, fallback := 0) -> int {
	v, ok := o[key]
	if !ok do return fallback
	#partial switch x in v {
	case json.Integer: return int(x)
	case json.Float:   return int(x)
	case json.String:
		n := 0
		for i in 0 ..< len(string(x)) {
			c := string(x)[i]
			if c < '0' || c > '9' {
				n = 0
				break
			}
			n = n * 10 + int(c - '0')
		}
		return n > 0 ? n : fallback
	case:
	}
	return fallback
}

oa_json_token_value :: proc(o: json.Object, names: []string) -> string {
	for name in names {
		if v, ok := o[name]; ok {
			if s, is_s := v.(json.String); is_s && len(string(s)) > 0 do return string(s)
		}
	}
	for _, v in o {
		if nested, is_o := v.(json.Object); is_o {
			for name in names {
				if nv, ok := nested[name]; ok {
					if s, is_s := nv.(json.String); is_s && len(string(s)) > 0 do return string(s)
				}
			}
		}
	}
	return ""
}

@(private = "file")
oa_query_from_pairs :: proc(pairs: []string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i + 1 < len(pairs); i += 2 {
		if len(pairs[i]) == 0 || len(pairs[i + 1]) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '&')
		mcpx_form_escape(&sb, pairs[i])
		strings.write_byte(&sb, '=')
		mcpx_form_escape(&sb, pairs[i + 1])
	}
	return strings.to_string(sb)
}

@(private = "file")
oa_resolve_url :: proc(base, raw: string) -> string {
	if len(raw) == 0 do return ""
	if strings.has_prefix(raw, "https://") || strings.has_prefix(raw, "http://") do return strings.clone(raw)
	if len(base) == 0 do return ""
	slash := strings.has_prefix(raw, "/") ? "" : "/"
	return fmt.tprintf("%s%s%s", strings.trim_right(base, "/"), slash, raw)
}

// ── Flow state ───────────────────────────────────────────────────────────────

Accounts_OAuth_Flow :: struct {
	mu:           sync.Mutex,
	active:       bool,
	gen:          u64,
	lfd:          i32,
	wake_r:       i32,
	wake_w:       i32,
	started_ms:   i64,
	device_ready: bool,
	device_id:    string,
	device_prov:  Account_Provider,
	device_code:  string,
	device_url:   string,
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
oa_wake_daemon :: proc() {
	g := &g_acc_oauth
	if g.daemon_ready && g.daemon_w >= 0 do phone_wake_fd(g.daemon_w)
}

// ── HTTP token / device calls ───────────────────────────────────────────────

Accounts_OAuth_Token :: struct {
	access:            string,
	refresh:           string,
	token_type:        string,
	email:             string,
	id_token:          string,
	org_id:            string,
	expires_in:        int,
	subscription_type: string,
	organization_type: string,
	plan_display_name: string,
	rate_limit_tier:   string,
	seat_tier:         string,
}

Accounts_OAuth_Result_Kind :: enum u8 {Ok, Pending, Slow_Down, Denied, Expired, Failed}

Accounts_OAuth_Exchange_Result :: struct {
	kind:  Accounts_OAuth_Result_Kind,
	code:  string,
	token: Accounts_OAuth_Token,
}

oa_post_fields :: proc(cfg: Accounts_OAuth_Config, url: string, fields: []string) -> (status: int, o: json.Object, parsed: bool) {
	headers := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&headers, ..cfg.headers)
	body: string
	if cfg.token_json {
		append(&headers, "Content-Type: application/json", "Accept: application/json")
		sb := strings.builder_make(context.temp_allocator)
		strings.write_byte(&sb, '{')
		first := true
		for i := 0; i + 1 < len(fields); i += 2 {
			if len(fields[i]) == 0 do continue
			if !first do strings.write_byte(&sb, ',')
			first = false
			json_write_str(&sb, fields[i])
			strings.write_byte(&sb, ':')
			json_write_str(&sb, fields[i + 1])
		}
		strings.write_byte(&sb, '}')
		body = strings.to_string(sb)
	} else {
		append(&headers, "Content-Type: application/x-www-form-urlencoded", "Accept: application/json")
		body = oa_query_from_pairs(fields)
	}
	r := mcpx_http("POST", url, headers[:], body, 30)
	defer mcpx_http_resp_destroy(&r)
	status = r.status
	if len(r.body) == 0 do return
	v, err := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	if err != .None do return
	oo, is_o := v.(json.Object)
	return status, oo, is_o
}

@(private = "file")
oa_error_code :: proc(o: json.Object) -> string {
	if ev, has := o["error"]; has {
		#partial switch x in ev {
		case json.String: return string(x)
		case json.Object: return json_obj_str(x, "code", "")
		case:
		}
	}
	return json_obj_str(o, "code", "")
}

@(private = "file")
oa_result_from_answer :: proc(o: json.Object, status: int, parsed: bool, allow_pending: bool) -> Accounts_OAuth_Exchange_Result {
	if !parsed {
		return Accounts_OAuth_Exchange_Result{kind = .Failed, code = "transport"}
	}
	code := oa_error_code(o)
	if code == "authorization_pending" do return Accounts_OAuth_Exchange_Result{kind = .Pending}
	if code == "slow_down" do return Accounts_OAuth_Exchange_Result{kind = .Slow_Down}
	if code == "access_denied" || code == "denied" do return Accounts_OAuth_Exchange_Result{kind = .Denied}
	if code == "expired_token" || code == "expired" || code == "invalid_grant" do return Accounts_OAuth_Exchange_Result{kind = .Expired}
	status_field := strings.to_lower(strings.trim_space(json_obj_str(o, "status", "")))
	switch status_field {
	case "pending": return Accounts_OAuth_Exchange_Result{kind = .Pending}
	case "slow_down", "slowdown": return Accounts_OAuth_Exchange_Result{kind = .Slow_Down}
	case "denied", "access_denied": return Accounts_OAuth_Exchange_Result{kind = .Denied}
	case "expired", "expired_token": return Accounts_OAuth_Exchange_Result{kind = .Expired}
	case:
	}
	if status < 200 || status >= 300 {
		if !allow_pending {
			if status == 429 || status >= 500 do return Accounts_OAuth_Exchange_Result{kind = .Failed, code = "unavailable"}
		}
		return Accounts_OAuth_Exchange_Result{kind = .Failed, code = len(code) > 0 ? code : "http"}
	}
	access := oa_json_token_value(o, {"access_token", "accessToken", "key"})
	if len(access) == 0 {
		if allow_pending && len(status_field) > 0 {
			if status_field == "pending" do return Accounts_OAuth_Exchange_Result{kind = .Pending}
			return Accounts_OAuth_Exchange_Result{kind = .Failed, code = status_field}
		}
		return Accounts_OAuth_Exchange_Result{kind = .Failed, code = "invalid_response"}
	}
	tok := Accounts_OAuth_Token{
		access = strings.clone(access),
		refresh = strings.clone(oa_json_token_value(o, {"refresh_token", "refreshToken"})),
		token_type = strings.clone(json_obj_str(o, "token_type", "Bearer")),
		id_token = strings.clone(json_obj_str(o, "id_token", "")),
		org_id = strings.clone(json_obj_str(o, "org_id", "")),
		expires_in = oa_json_int(o, "expires_in", 3600),
		email = strings.clone(json_obj_str(o, "email", "")),
	}
	if tok.expires_in <= 0 do tok.expires_in = 3600
	return Accounts_OAuth_Exchange_Result{kind = .Ok, token = tok}
}

@(private = "file")
oa_exchange_fields :: proc(cfg: Accounts_OAuth_Config, fields: []string, allow_pending := false) -> Accounts_OAuth_Exchange_Result {
	status, o, parsed := oa_post_fields(cfg, cfg.token_url, fields)
	res := oa_result_from_answer(o, status, parsed, allow_pending)
	if res.kind != .Ok do return res
	return res
}

@(private = "file")
oa_userinfo_email :: proc(cfg: Accounts_OAuth_Config, tok: ^Accounts_OAuth_Token) {
	if len(tok.email) > 0 || len(cfg.userinfo_url) == 0 || len(tok.access) == 0 do return
	headers := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&headers, "Accept: application/json", fmt.tprintf("Authorization: Bearer %s", tok.access))
	r := mcpx_http("GET", cfg.userinfo_url, headers[:], "", 8)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 || len(r.body) == 0 do return
	v, err := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	if err != .None do return
	if o, is_o := v.(json.Object); is_o {
		tok.email = strings.clone(json_obj_str(o, "email", ""))
		if len(tok.email) == 0 {
			for _, val in o {
				if nested, is_n := val.(json.Object); is_n {
					if em := json_obj_str(nested, "email", ""); len(em) > 0 {
						tok.email = strings.clone(em)
						break
					}
				}
			}
		}
	}
}

@(private = "file")
oa_claude_profile :: proc(tok: ^Accounts_OAuth_Token) {
	if len(tok.access) == 0 do return
	headers := []string{
		"Accept: application/json",
		fmt.tprintf("Authorization: Bearer %s", tok.access),
		"User-Agent: claude-cli/2.1.280 (external, cli)",
		"anthropic-beta: oauth-2025-04-20",
	}
	r := mcpx_http("GET", "https://api.anthropic.com/api/oauth/profile", headers, "", 15)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 || len(r.body) == 0 do return
	v, err := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := v.(json.Object)
	if !is_o do return
	if av, has := root["account"]; has {
		if ao, is_ao := av.(json.Object); is_ao {
			if len(tok.email) == 0 {
				if em := json_obj_str(ao, "email", ""); len(em) > 0 do tok.email = strings.clone(em)
			}
		}
	}
	if ov, has := root["organization"]; has {
		if oo, is_oo := ov.(json.Object); is_oo {
			org_type := json_obj_str(oo, "organization_type", "")
			if len(org_type) > 0 do tok.organization_type = strings.clone(org_type)
			plan := json_obj_str(oo, "plan_display_name", "")
			if len(plan) > 0 do tok.plan_display_name = strings.clone(plan)
			rate := json_obj_str(oo, "rate_limit_tier", "")
			if len(rate) > 0 do tok.rate_limit_tier = strings.clone(rate)
			seat := json_obj_str(oo, "seat_tier", "")
			if len(seat) > 0 do tok.seat_tier = strings.clone(seat)
			switch strings.to_lower(org_type, context.temp_allocator) {
			case "claude_pro":        tok.subscription_type = strings.clone("pro")
			case "claude_max":        tok.subscription_type = strings.clone("max")
			case "claude_team":       tok.subscription_type = strings.clone("team")
			case "claude_enterprise": tok.subscription_type = strings.clone("enterprise")
			}
		}
	}
}

@(private = "file")
oa_fill_identity :: proc(cfg: Accounts_OAuth_Config, tok: ^Accounts_OAuth_Token) {
	if len(tok.email) == 0 && cfg.provider != .OpenCode {
		for token in ([?]string{tok.id_token, tok.access}) {
			if len(token) == 0 do continue
			o, ok := accounts_oauth_jwt_claims(token)
			if !ok do continue
			em := json_obj_str(o, "email", "")
			if len(em) == 0 {
				if pv, has := o["https://api.openai.com/profile"]; has {
					if po, is_o := pv.(json.Object); is_o do em = json_obj_str(po, "email", "")
				}
			}
			if len(em) > 0 {
				tok.email = strings.clone(em)
				break
			}
		}
	}
	oa_userinfo_email(cfg, tok)
}

@(private = "file")
oa_token_cleanup :: proc(tok: ^Accounts_OAuth_Token) {
	delete(tok.access); delete(tok.refresh); delete(tok.token_type); delete(tok.email); delete(tok.id_token); delete(tok.org_id)
	delete(tok.subscription_type); delete(tok.organization_type); delete(tok.plan_display_name); delete(tok.rate_limit_tier); delete(tok.seat_tier)
	tok^ = {}
}

// ── Credential files written into the account slot ─────────────────────────

accounts_oauth_token_json_agy :: proc(tok: Accounts_OAuth_Token, now_unix: i64) -> string {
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
	strings.write_string(&sb, `},"auth_method":"consumer","id_token_email":`)
	json_write_str(&sb, tok.email)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
oa_write_claude :: proc(slot: string, cfg: Accounts_OAuth_Config, tok: Accounts_OAuth_Token, now_unix: i64) -> bool {
	expires_ms := (now_unix + i64(tok.expires_in)) * 1000
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"claudeAiOauth":{"accessToken":`)
	json_write_str(&sb, tok.access)
	strings.write_string(&sb, `,"refreshToken":`)
	json_write_str(&sb, tok.refresh)
	fmt.sbprintf(&sb, `,"expiresAt":%d,"scopes":[`, expires_ms)
	scopes := strings.split(cfg.scopes, " ", context.temp_allocator)
	first := true
	for sc in scopes {
		if len(sc) == 0 do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, sc)
	}
	strings.write_byte(&sb, ']')
	if len(tok.subscription_type) > 0 {
		strings.write_string(&sb, `,"subscriptionType":`)
		json_write_str(&sb, tok.subscription_type)
	}
	if len(tok.rate_limit_tier) > 0 {
		strings.write_string(&sb, `,"rateLimitTier":`)
		json_write_str(&sb, tok.rate_limit_tier)
	}
	strings.write_string(&sb, `}}`)
	if !accounts_write_slot_text(slot, ".credentials.json", strings.to_string(sb)) do return false
	if len(tok.email) > 0 || len(tok.organization_type) > 0 || len(tok.plan_display_name) > 0 || len(tok.rate_limit_tier) > 0 || len(tok.seat_tier) > 0 {
		jsb := strings.builder_make(context.temp_allocator)
		strings.write_string(&jsb, `{"hasCompletedOnboarding":true,"oauthAccount":{`)
		first := true
		if len(tok.email) > 0 {
			strings.write_string(&jsb, `"emailAddress":`)
			json_write_str(&jsb, tok.email)
			first = false
		}
		if len(tok.organization_type) > 0 {
			if !first do strings.write_byte(&jsb, ',')
			strings.write_string(&jsb, `"organizationType":`)
			json_write_str(&jsb, tok.organization_type)
			first = false
		}
		if len(tok.plan_display_name) > 0 {
			if !first do strings.write_byte(&jsb, ',')
			strings.write_string(&jsb, `"planDisplayName":`)
			json_write_str(&jsb, tok.plan_display_name)
			first = false
		}
		if len(tok.rate_limit_tier) > 0 {
			if !first do strings.write_byte(&jsb, ',')
			strings.write_string(&jsb, `"organizationRateLimitTier":`)
			json_write_str(&jsb, tok.rate_limit_tier)
			first = false
		}
		if len(tok.seat_tier) > 0 {
			if !first do strings.write_byte(&jsb, ',')
			strings.write_string(&jsb, `"seatTier":`)
			json_write_str(&jsb, tok.seat_tier)
		}
		strings.write_string(&jsb, `}}`)
		_ = accounts_write_slot_text(slot, ".claude.json", strings.to_string(jsb))
	}
	return true
}

@(private = "file")
oa_write_codex :: proc(slot: string, tok: Accounts_OAuth_Token, now_unix: i64) -> bool {
	account_id := ""
	if o, ok := accounts_oauth_jwt_claims(tok.id_token); ok {
		account_id = json_obj_str(o, "chatgpt_account_id", "")
		if len(account_id) == 0 {
			if av, has := o["https://api.openai.com/auth"]; has {
				if ao, is_o := av.(json.Object); is_o do account_id = json_obj_str(ao, "chatgpt_account_id", "")
			}
		}
	}
	if len(account_id) == 0 && len(tok.access) > 0 {
		if o, ok := accounts_oauth_jwt_claims(tok.access); ok {
			if av, has := o["https://api.openai.com/auth"]; has {
				if ao, is_o := av.(json.Object); is_o do account_id = json_obj_str(ao, "chatgpt_account_id", "")
			}
		}
	}
	last_refresh, _ := time.time_to_rfc3339(time.unix(now_unix, 0), 0, false, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"id_token":`)
	json_write_str(&sb, tok.id_token)
	strings.write_string(&sb, `,"access_token":`)
	json_write_str(&sb, tok.access)
	strings.write_string(&sb, `,"refresh_token":`)
	json_write_str(&sb, tok.refresh)
	strings.write_string(&sb, `,"account_id":`)
	json_write_str(&sb, account_id)
	strings.write_string(&sb, `,"oauth_provenance":{"issuer":"https://auth.openai.com","client_id":"app_EMoamEEZ73f0CkXaXp7hrann"},"login_owner_id":`)
	json_write_str(&sb, oa_random(16))
	strings.write_string(&sb, `},"last_refresh":`)
	json_write_str(&sb, last_refresh)
	strings.write_byte(&sb, '}')
	return accounts_write_slot_text(slot, "auth.json", strings.to_string(sb))
}

@(private = "file")
oa_write_grok :: proc(slot: string, cfg: Accounts_OAuth_Config, tok: Accounts_OAuth_Token, now_unix: i64) -> bool {
	email, user_id, principal_id := tok.email, "", ""
	if len(tok.email) == 0 || len(tok.access) > 0 {
		for token in ([?]string{tok.access, tok.id_token}) {
			if len(token) == 0 do continue
			if o, ok := accounts_oauth_jwt_claims(token); ok {
				if len(email) == 0 do email = json_obj_str(o, "email", "")
				if len(user_id) == 0 do user_id = json_obj_str(o, "sub", "")
				if len(principal_id) == 0 do principal_id = json_obj_str(o, "sub", "")
			}
		}
	}
	if len(user_id) == 0 do user_id = email
	if len(principal_id) == 0 do principal_id = user_id
	expiry, _ := time.time_to_rfc3339(time.unix(now_unix + i64(tok.expires_in), 0), 0, true, context.temp_allocator)
	created, _ := time.time_to_rfc3339(time.unix(now_unix, 0), 0, true, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	json_write_str(&sb, fmt.tprintf("https://auth.x.ai::%s", cfg.client_id))
	strings.write_string(&sb, `:{"auth_mode":"oidc","create_time":`)
	json_write_str(&sb, created)
	strings.write_string(&sb, `,"expires_at":`)
	json_write_str(&sb, expiry)
	strings.write_string(&sb, `,"key":`)
	json_write_str(&sb, tok.access)
	strings.write_string(&sb, `,"oidc_client_id":`)
	json_write_str(&sb, cfg.client_id)
	strings.write_string(&sb, `,"oidc_issuer":"https://auth.x.ai","refresh_token":`)
	json_write_str(&sb, tok.refresh)
	strings.write_string(&sb, `,"email":`)
	json_write_str(&sb, email)
	strings.write_string(&sb, `,"user_id":`)
	json_write_str(&sb, user_id)
	strings.write_string(&sb, `,"principal_id":`)
	json_write_str(&sb, principal_id)
	strings.write_string(&sb, `,"principal_type":"User","coding_data_retention_opt_out":false,"team_zero_data_retention":false}}`)
	return accounts_write_slot_text(slot, "auth.json", strings.to_string(sb))
}

@(private = "file")
oa_write_opencode :: proc(slot: string, tok: Accounts_OAuth_Token, now_unix: i64) -> bool {
	expires_ms := (now_unix + i64(tok.expires_in)) * 1000
	email := tok.email
	if len(email) == 0 do email = "OpenCode account"
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"opencode":{"type":"oauth","access":`)
	json_write_str(&sb, tok.access)
	strings.write_string(&sb, `,"refresh":`)
	json_write_str(&sb, tok.refresh)
	fmt.sbprintf(&sb, `,"expires":%d`, expires_ms)
	strings.write_string(&sb, `,"metadata":{"email":`)
	json_write_str(&sb, email)
	strings.write_string(&sb, `,"server":"https://opencode.ai"`)
	if len(tok.org_id) > 0 {
		strings.write_string(&sb, `,"orgID":`)
		json_write_str(&sb, tok.org_id)
	}
	strings.write_string(&sb, `}}}`)
	if !accounts_write_slot_text(slot, "data/opencode/auth.json", strings.to_string(sb)) do return false
	psb := strings.builder_make(context.temp_allocator)
	strings.write_string(&psb, `{"email":`)
	json_write_str(&psb, email)
	strings.write_string(&psb, `,"org_id":`)
	json_write_str(&psb, tok.org_id)
	strings.write_string(&psb, `}`)
	_ = accounts_write_slot_text(slot, "profile.json", strings.to_string(psb))
	return true
}

@(private = "file")
oa_write_muse :: proc(slot: string, tok: Accounts_OAuth_Token) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"schema_version":2,"providers":{"meta":{"api_base_url":"https://api.meta.ai/v1","mechanism":"oauth","obtained_via":"device_code","storage":"file","access_token":`)
	json_write_str(&sb, tok.access)
	if len(tok.email) > 0 {
		strings.write_string(&sb, `,"user_email":`)
		json_write_str(&sb, tok.email)
	}
	strings.write_string(&sb, `}}}`)
	return accounts_write_slot_text(slot, "config/muse/auth.json", strings.to_string(sb))
}

@(private = "file")
oa_write_minimax :: proc(slot: string, tok: Accounts_OAuth_Token, now_unix: i64) -> bool {
	if len(tok.refresh) == 0 do return false
	auth_dir := fmt.tprintf("%s/auth", slot)
	auth_key_dir := auth_dir
	when ODIN_OS == .Windows {
		converted, _ := strings.replace_all(auth_dir, "/", "\\", context.temp_allocator)
		auth_key_dir = converted
	}
	seed := strings.builder_make(context.temp_allocator)
	strings.write_string(&seed, auth_key_dir)
	strings.write_byte(&seed, 0)
	strings.write_string(&seed, "mcode-public")
	account_key := oa_pkce(strings.to_string(seed))
	record_key := strings.builder_make(context.temp_allocator)
	strings.write_string(&record_key, "com.minimax.mcode.oauth.prod.en")
	strings.write_byte(&record_key, 0)
	strings.write_string(&record_key, account_key)
	expires_ms := (now_unix + i64(tok.expires_in)) * 1000
	login_epoch := oa_random(18)
	auth := strings.builder_make(context.temp_allocator)
	strings.write_string(&auth, `{"schemaVersion":1,"records":{`)
	json_write_str(&auth, strings.to_string(record_key))
	strings.write_string(&auth, `:{"schemaVersion":1,"accessToken":`)
	json_write_str(&auth, tok.access)
	strings.write_string(&auth, `,"refreshToken":`)
	json_write_str(&auth, tok.refresh)
	strings.write_string(&auth, `,"tokenType":"Bearer","clientId":"mcode-public","scopes":["agent.default"],"audience":"agent-backend",`)
	fmt.sbprintf(&auth, `"expiresAtMs":%d,"generation":1,"loginEpoch":`, expires_ms)
	json_write_str(&auth, login_epoch)
	strings.write_string(&auth, `}}}`)
	state := strings.builder_make(context.temp_allocator)
	strings.write_string(&state, `{"schemaVersion":2,"status":"authenticated","storeKind":"file","clientId":"mcode-public","scopes":["agent.default"],"audience":"agent-backend","buildEnv":"prod","region":"en","generation":1,`)
	fmt.sbprintf(&state, `"expiresAtMs":%d`, expires_ms)
	strings.write_string(&state, `}`)
	if !accounts_write_slot_text(slot, "auth/prod/en/mcode-public/auth.json", strings.to_string(auth)) do return false
	if !accounts_write_slot_text(slot, "auth/prod/en/mcode-public/auth-state.json", strings.to_string(state)) do return false
	if len(tok.email) > 0 {
		psb := strings.builder_make(context.temp_allocator)
		strings.write_string(&psb, `{"email":`)
		json_write_str(&psb, tok.email)
		strings.write_byte(&psb, '}')
		_ = accounts_write_slot_text(slot, "profile.json", strings.to_string(psb))
	}
	return true
}

accounts_oauth_store_credential :: proc(provider: Account_Provider, slot_dir: string, tok: Accounts_OAuth_Token) -> bool {
	cfg, ok := accounts_oauth_config(provider)
	if !ok do return false
	now := diri_now_unix()
	switch provider {
	case .Antigravity:
		data := accounts_oauth_token_json_agy(tok, now)
		return accounts_write_slot_text(slot_dir, "antigravity-oauth-token", data)
	case .Claude:
		return oa_write_claude(slot_dir, cfg, tok, now)
	case .Codex:
		return oa_write_codex(slot_dir, tok, now)
	case .Grok:
		return oa_write_grok(slot_dir, cfg, tok, now)
	case .OpenCode:
		return oa_write_opencode(slot_dir, tok, now)
	case .Muse:
		return oa_write_muse(slot_dir, tok)
	case .MiniMax:
		return oa_write_minimax(slot_dir, tok, now)
	}
	return false
}

// ── URLs and flow setup ─────────────────────────────────────────────────────

accounts_oauth_authorize_url :: proc(cfg: Accounts_OAuth_Config, verifier, state, redirect_uri: string) -> string {
	pairs := make([dynamic]string, 0, 24, context.temp_allocator)
	append(&pairs, "response_type", "code", "client_id", cfg.client_id, "redirect_uri", redirect_uri, "state", state, "code_challenge", oa_pkce(verifier), "code_challenge_method", "S256")
	if len(cfg.scopes) > 0 do append(&pairs, "scope", cfg.scopes)
	append(&pairs, ..cfg.extra_auth)
	return fmt.tprintf("%s?%s", cfg.auth_url, oa_query_from_pairs(pairs[:]))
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
	redirect_uri:        string,
}

@(private = "file")
oa_free_args :: proc(a: ^Acc_OAuth_Args) {
	delete(a.account_id); delete(a.slot_dir); delete(a.verifier); delete(a.state); delete(a.redirect_uri)
}

@(private = "file")
oa_reply :: proc(fd: i32, status: int, body: string) {
	reason := status == 200 ? "OK" : "Bad Request"
	head := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", status, reason, len(body))
	_ = phone_send_all(fd, head)
	if len(body) > 0 do _ = phone_send_all(fd, body)
}

@(private = "file")
oa_html :: proc(ok: bool) -> string {
	if ok do return "<!doctype html><meta charset=utf-8><title>Signed in</title><style>body{font:15px system-ui;margin:3rem;color:#222}</style><p>Signed in. You can close this tab and return to Diri.</p>"
	return "<!doctype html><meta charset=utf-8><title>Sign-in incomplete</title><style>body{font:15px system-ui;margin:3rem;color:#222}</style><p>Sign-in wasn't completed. Close this tab and try again in Diri.</p>"
}

@(private = "file")
oa_set_device :: proc(a: ^Acc_OAuth_Args, code, url: string) {
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	delete(g.device_id); delete(g.device_code); delete(g.device_url)
	g.device_ready = true
	g.device_id = strings.clone(a.account_id, runtime.heap_allocator())
	g.device_prov = a.provider
	g.device_code = strings.clone(code, runtime.heap_allocator())
	g.device_url = strings.clone(url, runtime.heap_allocator())
	sync.mutex_unlock(&g.mu)
	oa_wake_daemon()
}

@(private = "file")
oa_set_result :: proc(a: ^Acc_OAuth_Args, ok: bool, err: string) {
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	delete(g.done_id); delete(g.done_err)
	g.done = true
	g.done_ok = ok
	g.done_id = strings.clone(a.account_id, runtime.heap_allocator())
	g.done_err = strings.clone(err, runtime.heap_allocator())
	sync.mutex_unlock(&g.mu)
	oa_wake_daemon()
}

@(private = "file")
oa_wait_wake :: proc(wake_r: i32, ms: i32) -> bool {
	pfd := posix.pollfd{fd = posix.FD(wake_r), events = {.IN}}
	if posix.poll(&pfd, 1, ms) <= 0 do return true
	phone_drain_fd(wake_r)
	return false
}

@(private = "file")
oa_thread :: proc(a: ^Acc_OAuth_Args) {
	context = runtime.default_context()
	defer {
		if a.lfd >= 0 do diri_fd_close(a.lfd)
		if a.wake_r >= 0 do diri_fd_close(a.wake_r)
		if a.wake_w >= 0 do diri_fd_close(a.wake_w)
		g := &g_acc_oauth
		sync.mutex_lock(&g.mu)
		if g.gen == a.gen {
			g.active = false
			g.lfd, g.wake_r, g.wake_w = -1, -1, -1
		}
		sync.mutex_unlock(&g.mu)
		oa_free_args(a)
		free(a)
		free_all(context.temp_allocator)
	}
	cfg, has_cfg := accounts_oauth_config(a.provider)
	if !has_cfg {
		oa_set_result(a, false, "This provider doesn't support browser sign-in yet.")
		return
	}
	if cfg.kind == .Device_Code {
		oa_run_device(a, cfg)
	} else {
		oa_run_auth_code(a, cfg)
	}
}

@(private = "file")
oa_run_auth_code :: proc(a: ^Acc_OAuth_Args, cfg: Accounts_OAuth_Config) {
	deadline := dterm_now_ms() + ACCOUNTS_OAUTH_TIMEOUT_MS
	for {
		free_all(context.temp_allocator)
		left := deadline - dterm_now_ms()
		if left <= 0 {
			oa_set_result(a, false, "Sign-in timed out. Try again.")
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
		if !ok_head || r.method != .Get || r.seg_count == 0 {
			oa_reply(fd, 404, "")
			diri_fd_close(fd)
			continue
		}
		path := strings.builder_make(context.temp_allocator)
		for seg, si in r.segs[:r.seg_count] {
			strings.write_byte(&path, '/')
			strings.write_string(&path, seg)
		}
		if strings.to_string(path) != cfg.redirect_path {
			oa_reply(fd, 404, "")
			diri_fd_close(fd)
			continue
		}
		code, _ := phone_query(&r, "code")
		state, _ := phone_query(&r, "state")
		oerr, _ := phone_query(&r, "error")
		err_msg := ""
		if len(oerr) > 0 {
			err_msg = oerr == "access_denied" ? "The sign-in was cancelled." : "The provider didn't complete the sign-in."
		} else if len(code) == 0 || state != a.state {
			err_msg = "Diri couldn't verify the sign-in. Try again."
		}
		if len(err_msg) > 0 {
			oa_reply(fd, 400, oa_html(false))
			diri_fd_close(fd)
			oa_set_result(a, false, err_msg)
			return
		}
		fields := make([dynamic]string, 0, 24, context.temp_allocator)
		append(&fields, "grant_type", "authorization_code", "client_id", cfg.client_id, "code", code, "redirect_uri", a.redirect_uri, "code_verifier", a.verifier)
		if len(cfg.client_secret) > 0 do append(&fields, "client_secret", cfg.client_secret)
		if len(cfg.scopes) > 0 do append(&fields, "scope", cfg.scopes)
		append(&fields, ..cfg.extra_token)
		res := oa_exchange_fields(cfg, fields[:])
		if res.kind != .Ok {
			oa_reply(fd, 400, oa_html(false))
			diri_fd_close(fd)
			oa_set_result(a, false, "The provider didn't accept the sign-in. Try again.")
			return
		}
		defer oa_token_cleanup(&res.token)
		oa_fill_identity(cfg, &res.token)
		if a.provider == .Claude do oa_claude_profile(&res.token)
		if !accounts_oauth_store_credential(a.provider, a.slot_dir, res.token) {
			oa_reply(fd, 400, oa_html(false))
			diri_fd_close(fd)
			oa_set_result(a, false, "Diri couldn't save the login.")
			return
		}
		oa_reply(fd, 200, oa_html(true))
		diri_fd_close(fd)
		oa_set_result(a, true, "")
		return
	}
}

@(private = "file")
oa_run_device :: proc(a: ^Acc_OAuth_Args, cfg: Accounts_OAuth_Config) {
	device_code: string
	expires, interval: int
	{
		fields := make([dynamic]string, 0, 10, context.temp_allocator)
		append(&fields, "client_id", cfg.client_id)
		if len(cfg.scopes) > 0 do append(&fields, "scope", cfg.scopes)
		if cfg.device_pkce do append(&fields, "code_challenge", oa_pkce(a.verifier), "code_challenge_method", "S256")
		append(&fields, ..cfg.extra_device)
		status, o, parsed := oa_post_fields(cfg, cfg.device_url, fields[:])
		if !parsed || status < 200 || status >= 300 {
			oa_set_result(a, false, "The provider didn't start the sign-in. Try again.")
			return
		}
		device_code = strings.clone(json_obj_str(o, "device_code", ""), runtime.heap_allocator())
		user_code := json_obj_str(o, "user_code", "")
		verification_uri := json_obj_str(o, "verification_uri", "")
		verification_complete := json_obj_str(o, "verification_uri_complete", "")
		if len(device_code) == 0 || len(user_code) == 0 {
			delete(device_code)
			oa_set_result(a, false, "The provider didn't return a sign-in code. Try again.")
			return
		}
		verify := oa_resolve_url(cfg.verify_base, verification_uri)
		complete := oa_resolve_url(cfg.verify_base, verification_complete)
		open_url := len(complete) > 0 ? complete : verify
		if len(open_url) == 0 do open_url = cfg.verify_base
		oa_set_device(a, user_code, open_url)
		expires = oa_json_int(o, "expires_in", 600)
		if expires <= 0 || expires > ACCOUNTS_OAUTH_DEVICE_MAX_S do expires = ACCOUNTS_OAUTH_DEVICE_MAX_S
		interval = oa_json_int(o, "interval", 5)
		if interval <= 0 do interval = 5
	}
	defer delete(device_code)
	deadline := dterm_now_ms() + i64(expires) * 1000
	transient := 0
	for {
		free_all(context.temp_allocator)
		left := deadline - dterm_now_ms()
		if left <= 0 {
			oa_set_result(a, false, "The sign-in expired before it was approved.")
			return
		}
		g := &g_acc_oauth
		sync.mutex_lock(&g.mu)
		stale := g.gen != a.gen
		sync.mutex_unlock(&g.mu)
		if stale do return
		if !oa_wait_wake(a.wake_r, i32(min(i64(interval) * 1000, left))) do return
		fields := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&fields, "grant_type", "urn:ietf:params:oauth:grant-type:device_code", "client_id", cfg.client_id, "device_code", device_code)
		if cfg.device_pkce do append(&fields, "code_verifier", a.verifier)
		append(&fields, ..cfg.extra_token)
		res := oa_exchange_fields(cfg, fields[:], allow_pending = true)
		switch res.kind {
		case .Ok:
			defer oa_token_cleanup(&res.token)
			oa_fill_identity(cfg, &res.token)
			if !accounts_oauth_store_credential(a.provider, a.slot_dir, res.token) {
				oa_set_result(a, false, "Diri couldn't save the login.")
				return
			}
			oa_set_result(a, true, "")
			return
		case .Pending:
			transient = 0
			continue
		case .Slow_Down:
			interval += 5
			transient = 0
			continue
		case .Denied:
			oa_set_result(a, false, "The sign-in was denied.")
			return
		case .Expired:
			oa_set_result(a, false, "The sign-in expired before it was approved.")
			return
		case .Failed:
			// A dropped connection or a transient provider error while polling shouldn't throw
			// away an approval the person is completing in the browser.
			if res.code == "transport" || res.code == "http" || res.code == "unavailable" {
				transient += 1
				if transient <= 5 do continue
			}
			oa_set_result(a, false, "The provider didn't complete the sign-in. Try again.")
			return
		}
	}
}

// ── Start / cancel / daemon tick ────────────────────────────────────────────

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

accounts_oauth_begin :: proc(s: ^Accounts_Store, a: ^Account) -> (url: string, err: string) {
	if a == nil do return "", "No account to sign in."
	cfg, ok := accounts_oauth_config(a.provider)
	if !ok do return "", "This provider doesn't support browser sign-in yet."
	accounts_oauth_cancel()
	slot_dir := accounts_own_slot_dir(s, a)
	verifier := oa_random(32)
	state := oa_random(16)
	lfd: i32 = -1
	redirect_uri := ""
	if cfg.kind == .Auth_Code {
		port := 0
		if cfg.fixed_port > 0 {
			lfd = diri_phone_listen(0x7F000001, i32(cfg.fixed_port))
			if lfd >= 0 {
				port = cfg.fixed_port
			} else if cfg.fallback_port > 0 {
				lfd = diri_phone_listen(0x7F000001, i32(cfg.fallback_port))
				if lfd >= 0 do port = cfg.fallback_port
			}
			if lfd < 0 do return "", fmt.tprintf("Port %d is in use. Close the other sign-in window and try again.", cfg.fixed_port)
		} else {
			lfd = diri_phone_listen(0x7F000001, 0)
			if lfd < 0 do return "", "Diri couldn't start the sign-in listener."
			port = int(diri_phone_local_port(lfd))
		}
		redirect_uri = fmt.tprintf("http://%s:%d%s", cfg.redirect_host, port, cfg.redirect_path)
		url = accounts_oauth_authorize_url(cfg, verifier, state, redirect_uri)
	} else {
		url = ""
	}
	wr, ww := mcpx_pipe()
	if wr < 0 || ww < 0 {
		if lfd >= 0 do diri_fd_close(lfd)
		return "", "Diri couldn't start the sign-in listener."
	}
	args := new(Acc_OAuth_Args, runtime.heap_allocator())
	args^ = Acc_OAuth_Args{
		lfd = lfd, wake_r = wr, wake_w = ww,
		provider = a.provider,
		account_id = strings.clone(a.id, runtime.heap_allocator()),
		slot_dir = strings.clone(slot_dir, runtime.heap_allocator()),
		verifier = strings.clone(verifier, runtime.heap_allocator()),
		state = strings.clone(state, runtime.heap_allocator()),
		redirect_uri = strings.clone(redirect_uri, runtime.heap_allocator()),
	}
	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	g.gen += 1
	args.gen = g.gen
	g.active = true
	g.lfd, g.wake_r, g.wake_w = lfd, wr, ww
	g.started_ms = dterm_now_ms()
	sync.mutex_unlock(&g.mu)
	if thread.create_and_start_with_poly_data(args, oa_thread, self_cleanup = true) == nil {
		if lfd >= 0 do diri_fd_close(lfd)
		diri_fd_close(wr)
		diri_fd_close(ww)
		sync.mutex_lock(&g.mu)
		g.active = false
		sync.mutex_unlock(&g.mu)
		oa_free_args(args)
		free(args)
		return "", "Diri couldn't start the sign-in listener."
	}
	return strings.clone(url), ""
}

accounts_oauth_add :: proc(s: ^Accounts_Store, p: Account_Provider) -> (id: string, url: string, cmd: string, ok: bool) {
	cfg, has := accounts_oauth_config(p)
	if !has do return
	a := accounts_new_slot(s, p)
	_ = accounts_save(s)
	u, err := accounts_oauth_begin(s, a)
	if len(err) == 0 && (len(u) > 0 || cfg.kind == .Device_Code) do return a.id, u, "", true
	cmd = accounts_signin_cmd(s, a)
	_ = accounts_save(s)
	return a.id, "", cmd, len(cmd) > 0
}

accounts_oauth_daemon_tick :: proc(d: ^Daemon) {
	g := &g_acc_oauth
	if g.daemon_ready do phone_drain_fd(g.daemon_r)
	// Device code prompt: broadcast to clients so the browser can open.
	sync.mutex_lock(&g.mu)
	has_dev := g.device_ready
	dev_id := g.device_id
	dev_prov := g.device_prov
	dev_code := g.device_code
	dev_url := g.device_url
	g.device_ready = false
	g.device_id = ""
	g.device_code = ""
	g.device_url = ""
	sync.mutex_unlock(&g.mu)
	if has_dev {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "{\"ev\":\"account_oauth_device\",\"id\":")
		json_write_str(&sb, dev_id)
		strings.write_string(&sb, ",\"provider\":")
		json_write_str(&sb, accounts_oauth_provider_label(dev_prov))
		strings.write_string(&sb, ",\"code\":")
		json_write_str(&sb, dev_code)
		strings.write_string(&sb, ",\"url\":")
		json_write_str(&sb, dev_url)
		strings.write_byte(&sb, '}')
		daemon_broadcast_line(d, strings.to_string(sb))
		delete(dev_id); delete(dev_code); delete(dev_url)
	}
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
	defer delete(id); defer delete(err)
	_ = accounts_refresh(&g_accounts)
	if found := accounts_find(&g_accounts, id); found != nil && found.has_login {
		cur := accounts_find(&g_accounts, g_accounts.active[found.provider])
		if cur == nil || !cur.has_login do _ = accounts_activate(&g_accounts, found)
		_ = accounts_save(&g_accounts)
		if g_accounts.active[found.provider] == found.id {
			if ap, aok := account_provider_to_agent(found.provider); aok do limit_daemon_resume_provider(d, ap)
		}
	}
	accounts_daemon_broadcast(d)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"account_oauth_done\",\"id\":")
	json_write_str(&sb, id)
	fmt.sbprintf(&sb, `,"ok":%v,"error":`, ok)
	json_write_str(&sb, err)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_accounts_oauth_configs_and_tokens :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for p in Account_Provider {
		cfg, ok := accounts_oauth_config(p)
		testing.expect(t, ok && len(cfg.client_id) > 0, "provider config")
		if cfg.kind == .Auth_Code {
			u := accounts_oauth_authorize_url(cfg, "verifier-test", "state-test", fmt.tprintf("http://localhost:1234%s", cfg.redirect_path))
			testing.expect(t, strings.contains(u, "response_type=code") && strings.contains(u, "state=state-test") && strings.contains(u, "code_challenge_method=S256"), u)
		} else {
			testing.expect(t, len(cfg.device_url) > 0 && len(cfg.token_url) > 0, "device config")
		}
	}
	mm, mm_ok := accounts_oauth_config(.MiniMax)
	testing.expect(t, mm_ok && mm.kind == .Device_Code && mm.device_pkce && mm.client_id == "mcode-public" && mm.scopes == "agent.default" && accounts_oauth_provider_label(.MiniMax) == "MiniMax Code", "minimax device flow")
	tok := Accounts_OAuth_Token{access = "access-1", refresh = "refresh-1", token_type = "Bearer", email = "user@example.com", expires_in = 3600}
	raw := accounts_oauth_token_json_agy(tok, 1800000000)
	testing.expect(t, strings.contains(raw, `"auth_method":"consumer"`) && strings.contains(raw, `"id_token_email":"user@example.com"`), raw)
	testing.expect_value(t, accounts_oauth_jwt_string("header.eyJlbWFpbCI6ImFAYi5jIn0.sig", "email"), "a@b.c")
}


@(test)
test_accounts_oauth_exchange_answers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	v, _ := json.parse(transmute([]u8)string(`{"access_token":"a","refresh_token":"r","expires_in":"3600","key":"k"}`))
	o, ok := v.(json.Object)
	testing.expect(t, ok)
	res := oa_result_from_answer(o, 200, true, false)
	testing.expect(t, res.kind == .Ok && res.token.access == "a" && res.token.refresh == "r" && res.token.expires_in == 3600)
	v2, _ := json.parse(transmute([]u8)string(`{"status":"pending"}`))
	o2, ok2 := v2.(json.Object)
	testing.expect(t, ok2)
	testing.expect_value(t, oa_result_from_answer(o2, 200, true, true).kind, Accounts_OAuth_Result_Kind.Pending)
	v3, _ := json.parse(transmute([]u8)string(`{"error":"authorization_pending"}`))
	o3, ok3 := v3.(json.Object)
	testing.expect(t, ok3)
	testing.expect_value(t, oa_result_from_answer(o3, 400, true, true).kind, Accounts_OAuth_Result_Kind.Pending)
	v4, _ := json.parse(transmute([]u8)string(`{"error":"access_denied"}`))
	o4, ok4 := v4.(json.Object)
	testing.expect(t, ok4)
	testing.expect_value(t, oa_result_from_answer(o4, 400, true, true).kind, Accounts_OAuth_Result_Kind.Denied)
}

@(private = "file")
Oa_Mock_Server :: struct {
	lfd:             i32,
	port:            int,
	count:           int,
	success_body:    string,
	saw_challenge:   bool,
	saw_poll_fields: bool,
	saw_verifier:    bool,
	saw_userinfo:    bool,
}

@(private = "file")
oa_mock_read_req :: proc(fd: i32) -> string {
	buf := make([dynamic]u8, 0, 2048, context.temp_allocator)
	tmp: [2048]u8
	he := 0
	need := 0
	deadline := dterm_now_ms() + 3000
	for dterm_now_ms() < deadline {
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		if posix.poll(&pfd, 1, 100) <= 0 do continue
		n := posix.recv(posix.FD(fd), &tmp[0], len(tmp), {})
		if n <= 0 do break
		append(&buf, ..tmp[:n])
		if he == 0 {
			he = phone_head_end(buf[:])
			if he > 0 {
				rest := string(buf[:he])
				for line in strings.split_lines_iterator(&rest) {
					low := strings.to_lower(strings.trim_space(line), context.temp_allocator)
					if !strings.has_prefix(low, "content-length:") do continue
					for c in low[len("content-length:"):] {
						if c < '0' || c > '9' do continue
						need = need * 10 + int(c - '0')
					}
				}
			}
		}
		if he > 0 && len(buf) >= he + need do break
	}
	return string(buf[:])
}

@(private = "file")
oa_mock_reply :: proc(fd: i32, status: int, body: string) {
	reason := status == 200 ? "OK" : "Bad Request"
	head := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", status, reason, len(body))
	_ = phone_send_all(fd, head)
	_ = phone_send_all(fd, body)
}

@(private = "file")
oa_mock_device_server :: proc(s: ^Oa_Mock_Server) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	nreq := s.count > 0 ? s.count : 3
	for i in 0 ..< nreq {
		fd: i32 = -1
		deadline := dterm_now_ms() + 5000
		for dterm_now_ms() < deadline {
			pfd := posix.pollfd{fd = posix.FD(s.lfd), events = {.IN}}
			if posix.poll(&pfd, 1, 100) <= 0 do continue
			ip: u32
			fd = diri_phone_accept(s.lfd, &ip)
			if fd >= 0 do break
		}
		if fd < 0 do return
		req := oa_mock_read_req(fd)
		low_req := strings.to_lower(req, context.temp_allocator)
		switch i {
		case 0:
			if strings.contains(req, "code_challenge=") && strings.contains(req, "code_challenge_method=S256") && strings.contains(req, "audience=agent-backend") do s.saw_challenge = true
			oa_mock_reply(fd, 200, fmt.tprintf(`{{"device_code":"dc-1","user_code":"UC-1","verification_uri":"http://127.0.0.1:%d/verify","verification_uri_complete":"http://127.0.0.1:%d/verify?code=UC-1","expires_in":5,"interval":1}}`, s.port, s.port))
		case 1:
			if strings.contains(req, "device_code=dc-1") && strings.contains(req, "client_id=cid") && strings.contains(req, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code") do s.saw_poll_fields = true
			if strings.contains(req, "device_code=dc-1") && strings.contains(req, "client_id=opencode-cli") && strings.contains(req, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code") do s.saw_poll_fields = true
			if strings.contains(req, "code_verifier=verifier-test") do s.saw_verifier = true
			oa_mock_reply(fd, 400, `{"_tag":"DeviceTokenError","error":"authorization_pending"}`)
		case 2:
			if strings.contains(req, "device_code=dc-1") && strings.contains(req, "client_id=cid") && strings.contains(req, "grant_type=") {
				s.saw_poll_fields = true
			}
			if strings.contains(req, "device_code=dc-1") && strings.contains(req, "client_id=opencode-cli") && strings.contains(req, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code") {
				s.saw_poll_fields = true
			}
			if strings.contains(req, "code_verifier=verifier-test") {
				s.saw_poll_fields = true
				s.saw_verifier = true
			}
			body := len(s.success_body) > 0 ? s.success_body : `{"access_token":"fake-mm-access","refresh_token":"fake-mm-refresh","token_type":"Bearer","expires_in":3600}`
			oa_mock_reply(fd, 200, body)
		case 3:
			if strings.contains(low_req, "get /user") && strings.contains(low_req, "authorization: bearer fake-oc-access") do s.saw_userinfo = true
			oa_mock_reply(fd, 200, `{"id":"user-1","email":"oc@example.com"}`)
		}
		diri_fd_close(fd)
	}
}

@(test)
test_accounts_oauth_device_poll_saves_login :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lfd := diri_phone_listen(0x7F000001, 0)
	if !testing.expect(t, lfd >= 0, "listen") do return
	defer diri_fd_close(lfd)
	port := int(diri_phone_local_port(lfd))
	srv := new(Oa_Mock_Server, runtime.heap_allocator())
	srv.lfd, srv.port = lfd, port
	th := thread.create_and_start_with_poly_data(srv, oa_mock_device_server)
	if !testing.expect(t, th != nil, "thread") do return
	defer {thread.join(th); thread.destroy(th); free(srv, runtime.heap_allocator())}

	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	old_done, old_ok := g.done, g.done_ok
	old_id, old_err := g.done_id, g.done_err
	old_dev_ready := g.device_ready
	old_dev_id, old_dev_code, old_dev_url := g.device_id, g.device_code, g.device_url
	old_prov := g.device_prov
	g.done, g.done_ok, g.device_ready = false, false, false
	g.done_id, g.done_err, g.device_id, g.device_code, g.device_url = "", "", "", "", ""
	sync.mutex_unlock(&g.mu)
	defer {
		sync.mutex_lock(&g.mu)
		delete(g.done_id); delete(g.done_err); delete(g.device_id); delete(g.device_code); delete(g.device_url)
		g.done, g.done_ok, g.device_ready = old_done, old_ok, old_dev_ready
		g.done_id, g.done_err = old_id, old_err
		g.device_id, g.device_code, g.device_url = old_dev_id, old_dev_code, old_dev_url
		g.device_prov = old_prov
		sync.mutex_unlock(&g.mu)
	}

	slot := fmt.aprintf("%s/diri-oauth-mock-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), allocator = runtime.heap_allocator())
	_ = os.remove_all(slot)
	defer {
		_ = os.remove_all(slot)
		delete(slot)
	}
	wr, ww := mcpx_pipe()
	if !testing.expect(t, wr >= 0 && ww >= 0, "pipe") do return
	a := Acc_OAuth_Args{
		lfd = -1, wake_r = wr, wake_w = ww,
		gen = g.gen, provider = .MiniMax, account_id = "minimax-mock",
		slot_dir = strings.clone(slot, runtime.heap_allocator()), verifier = "verifier-test",
		state = "state-test",
	}
	defer {
		diri_fd_close(wr)
		diri_fd_close(ww)
		oa_free_args(&a)
	}
	device_url := fmt.aprintf("http://127.0.0.1:%d/device", port, allocator = runtime.heap_allocator())
	token_url := fmt.aprintf("http://127.0.0.1:%d/token", port, allocator = runtime.heap_allocator())
	verify_base := fmt.aprintf("http://127.0.0.1:%d", port, allocator = runtime.heap_allocator())
	defer {delete(device_url); delete(token_url); delete(verify_base)}
	cfg := Accounts_OAuth_Config{
		provider = .MiniMax, kind = .Device_Code, client_id = "cid",
		device_url = device_url, token_url = token_url, verify_base = verify_base,
		scopes = "agent.default", device_pkce = true,
		extra_device = []string{"audience", "agent-backend"},
	}
	oa_run_device(&a, cfg)
	testing.expect(t, srv.saw_challenge && srv.saw_poll_fields && srv.saw_verifier, "device request and both polls carried their fields")
	auth, aerr := os.read_entire_file_from_path(fmt.tprintf("%s/auth/prod/en/mcode-public/auth.json", slot), context.temp_allocator)
	state, serr := os.read_entire_file_from_path(fmt.tprintf("%s/auth/prod/en/mcode-public/auth-state.json", slot), context.temp_allocator)
	testing.expect(t, aerr == nil && serr == nil && strings.contains(string(auth), "fake-mm-access") && strings.contains(string(state), `"status":"authenticated"`), "credential and state saved")
	testing.expect(t, g.done && g.done_ok, "success reported to daemon")
}

@(test)
test_accounts_oauth_opencode_device_poll_saves_login :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lfd := diri_phone_listen(0x7F000001, 0)
	if !testing.expect(t, lfd >= 0, "listen") do return
	defer diri_fd_close(lfd)
	port := int(diri_phone_local_port(lfd))
	srv := new(Oa_Mock_Server, runtime.heap_allocator())
	srv.lfd, srv.port, srv.count = lfd, port, 4
	srv.success_body = `{"access_token":"fake-oc-access","refresh_token":"fake-oc-refresh","token_type":"Bearer","expires_in":3600,"org_id":"org-1"}`
	th := thread.create_and_start_with_poly_data(srv, oa_mock_device_server)
	if !testing.expect(t, th != nil, "thread") do return
	defer {thread.join(th); thread.destroy(th); free(srv, runtime.heap_allocator())}

	g := &g_acc_oauth
	sync.mutex_lock(&g.mu)
	old_done, old_ok := g.done, g.done_ok
	old_id, old_err := g.done_id, g.done_err
	old_dev_ready := g.device_ready
	old_dev_id, old_dev_code, old_dev_url := g.device_id, g.device_code, g.device_url
	old_prov := g.device_prov
	g.done, g.done_ok, g.device_ready = false, false, false
	g.done_id, g.done_err, g.device_id, g.device_code, g.device_url = "", "", "", "", ""
	sync.mutex_unlock(&g.mu)
	defer {
		sync.mutex_lock(&g.mu)
		delete(g.done_id); delete(g.done_err); delete(g.device_id); delete(g.device_code); delete(g.device_url)
		g.done, g.done_ok, g.device_ready = old_done, old_ok, old_dev_ready
		g.done_id, g.done_err = old_id, old_err
		g.device_id, g.device_code, g.device_url = old_dev_id, old_dev_code, old_dev_url
		g.device_prov = old_prov
		sync.mutex_unlock(&g.mu)
	}

	slot := fmt.aprintf("%s/diri-oauth-oc-mock-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), allocator = runtime.heap_allocator())
	_ = os.remove_all(slot)
	defer {
		_ = os.remove_all(slot)
		delete(slot)
	}
	wr, ww := mcpx_pipe()
	if !testing.expect(t, wr >= 0 && ww >= 0, "pipe") do return
	a := Acc_OAuth_Args{
		lfd = -1, wake_r = wr, wake_w = ww,
		gen = g.gen, provider = .OpenCode, account_id = "opencode-mock",
		slot_dir = strings.clone(slot, runtime.heap_allocator()), verifier = "verifier-test",
		state = "state-test",
	}
	defer {
		diri_fd_close(wr)
		diri_fd_close(ww)
		oa_free_args(&a)
	}
	device_url := fmt.aprintf("http://127.0.0.1:%d/device", port, allocator = runtime.heap_allocator())
	token_url := fmt.aprintf("http://127.0.0.1:%d/token", port, allocator = runtime.heap_allocator())
	user_url := fmt.aprintf("http://127.0.0.1:%d/user", port, allocator = runtime.heap_allocator())
	verify_base := fmt.aprintf("http://127.0.0.1:%d", port, allocator = runtime.heap_allocator())
	defer {delete(device_url); delete(token_url); delete(user_url); delete(verify_base)}
	cfg := Accounts_OAuth_Config{
		provider = .OpenCode, kind = .Device_Code, client_id = "opencode-cli",
		device_url = device_url, token_url = token_url, userinfo_url = user_url,
		verify_base = verify_base,
		extra_device = []string{"supports_org_scope", "true"},
	}
	oa_run_device(&a, cfg)
	testing.expect(t, srv.saw_poll_fields && srv.saw_userinfo, "both polls and userinfo carried their fields")
	testing.expect(t, g.done && g.done_ok, "success reported to daemon")
	testing.expect(t, strings.contains(g.device_url, "/verify?code=UC-1") && g.device_code == "UC-1", "device code and verification URL surfaced")

	auth, aerr := os.read_entire_file_from_path(fmt.tprintf("%s/data/opencode/auth.json", slot), context.temp_allocator)
	profile, perr := os.read_entire_file_from_path(fmt.tprintf("%s/profile.json", slot), context.temp_allocator)
	testing.expectf(t, aerr == nil && strings.contains(string(auth), "fake-oc-access") && strings.contains(string(auth), "fake-oc-refresh") && strings.contains(string(auth), `"orgID":"org-1"`) && strings.contains(string(auth), `"email":"oc@example.com"`), "opencode auth.json saved: err=%v body=%s", aerr, string(auth))
	testing.expect(t, perr == nil && strings.contains(string(profile), `"email":"oc@example.com"`) && strings.contains(string(profile), `"org_id":"org-1"`), "opencode profile saved")

	// The saved slot is recognized as signed in, cached as OpenCode Go and auto-selected.
	s: Accounts_Store
	append(&s.accounts, Account{id = strings.clone("opencode-mock"), provider = .OpenCode, name = strings.clone("OpenCode Go account 1"), store = strings.clone(slot)})
	defer {accounts_clear(&s); delete(s.accounts)}
	_ = accounts_refresh(&s)
	found := accounts_find(&s, "opencode-mock")
	testing.expect(t, found != nil && found.has_login && found.name == "oc@example.com" && found.plan == "Go", "opencode slot identity and plan")
	testing.expect_value(t, s.active[.OpenCode], "opencode-mock")
}
