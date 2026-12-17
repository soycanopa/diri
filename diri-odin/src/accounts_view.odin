package diri

import "core:fmt"
import "core:strings"
import "core:time"

// Settings › Accounts, in the Hosts page's shape: one row per account, grouped by agent. The account
// in use carries a check and its live plan windows; a limited one says until when; one still
// waiting for its sign-in says so. "Use" switches every session of that agent (1.0's one-click
// switch); "Remove" sits on hover. The rotation switch appears once an agent has two accounts.

ACC_ROWS_MAX :: 16

Accounts_Page :: struct {
	count:     int,
	ids:       [ACC_ROWS_MAX][64]u8,
	id_len:    [ACC_ROWS_MAX]int,
	use_r:     [ACC_ROWS_MAX]Rect,
	remove_r:  [ACC_ROWS_MAX]Rect,
	add_r:     [7]Rect, // Claude, Codex, Antigravity, Grok, OpenCode, Muse Code, MiniMax Code
	rotate_r:  Rect,
	drawn_at:  time.Tick,
	asked_at:  time.Tick,
	signin_r:  [ACC_ROWS_MAX]Rect, // "Sign in again" on an account from Diri 1.0 that has no login
	agent_login_seen: [4]bool, // Grok, OpenCode, Muse Code, MiniMax: refresh their model lists once a login appears
}

g_accp: Accounts_Page

Acc_Str :: enum u8 {
	Title,
	Add_Account,
	Rotate,
	Tip_Rotate,
	Add_Claude,
	Add_Codex,
	Add_Antigravity,
	Add_Grok,
	Add_OpenCode,
	Add_Muse,
	Add_MiniMax,
	Claude,
	Codex,
	Antigravity,
	Grok,
	OpenCode,
	Muse,
	MiniMax,
	Signing_In,
	Signing_In_Code,
	In_Use,
	On_Hosts,
	Limited_Until,
	Not_Signed_In,
	Use,
	Remove,
	Sign_In_Again,
}

ACC_STRINGS := [Locale][Acc_Str]string{
	.EN = {
		.Title         = "Accounts",
		.Add_Account   = "Add account",
		.Rotate        = "Switch accounts when one runs out",
		.Tip_Rotate    = "A session that hits its usage limit continues on the next account that has room",
		.Add_Claude    = "Add Claude Code account",
		.Add_Codex     = "Add Codex account",
		.Add_Antigravity = "Add Antigravity account",
		.Add_Grok      = "Add Grok account",
		.Add_OpenCode  = "Add OpenCode account",
		.Add_Muse      = "Add Muse Code account",
		.Add_MiniMax   = "Add MiniMax Code account",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Antigravity   = "Antigravity",
		.Grok          = "Grok",
		.OpenCode      = "OpenCode Go",
		.Muse          = "Muse Code",
		.MiniMax       = "MiniMax Code",
		.Signing_In    = "Waiting for sign-in…",
		.Signing_In_Code = "Waiting for sign-in… · code %s",
		.In_Use        = "In use",
		.On_Hosts      = "On %s",
		.Limited_Until = "Limited until %s",
		.Not_Signed_In = "Not signed in",
		.Use           = "Use",
		.Remove        = "Remove",
		.Sign_In_Again = "Sign in again",
	},
	.ES = {
		.Title         = "Cuentas",
		.Add_Account   = "Añadir cuenta",
		.Rotate        = "Cambiar de cuenta al agotar una",
		.Tip_Rotate    = "Una sesión que llega a su límite de uso sigue en la siguiente cuenta con margen",
		.Add_Claude    = "Añadir cuenta de Claude Code",
		.Add_Codex     = "Añadir cuenta de Codex",
		.Add_Antigravity = "Añadir cuenta de Antigravity",
		.Add_Grok      = "Añadir cuenta de Grok",
		.Add_OpenCode  = "Añadir cuenta de OpenCode",
		.Add_Muse      = "Añadir cuenta de Muse Code",
		.Add_MiniMax   = "Añadir cuenta de MiniMax Code",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Antigravity   = "Antigravity",
		.Grok          = "Grok",
		.OpenCode      = "OpenCode Go",
		.Muse          = "Muse Code",
		.MiniMax       = "MiniMax Code",
		.Signing_In    = "Esperando inicio de sesión…",
		.Signing_In_Code = "Esperando inicio de sesión… · código %s",
		.In_Use        = "En uso",
		.On_Hosts      = "En %s",
		.Limited_Until = "Limitada hasta las %s",
		.Not_Signed_In = "Sin iniciar sesión",
		.Use           = "Usar",
		.Remove        = "Quitar",
		.Sign_In_Again = "Volver a iniciar sesión",
	},
	.ZH = {
		.Title         = "账户",
		.Add_Account   = "添加账户",
		.Rotate        = "用完时切换账户",
		.Tip_Rotate    = "达到用量上限的会话会在下一个有余量的账户上继续",
		.Add_Claude    = "添加 Claude Code 账户",
		.Add_Codex     = "添加 Codex 账户",
		.Add_Antigravity = "添加 Antigravity 账户",
		.Add_Grok      = "添加 Grok 账户",
		.Add_OpenCode  = "添加 OpenCode 账户",
		.Add_Muse      = "添加 Muse Code 账户",
		.Add_MiniMax   = "添加 MiniMax Code 账户",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Antigravity   = "Antigravity",
		.Grok          = "Grok",
		.OpenCode      = "OpenCode Go",
		.Muse          = "Muse Code",
		.MiniMax       = "MiniMax Code",
		.Signing_In    = "正在等待登录…",
		.Signing_In_Code = "正在等待登录… · 验证码 %s",
		.In_Use        = "使用中",
		.On_Hosts      = "用于 %s",
		.Limited_Until = "受限至 %s",
		.Not_Signed_In = "未登录",
		.Use           = "使用",
		.Remove        = "移除",
		.Sign_In_Again = "重新登录",
	},
}

atr :: proc(loc: Locale, id: Acc_Str) -> string {
	return ACC_STRINGS[loc][id]
}

// Brand icon for an account provider (draw_agent_logo id).
account_provider_logo :: proc(p: Account_Provider) -> i32 {
	switch p {
	case .Claude: return 0
	case .Codex:  return 1
	case .Antigravity: return 3
	case .Grok:   return 15
	case .OpenCode: return 4
	case .Muse:   return 16
	case .MiniMax: return 17
	}
	return -1
}

account_provider_label_id :: proc(p: Account_Provider) -> Acc_Str {
	switch p {
	case .Claude: return .Claude
	case .Codex: return .Codex
	case .Antigravity: return .Antigravity
	case .Grok: return .Grok
	case .OpenCode: return .OpenCode
	case .Muse: return .Muse
	case .MiniMax: return .MiniMax
	}
	return .Claude
}

account_provider_label :: proc(loc: Locale, p: Account_Provider) -> string {
	return atr(loc, account_provider_label_id(p))
}

account_provider_add_label_id :: proc(p: Account_Provider) -> Acc_Str {
	switch p {
	case .Claude: return .Add_Claude
	case .Codex: return .Add_Codex
	case .Antigravity: return .Add_Antigravity
	case .Grok: return .Add_Grok
	case .OpenCode: return .Add_OpenCode
	case .Muse: return .Add_Muse
	case .MiniMax: return .Add_MiniMax
	}
	return .Add_Account
}

// Live plan windows of the login in use, from the limits the app already reads (limits.odin).
@(private = "file")
acc_live_windows :: proc(p: Account_Provider, now: i64) -> string {
	pl: ^Provider_Limits
	#partial switch p {
	case .Claude: pl = &g_limits.claude
	case .Codex:  pl = &g_limits.codex
	case:         return ""
	}
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	for i in 0 ..< pl.count {
		w := &pl.windows[i]
		if !limit_window_live(w, now) || len(parts) >= 2 do continue
		buf := make([]u8, 48, context.temp_allocator)
		append(&parts, fmt.tprintf("%s %s", limit_window_label(w), limits_window_detail(buf, w, now)))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

// What the row says under the name: in use (and its windows), limited until, host assignment, or not signed in.
accounts_row_status :: proc(loc: Locale, s: ^Accounts_Store, a: ^Account, active: bool, now: i64, pending_id := "", pending_code := "") -> string {
	if !a.has_login {
		if len(pending_id) > 0 && pending_id == a.id {
			if len(pending_code) > 0 do return fmt.tprintf(atr(loc, .Signing_In_Code), pending_code)
			return atr(loc, .Signing_In)
		}
		return atr(loc, .Not_Signed_In)
	}
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	if a.limited_until > now {
		buf := make([]u8, 32, context.temp_allocator)
		append(&parts, fmt.tprintf(atr(loc, .Limited_Until), limit_format_time(buf, a.limited_until, now)))
	} else if active {
		// "In use" is drawn as a badge next to the account identity; the line carries live windows.
		if w := acc_live_windows(a.provider, now); len(w) > 0 do append(&parts, w)
	}
	if hosts := accounts_hosts_for_account(s, a.id); len(hosts) > 0 {
		append(&parts, fmt.tprintf(atr(loc, .On_Hosts), strings.join(hosts, ", ", context.temp_allocator)))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

// Empty Accounts: four centered provider cards, each with its brand icon, to add the first login.
@(private = "file")
acc_draw_cards :: proc(dl: ^Draw_List, loc: Locale, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	provs := [7]Account_Provider{.Claude, .Codex, .Antigravity, .Grok, .OpenCode, .Muse, .MiniMax}
	names := [7]Acc_Str{.Claude, .Codex, .Antigravity, .Grok, .OpenCode, .Muse, .MiniMax}
	CARD_H :: f32(128.0)
	GAP :: f32(14.0)
	pw := max(260.0, pane_r.w - 56.0)
	cols := 4
	card_w := min(170.0, (pw - GAP * 3.0) / 4.0)
	if card_w < 118.0 {
		cols = 3
		card_w = min(190.0, (pw - GAP * 2.0) / 3.0)
	}
	if card_w < 104.0 {
		cols = 2
		card_w = min(220.0, (pw - GAP) / 2.0)
	}
	rows := (7 + cols - 1) / cols
	total_w := f32(cols) * card_w + f32(cols - 1) * GAP
	total_h := f32(rows) * CARD_H + f32(rows - 1) * GAP
	start_x := pane_r.x + (pane_r.w - total_w) * 0.5
	area_top := pane_r.y + 62.0
	area_h := max(CARD_H, pane_r.h - 62.0 - 28.0)
	start_y := area_top + max(0.0, (area_h - total_h) * 0.5)

	for k in 0 ..< 7 {
		col := k % cols
		row := k / cols
		cr := Rect{start_x + f32(col) * (card_w + GAP), start_y + f32(row) * (CARD_H + GAP), card_w, CARD_H}
		g_accp.add_r[k] = cr
		hov := is_top && rect_contains(cr, mx, my)
		draw_rect(dl, cr, hov ? th.active_fill : th.hover_fill, 12.0, hov ? th.border_strong : th.border, 1.0)
		if logo := account_provider_logo(provs[k]); logo >= 0 {
			draw_agent_logo(dl, logo, cr.x + cr.w * 0.5, cr.y + 42.0, 28.0, agent_logo_tint(logo, th))
		}
		draw_text_center(dl, atr(loc, names[k]), Rect{cr.x + 8.0, cr.y + 68.0, cr.w - 16.0, 22.0}, 13.5, hov ? th.text : th.text_secondary, .Medium)
		draw_text_center(dl, atr(loc, .Add_Account), Rect{cr.x + 8.0, cr.y + 91.0, cr.w - 16.0, 18.0}, 11.5, th.text_muted, .Regular)
	}
}

accounts_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) -> (anim: bool) {
	loc := app.locale
	s := &g_accounts_view.store
	px := pane_r.x + 28
	pw := max(260.0, pane_r.w - 56)
	now := diri_now_unix()
	accounts_page_refresh(app)
	if len(g_accounts_view.pending_oauth_url) > 0 {
		u := strings.clone(g_accounts_view.pending_oauth_url, context.temp_allocator)
		replace_str(&g_accounts_view.pending_oauth_url, "")
		diri_os_open_url(strings.clone_to_cstring(u, context.temp_allocator))
	}
	if len(g_accounts_view.pending_signin) > 0 do accounts_open_signin(app)
	agent_ready: [4]bool
	for &a in s.accounts do if a.has_login {
		switch a.provider {
		case .Grok: agent_ready[0] = true
		case .OpenCode: agent_ready[1] = true
		case .Muse: agent_ready[2] = true
		case .MiniMax: agent_ready[3] = true
		case .Claude, .Codex, .Antigravity:
		}
	}
	refresh_agents := false
	for i in 0 ..< len(agent_ready) {
		if agent_ready[i] && !g_accp.agent_login_seen[i] do refresh_agents = true
	}
	g_accp.agent_login_seen = agent_ready
	if refresh_agents do models_refresh_maybe(force = true) // ACP models appear once their login is stored

	g_accp.add_r = {}
	g_accp.count = 0
	if len(s.accounts) == 0 {
		g_accp.rotate_r = {}
		acc_draw_cards(dl, loc, pane_r, th, mx, my, is_top)
		return
	}

	y := pane_r.y + 62
	if len(g_accounts_view.oauth_error) > 0 {
		draw_text_ellipsized(dl, g_accounts_view.oauth_error, px, Rect{px, y, pw, 20}, pw, 12.5, th.text, .Regular)
		y += 26
	}
	g_accp.rotate_r = {}
	if accounts_count(s, .Claude) >= 2 || accounts_count(s, .Codex) >= 2 || accounts_count(s, .Antigravity) >= 2 || accounts_count(s, .Grok) >= 2 || accounts_count(s, .OpenCode) >= 2 || accounts_count(s, .Muse) >= 2 || accounts_count(s, .MiniMax) >= 2 {
		rt := atr(loc, .Rotate)
		t_r := Rect{px, y + 5, min(pw - 60, measure_text(rt, 13.5, .Regular) + 4), 20}
		draw_text_ellipsized(dl, rt, px, t_r, pw - 60, 13.5, th.text, .Regular)
		tip(t_r, atr(loc, .Tip_Rotate), "", 9200, !is_top)
		sr := Rect{px + pw - 34, y + 5, 34, 20}
		draw_settings_switch(dl, sr, s.rotate, is_top && rect_contains(sr, mx, my), th)
		g_accp.rotate_r = sr
		y += 30
		draw_rect(dl, Rect{px, y + 4, pw, 1}, th.border)
		y += 18
	}

	g_accp.count = 0
	for p in ([7]Account_Provider{.Claude, .Codex, .Antigravity, .Grok, .OpenCode, .Muse, .MiniMax}) {
		if accounts_count(s, p) == 0 do continue
		p_lbl: Acc_Str = .Claude
		if p == .Codex do p_lbl = .Codex
		else if p == .Antigravity do p_lbl = .Antigravity
		else if p == .Grok do p_lbl = .Grok
		else if p == .OpenCode do p_lbl = .OpenCode
		else if p == .Muse do p_lbl = .Muse
		else if p == .MiniMax do p_lbl = .MiniMax
		draw_text_ellipsized(dl, atr(loc, p_lbl), px, Rect{px, y, max(40.0, pw - 34.0), 20}, max(40.0, pw - 34.0), 12.0, th.text_muted, .Regular)
		// A compact plus beside the provider heading adds another login + slot for this agent.
		plus_sz := f32(26.0)
		pr := Rect{px + pw - plus_sz, y - 4.0, plus_sz, plus_sz}
		phov := is_top && rect_contains(pr, mx, my)
		if phov do draw_rect(dl, pr, th.hover_fill, 9.0, th.border_strong, 1.0)
		draw_ui_icon(dl, .Plus, pr.x + plus_sz * 0.5, pr.y + plus_sz * 0.5, 13.0, phov ? th.text : th.text_muted)
		tip(pr, atr(loc, account_provider_add_label_id(p)), "", 6000, !is_top)
		g_accp.add_r[int(p)] = pr
		y += 24
		for &a in s.accounts {
			if a.provider != p || g_accp.count >= ACC_ROWS_MAX do continue
			i := g_accp.count
			g_accp.count += 1
			g_accp.id_len[i] = copy(g_accp.ids[i][:], a.id)
			active := s.active[p] == a.id
			status := accounts_row_status(loc, s, &a, active, now, g_accounts_view.pending_oauth_id, g_accounts_view.pending_oauth_code)
			row_h: f32 = 50
			rr := Rect{px, y, pw, row_h}
			hov := is_top && rect_contains(rr, mx, my)
			if hov do draw_rect(dl, rr, th.hover_fill, 10.0)
			if logo := account_provider_logo(a.provider); logo >= 0 {
				draw_agent_logo(dl, logo, rr.x + 23, rr.y + 25, 16.0, a.has_login ? agent_logo_tint(logo, th) : th.text_muted)
			}
			// Lines share the left column; row actions keep a fixed zone on the right.
			ACTION_W :: f32(142)
			cx := rr.x + 50
			cw := max(80.0, rr.w - 50.0 - ACTION_W)
			prov_lbl := account_provider_label(loc, a.provider)
			plan := a.has_login ? a.plan : ""
			line1_y := rr.y + 7
			tag_w: f32 = 0
			if len(plan) > 0 {
				tag_w = min(measure_text(plan, 10.0, .Medium) + 12.0, 88.0)
				if cw < tag_w + 48.0 do tag_w = 0
			}
			prov_w := max(24.0, cw - (tag_w > 0 ? tag_w + 6.0 : 0.0))
			prov_measured := min(measure_text(prov_lbl, 13.0, .Medium), prov_w)
			draw_text_ellipsized(dl, prov_lbl, cx, Rect{cx, line1_y, prov_w, 20}, prov_w, 13.0, th.text, .Medium)
			if tag_w > 0 {
				tx := cx + prov_measured + 6.0
				if tx + tag_w > cx + cw do tx = cx + cw - tag_w
				tr := Rect{tx, line1_y + 2.0, tag_w, 16.0}
				draw_rect(dl, tr, th.active_fill, 8.0, th.border, 1.0)
				draw_text_center(dl, plan, tr, 10.0, th.text_secondary, .Medium)
			}
			line2_y := rr.y + 28
			if a.has_login {
				// Secondary line: account identity, then the In use badge when selected; any
				// limit/host/window detail follows in a quieter tone.
				in_use_lbl := atr(loc, .In_Use)
				badge_w: f32 = active ? min(measure_text(in_use_lbl, 10.0, .Medium) + 14.0, 72.0) : 0.0
				ident_w := cw
				if active && len(a.name) > 0 do ident_w = max(24.0, cw - badge_w - 6.0)
				draw_text_ellipsized(dl, a.name, cx, Rect{cx, line2_y, ident_w, 18}, ident_w, 12.0, th.text_secondary, .Regular)
				next_x := cx + min(measure_text(a.name, 12.0, .Regular), ident_w) + 6.0
				if active {
					green := th.status_active
					bg := Color{green[0], green[1], green[2], th.dark ? 0.16 : 0.12}
					if next_x + badge_w > cx + cw do next_x = cx + cw - badge_w
					if next_x < cx do next_x = cx
					br := Rect{next_x, line2_y + 1.0, badge_w, 16.0}
					draw_rect(dl, br, bg, 8.0)
					draw_text_center(dl, in_use_lbl, br, 10.0, green, .Medium)
					next_x = br.x + br.w + 6.0
				}
				rest_w := cx + cw - next_x
				if len(status) > 0 && rest_w > 16.0 {
					draw_text_ellipsized(dl, status, next_x, Rect{next_x, line2_y, rest_w, 18}, rest_w, 12.0, th.text_muted, .Regular)
				}
			} else if len(status) > 0 {
				col := a.limited_until > now ? th.text_secondary : th.text_muted
				draw_text_ellipsized(dl, status, cx, Rect{cx, line2_y, cw, 18}, cw, 12.0, col, .Regular)
			}
			g_accp.use_r[i] = {}
			g_accp.remove_r[i] = {}
			g_accp.signin_r[i] = {}
			bx := rr.x + rr.w - 8
			pending_this := len(g_accounts_view.pending_oauth_id) > 0 && g_accounts_view.pending_oauth_id == a.id
			if !a.has_login && !pending_this {
				sl := atr(loc, .Sign_In_Again)
				sw := measure_text(sl, 12.0, .Regular) + 20
				sr := Rect{bx - sw, rr.y + 13, sw, 24}
				draw_ff_button(dl, sr, sl, .Ghost, th, .Compact, is_top && rect_contains(sr, mx, my), false, false)
				g_accp.signin_r[i] = sr
				bx = sr.x - 4
			}
			if !active && a.has_login {
				ul := atr(loc, .Use)
				uw := measure_text(ul, 12.0, .Regular) + 20
				ur := Rect{bx - uw, rr.y + 13, uw, 24}
				draw_ff_button(dl, ur, ul, .Ghost, th, .Compact, is_top && rect_contains(ur, mx, my), false, false)
				g_accp.use_r[i] = ur
				bx = ur.x - 4
			}
			if hov && !a.builtin {
				rl := atr(loc, .Remove)
				rw := measure_text(rl, 12.0, .Regular) + 20
				xr := Rect{bx - rw, rr.y + 13, rw, 24}
				xh := rect_contains(xr, mx, my)
				if xh do draw_rect(dl, xr, th.active_fill, 7.0)
				draw_text_centered_y(dl, rl, xr.x + 10, xr, 12.0, xh ? th.text : th.text_muted, .Regular)
				g_accp.remove_r[i] = xr
			}
			y += row_h + 2
		}
		y += 14
	}

	// Providers still without an account get a compact add button (brand icon, provider name
	// and trailing plus); once one is added its button disappears and the heading's + takes over.
	add_provs := [7]Account_Provider{.Claude, .Codex, .Antigravity, .Grok, .OpenCode, .Muse, .MiniMax}
	ADD_PAD :: f32(10.0)
	ADD_LOGO :: f32(14.0)
	ADD_PLUS :: f32(12.0)
	ADD_GAP :: f32(6.0)
	ADD_SPACE :: f32(8.0)
	add_w: [7]f32
	for k in 0 ..< 7 {
		add_w[k] = ADD_PAD + ADD_LOGO + ADD_GAP + measure_text(account_provider_label(loc, add_provs[k]), 12.5, .Regular) + ADD_GAP + ADD_PLUS + ADD_PAD
	}
	row_items: [7][7]int
	row_n: [7]int
	row := 0
	cur_w: f32 = 0
	add_n := 0
	for k in 0 ..< 7 {
		if accounts_count(s, add_provs[k]) > 0 do continue
		w := add_w[k]
		if row_n[row] > 0 && cur_w + ADD_SPACE + w > pw {
			row += 1
			cur_w = 0
		}
		row_items[row][row_n[row]] = k
		row_n[row] += 1
		add_n += 1
		cur_w += (row_n[row] > 1 ? ADD_SPACE : 0) + w
	}
	if add_n > 0 {
		for r in 0 ..< row + 1 {
			n := row_n[r]
			total_w: f32 = 0
			for j in 0 ..< n do total_w += add_w[row_items[r][j]] + (j > 0 ? ADD_SPACE : 0)
			bx := px + max(0.0, (pw - total_w) * 0.5)
			for j in 0 ..< n {
				k := row_items[r][j]
				br := Rect{bx, y, add_w[k], 30}
				g_accp.add_r[k] = br
				hov := is_top && rect_contains(br, mx, my)
				draw_rect(dl, br, hov ? th.hover_fill : Color{0, 0, 0, 0}, 15.0, hov ? th.border_strong : th.border, 1.0)
				if logo := account_provider_logo(add_provs[k]); logo >= 0 {
					draw_agent_logo(dl, logo, br.x + ADD_PAD + ADD_LOGO * 0.5, br.y + 15.0, 14.0, agent_logo_tint(logo, th))
				}
				plus_cx := br.x + br.w - ADD_PAD - ADD_PLUS * 0.5
				draw_ui_icon(dl, .Plus, plus_cx, br.y + 15.0, 12.0, hov ? th.text : th.text_muted)
				tx := br.x + ADD_PAD + ADD_LOGO + ADD_GAP
				tw := max(0.0, plus_cx - ADD_PLUS * 0.5 - tx - ADD_GAP)
				draw_text_ellipsized(dl, account_provider_label(loc, add_provs[k]), tx, Rect{tx, br.y, tw, 30.0}, tw, 12.5, th.text, .Regular)
				bx += br.w + ADD_SPACE
			}
			y += 38
		}
	}
	return
}

// Asks the daemon to re-read logins when the page opens, and every few seconds while an account
// still waits for its sign-in.
accounts_page_refresh :: proc(app: ^App_State) {
	now := time.tick_now()
	reopened := g_accp.drawn_at == {} || time.duration_seconds(time.tick_diff(g_accp.drawn_at, now)) > 1.5
	g_accp.drawn_at = now
	waiting := false
	for &a in g_accounts_view.store.accounts do if !a.has_login do waiting = true
	since := time.duration_seconds(time.tick_diff(g_accp.asked_at, now))
	if reopened || (waiting && since >= 3.0) {
		accounts_client_refresh(&app.client)
		g_accp.asked_at = now
		since = 0
	}
	if waiting do diri_os_request_render_after((3.0 - since) * 1000 + 50)
}

// The sign-in runs in a terminal tab, where the agent's own login flow can open the browser.
accounts_open_signin :: proc(app: ^App_State) {
	cmd := strings.clone(g_accounts_view.pending_signin, context.temp_allocator)
	replace_str(&g_accounts_view.pending_signin, "")
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	idx := create_terminal_session(app, -1, .Shell)
	if idx < 0 do return
	if ts := ensure_terminal_spawned(app, idx); ts != nil do term_write_str(ts, strings.concatenate({cmd, "\r"}, context.temp_allocator))
}

accounts_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	s := &g_accounts_view.store
	if g_accp.rotate_r.w > 0 && rect_contains(g_accp.rotate_r, x, y) {
		s.rotate = !s.rotate // shown at once; the daemon's echo confirms
		accounts_client_rotate(&app.client, s.rotate)
		return true
	}
	add_provs := [7]Account_Provider{.Claude, .Codex, .Antigravity, .Grok, .OpenCode, .Muse, .MiniMax}
	for k in 0 ..< 7 {
		if rect_contains(g_accp.add_r[k], x, y) {
			accounts_client_add(&app.client, add_provs[k])
			return true
		}
	}
	for i in 0 ..< g_accp.count {
		id := string(g_accp.ids[i][:g_accp.id_len[i]])
		if g_accp.use_r[i].w > 0 && rect_contains(g_accp.use_r[i], x, y) {
			accounts_client_use(&app.client, id)
			return true
		}
		if g_accp.signin_r[i].w > 0 && rect_contains(g_accp.signin_r[i], x, y) {
			accounts_client_signin(&app.client, id)
			return true
		}
		if g_accp.remove_r[i].w > 0 && rect_contains(g_accp.remove_r[i], x, y) {
			accounts_client_remove(&app.client, id)
			return true
		}
	}
	return false
}

// Settings rail glyph: a head and shoulders, in the rail's stroke weight.
draw_account_icon :: proc(dl: ^Draw_List, cx, cy: f32, c: Color) {
	clear_c := Color{0, 0, 0, 0}
	draw_rect(dl, Rect{cx - 2.6, cy - 6.0, 5.2, 5.2}, clear_c, 2.6, c, 1.3)
	old := clip_push(dl, Rect{cx - 7, cy - 1, 14, 6.6})
	draw_rect(dl, Rect{cx - 5.2, cy + 0.6, 10.4, 10}, clear_c, 5.0, c, 1.3)
	dl.clip = old
}
