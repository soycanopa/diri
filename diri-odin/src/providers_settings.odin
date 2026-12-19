package diri

// Settings › Providers: the agents whose models the picker offers, each with one switch.
// Not Accounts: a provider here is an agent Diri can launch (Claude Code, Codex, Antigravity and
// every installed ACP agent), while Accounts are logins for those agents. A provider switched
// off stays installed and signed in; it is only kept out of the model picker. The same flags
// are also edited from Settings › General › Agents (defaults, CLI paths and arguments) and
// live in ~/.diri-odin/agent-defaults.json.
//
// Clicking a provider opens its models in the same pane, with a search field and one switch per
// model. A switched-off model stays listed here and is hidden from the model picker.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

PROVIDERS_ACP_MAX :: 32
PROVIDERS_MODEL_MAX :: 512
PROVIDERS_MODEL_ID_CAP :: 160

Providers_Page :: struct {
	builtin_toggle_r: [3]Rect,
	builtin_row_r:    [3]Rect,
	acp_ids:          [PROVIDERS_ACP_MAX]string,
	acp_toggle_r:     [PROVIDERS_ACP_MAX]Rect,
	acp_row_r:        [PROVIDERS_ACP_MAX]Rect,
	acp_n:            int,
	// Detail view (empty open_id = provider list)
	open_id_buf:      [96]u8,
	open_id_len:      int,
	back_r:           Rect,
	search:           Text_Field,
	model_ids:        [PROVIDERS_MODEL_MAX][PROVIDERS_MODEL_ID_CAP]u8,
	model_id_lens:    [PROVIDERS_MODEL_MAX]int,
	model_toggle_r:   [PROVIDERS_MODEL_MAX]Rect,
	model_row_r:      [PROVIDERS_MODEL_MAX]Rect,
	model_n:          int,
}

when ODIN_TEST {
	@(private = "file", thread_local) g_providers_page: Providers_Page
} else {
	@(private = "file") g_providers_page: Providers_Page
}

P_Str :: enum u8 {
	Title,
	Other_Agents,
	Hidden,
	Search_Models,
	No_Models,
	No_Match,
}

PROVIDER_STRINGS := [Locale][P_Str]string{
	.EN = {
		.Title         = "Providers",
		.Other_Agents  = "Other agents",
		.Hidden        = "Hidden from the model picker",
		.Search_Models = "Search models",
		.No_Models     = "No models found",
		.No_Match      = "No models match",
	},
	.ES = {
		.Title         = "Proveedores",
		.Other_Agents  = "Otros agentes",
		.Hidden        = "Oculto en el selector de modelos",
		.Search_Models = "Buscar modelos",
		.No_Models     = "No se encontraron modelos",
		.No_Match      = "Ningún modelo coincide",
	},
	.ZH = {
		.Title         = "提供商",
		.Other_Agents  = "其他智能体",
		.Hidden        = "在模型选择器中隐藏",
		.Search_Models = "搜索模型",
		.No_Models     = "未找到模型",
		.No_Match      = "没有匹配的模型",
	},
}

providers_str :: proc(loc: Locale, id: P_Str) -> string {
	return PROVIDER_STRINGS[loc][id]
}

providers_settings_title :: proc(loc: Locale) -> string {
	return providers_str(loc, .Title)
}

providers_detail_open :: proc() -> bool {
	return g_providers_page.open_id_len > 0
}

providers_open_id :: proc() -> string {
	return string(g_providers_page.open_id_buf[:g_providers_page.open_id_len])
}

@(private = "file")
providers_open_detail :: proc(app: ^App_State, id: string) {
	u := &g_providers_page
	n := min(len(id), len(u.open_id_buf))
	u.open_id_len = copy(u.open_id_buf[:], id[:n])
	field_clear(&u.search)
	u.search = {}
	u.model_n = 0
	u.back_r = {}
	if app != nil {
		app.settings_scroll.offset = 0
		scroll_area_still(&app.settings_scroll)
	}
}

@(private = "file")
providers_close_detail :: proc(app: ^App_State) {
	u := &g_providers_page
	u.open_id_len = 0
	field_clear(&u.search)
	u.search = {}
	u.model_n = 0
	u.back_r = {}
	if app != nil {
		app.settings_scroll.offset = 0
		scroll_area_still(&app.settings_scroll)
	}
}

providers_settings_reset :: proc() {
	u := &g_providers_page
	u.open_id_len = 0
	field_clear(&u.search)
	u.search = {}
	u.model_n = 0
	u.back_r = {}
}

@(private = "file")
providers_builtin_from_id :: proc(id: string) -> (Agent_Provider, bool) {
	switch id {
	case "claude": return .Claude, true
	case "codex":  return .Codex, true
	case "gemini", "antigravity": return .Antigravity, true
	}
	return .Claude, false
}

@(private = "file")
providers_provider_meta :: proc(id: string) -> (label: string, logo: Logo_Kind) {
	if strings.has_prefix(id, ACP_MODEL_PREFIX) {
		if m, ok := acp_manifest_by_id(strings.trim_prefix(id, ACP_MODEL_PREFIX)); ok do return m.name, m.logo
		return id, .None
	}
	if p, ok := providers_builtin_from_id(id); ok do return agent_provider_label(p), model_logo_for_provider(p)
	return id, .None
}

// The installed ACP agents, one entry per agent (the catalog also holds models inside an agent).
@(private = "file")
providers_collect_acp_from :: proc(specs: []Model_Spec) -> (ids: [PROVIDERS_ACP_MAX]string, n: int) {
	seen := make([dynamic]string, 0, 8, context.temp_allocator)
	for m in specs {
		if m.provider != .Acp do continue
		base, _ := acp_model_split(m.id)
		if len(base) == 0 do continue
		dup := false
		for s in seen do if s == base do dup = true
		if dup || n >= PROVIDERS_ACP_MAX do continue
		append(&seen, base)
		ids[n] = base
		n += 1
	}
	return
}

@(private = "file")
providers_collect_acp :: proc() -> (ids: [PROVIDERS_ACP_MAX]string, n: int) {
	return providers_collect_acp_from(model_bank_all_specs())
}

@(private = "file")
Providers_Model_Row :: struct {
	id:    string, // full picker/launch ID
	label: string,
}

@(private = "file")
providers_collect_models :: proc(open_id: string, allocator := context.temp_allocator) -> []Providers_Model_Row {
	out := make([dynamic]Providers_Model_Row, 0, 64, allocator)
	if strings.has_prefix(open_id, ACP_MODEL_PREFIX) {
		for m in acp_models_for(open_id) {
			name, _ := acp_model_name(m)
			label := len(name) > 0 ? name : m.id
			append(&out, Providers_Model_Row{
				id    = fmt.tprintf("%s/%s", open_id, m.id),
				label = label,
			})
		}
	} else if p, ok := providers_builtin_from_id(open_id); ok {
		for m in model_catalog_slice() do if m.provider == p do append(&out, Providers_Model_Row{id = m.id, label = m.label})
	}
	return out[:]
}

@(private = "file")
providers_send_builtin :: proc(app: ^App_State, p: Agent_Provider, on: bool) {
	agent_defaults_set_enabled(p, on)
	if !daemon_client_connected(&app.client) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"agent_defaults_set","agent":`)
	json_write_str(&sb, provider_name(p))
	strings.write_string(&sb, `,"enabled":`)
	strings.write_string(&sb, on ? "true" : "false")
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

@(private = "file")
providers_send_acp :: proc(app: ^App_State, id: string, on: bool) {
	agent_defaults_set_acp_enabled(id, on)
	if !daemon_client_connected(&app.client) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"agent_defaults_set","acp_agent":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"enabled":`)
	strings.write_string(&sb, on ? "true" : "false")
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

@(private = "file")
providers_draw_row :: proc(
	dl: ^Draw_List, loc: Locale, px, y, pw: f32, th: ^Theme, live: bool, mx, my: f32,
	label: string, logo: Logo_Kind, on: bool,
) -> (next_y: f32, sw_r, row_r: Rect) {
	row_h: f32 = on ? 44.0 : 60.0
	rr := Rect{px, y, pw, row_h}
	row_r = rr
	hov := live && rect_contains(rr, mx, my)
	if hov do draw_rect(dl, Rect{rr.x - 8, rr.y + 2, rr.w + 16, rr.h - 4}, th.hover_fill, 8.0)

	if logo != .None do draw_agent_logo(dl, logo, px + 8, y + 18, 14.0, agent_logo_tint(logo, th))
	tx := px + 26
	text_w := max(0, pw - 94)
	draw_text_ellipsized(dl, label, tx, Rect{tx, y + 6, text_w, 20}, text_w, 13.5, on ? th.text : th.text_muted, .Regular)
	if !on {
		draw_text_ellipsized(dl, providers_str(loc, .Hidden), tx, Rect{tx, y + 25, text_w, 18}, text_w, 12.0, th.text_muted, .Regular)
	}
	sw_y := y + (on ? 12.0 : 20.0)
	draw_ui_icon(dl, .Chevron_Right, px + pw - 52.0, sw_y + 10.0, 12.0, th.text_muted)
	sw_r = Rect{px + pw - 34.0, sw_y, 34.0, 20.0}
	draw_settings_switch(dl, sw_r, on, live && rect_contains(sw_r, mx, my), th)
	return y + row_h, sw_r, rr
}

providers_settings_title_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, w: f32, th: ^Theme, mx, my: f32, live: bool) {
	u := &g_providers_page
	label, _ := providers_provider_meta(providers_open_id())
	u.back_r = Rect{px - 6.0, y - 2.0, 28.0 + measure_text(label, 17.0, .Medium) + 8.0, 28.0}
	hov := live && rect_contains(u.back_r, mx, my)
	if hov do draw_rect(dl, u.back_r, th.hover_fill, 8.0)
	draw_ui_icon(dl, .Chevron_Left, px + 6.0, y + 12.0, 13.0, hov ? th.text : th.text_secondary)
	draw_text_ellipsized(dl, label, px + 22.0, Rect{px + 22.0, y, max(0, w - 22.0), 24.0}, max(0, w - 22.0), 17.0, th.text, .Medium)
	tip(u.back_r, providers_settings_title(app.locale), "Esc", 9500, !live)
}

providers_settings_title_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_providers_page
	if !providers_detail_open() do return false
	if u.back_r.w > 0 && rect_contains(u.back_r, x, y) {
		providers_close_detail(app)
		return true
	}
	return false
}

@(private = "file")
providers_detail_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	loc := app.locale
	u := &g_providers_page
	u.model_n = 0

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	live := is_top && rect_contains(vp, mx, my)

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	y := pane.y + 66 - scroll_shown(sa)

	// Search field
	sr := Rect{px, y, pw, 36.0}
	s_hov := live && rect_contains(sr, mx, my)
	ff_field_box(dl, sr, true, s_hov, th, 10.0)
	draw_ui_icon(dl, .Search_Md, sr.x + 16.0, sr.y + sr.h * 0.5, 13.0, th.text_muted)
	ime: [4]f32
	text_r := Rect{sr.x + 32.0, sr.y, max(0, sr.w - 44.0), sr.h}
	_ = ff_line_draw(dl, text_r, &u.search, providers_str(loc, .Search_Models), true, th, &ime, 13.0)
	y += 36.0 + 12.0

	open_id := providers_open_id()
	rows := providers_collect_models(open_id, context.temp_allocator)
	q := strings.trim_space(field_str(&u.search))
	shown := 0
	for row in rows {
		if len(q) > 0 && !contains_ci(row.label, q) && !contains_ci(row.id, q) do continue
		if u.model_n >= PROVIDERS_MODEL_MAX do break
		idx := u.model_n
		u.model_n += 1
		nid := min(len(row.id), PROVIDERS_MODEL_ID_CAP)
		u.model_id_lens[idx] = copy(u.model_ids[idx][:], row.id[:nid])

		if shown > 0 do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		rr := Rect{px, y, pw, 44.0}
		u.model_row_r[idx] = rr
		on := agent_defaults_model_enabled(row.id)
		rhov := live && rect_contains(rr, mx, my)
		if rhov do draw_rect(dl, Rect{rr.x - 8.0, rr.y + 2.0, rr.w + 16.0, rr.h - 4.0}, th.hover_fill, 8.0)
		text_w := max(0.0, pw - 50.0)
		draw_text_ellipsized(dl, row.label, px + 2.0, Rect{px + 2.0, rr.y, text_w, rr.h}, text_w, 13.0, on ? th.text : th.text_muted, .Regular)
		sw_r := Rect{px + pw - 34.0, rr.y + 12.0, 34.0, 20.0}
		u.model_toggle_r[idx] = sw_r
		draw_settings_switch(dl, sw_r, on, live && rect_contains(sw_r, mx, my), th)
		y += 44.0
		shown += 1
	}
	if shown == 0 {
		msg := len(rows) == 0 ? providers_str(loc, .No_Models) : providers_str(loc, .No_Match)
		draw_text_ellipsized(dl, msg, px, Rect{px, y + 8.0, pw, 22.0}, pw, 13.0, th.text_muted, .Regular)
		y += 36.0
	} else {
		y += 10.0
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 6.0 - vp.y + scroll_shown(sa)
	if over := max(0.0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	return anim
}

providers_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	if providers_detail_open() do return providers_detail_draw(dl, app, pane, th, mx, my, is_top, dt)

	loc := app.locale
	u := &g_providers_page
	u.builtin_toggle_r = {}
	u.builtin_row_r = {}
	u.acp_n = 0
	u.back_r = {}

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	live := is_top && rect_contains(vp, mx, my)

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	y := pane.y + 66 - scroll_shown(sa)

	builtin := [3]Agent_Provider{.Claude, .Codex, .Antigravity}
	for p, i in builtin {
		if i > 0 do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		on := agent_defaults_enabled(p)
		next, sw_r, row_r := providers_draw_row(dl, loc, px, y, pw, th, live, mx, my, agent_provider_label(p), model_logo_for_provider(p), on)
		u.builtin_toggle_r[i] = sw_r
		u.builtin_row_r[i] = row_r
		y = next
	}

	acp_ids, acp_n := providers_collect_acp()
	if acp_n > 0 {
		y += 18
		draw_text_ellipsized(dl, providers_str(loc, .Other_Agents), px, Rect{px, y, pw, 20}, pw, 12.5, th.text_muted, .Medium)
		y += 26
		for id, i in acp_ids[:acp_n] {
			if i > 0 do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
			manifest, has := acp_manifest_by_id(strings.trim_prefix(id, ACP_MODEL_PREFIX))
			label := has ? manifest.name : id
			logo: Logo_Kind = has ? manifest.logo : .None
			on := agent_defaults_acp_enabled(id)
			next, sw_r, row_r := providers_draw_row(dl, loc, px, y, pw, th, live, mx, my, label, logo, on)
			u.acp_ids[i] = id
			u.acp_toggle_r[i] = sw_r
			u.acp_row_r[i] = row_r
			u.acp_n += 1
			y = next
		}
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 16 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	return anim
}

providers_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if app.settings_tab != .Providers || !settings_on_top(app) || !providers_detail_open() do return false
	fld := &g_providers_page.search
	has_cmd := (ev.mods & MOD_CMD) != 0
	#partial switch ev.key {
	case .Escape:
		providers_close_detail(app)
		return true
	case .V:
		if has_cmd {
			buf: [4096]u8
			n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
			if n > 0 do field_append_text(fld, strings.trim_space(string(buf[:n])))
			return true
		}
	case .C, .X:
		if has_cmd {
			sel := field_selected_text(fld)
			if len(sel) > 0 {
				b := transmute([]u8)sel
				diri_os_clipboard_set(raw_data(b), i32(len(b)))
				if ev.key == .X do field_delete_selection(fld)
			}
			return true
		}
	}
	field_handle_event(fld, ev)
	return true
}

providers_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if app.settings_tab != .Providers || !settings_on_top(app) || !providers_detail_open() do return false
	field_handle_event(&g_providers_page.search, ev)
	return true
}

providers_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_providers_page
	if providers_detail_open() {
		if u.back_r.w > 0 && rect_contains(u.back_r, x, y) {
			providers_close_detail(app)
			return true
		}
		for i in 0 ..< u.model_n {
			if u.model_row_r[i].w > 0 && rect_contains(u.model_row_r[i], x, y) {
				id := string(u.model_ids[i][:u.model_id_lens[i]])
				agent_defaults_set_model_enabled(id, !agent_defaults_model_enabled(id))
				return true
			}
		}
		return false
	}

	builtin := [3]Agent_Provider{.Claude, .Codex, .Antigravity}
	for p, i in builtin {
		if u.builtin_toggle_r[i].w > 0 && rect_contains(u.builtin_toggle_r[i], x, y) {
			providers_send_builtin(app, p, !agent_defaults_enabled(p))
			return true
		}
		if u.builtin_row_r[i].w > 0 && rect_contains(u.builtin_row_r[i], x, y) {
			providers_open_detail(app, provider_name(p))
			return true
		}
	}
	for i in 0 ..< u.acp_n {
		if u.acp_toggle_r[i].w > 0 && rect_contains(u.acp_toggle_r[i], x, y) {
			id := u.acp_ids[i]
			providers_send_acp(app, id, !agent_defaults_acp_enabled(id))
			return true
		}
		if u.acp_row_r[i].w > 0 && rect_contains(u.acp_row_r[i], x, y) {
			providers_open_detail(app, u.acp_ids[i])
			return true
		}
	}
	return false
}

@(test)
test_providers_settings_switches_follow_and_hide_picker_rows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	cat := [3]Model_Spec{
		{id = "claude-opus-5-5", label = "Claude Opus", provider = .Claude},
		{id = "gpt-5.4", label = "GPT-5.4", provider = .Codex},
		{id = "acp:grok-build", label = "Grok", provider = .Acp, logo_id = .Grok},
	}
	testing.expect(t, agent_defaults_enabled(.Codex) && agent_defaults_acp_enabled("acp:grok-build"))
	app := new(App_State)
	defer free(app)
	providers_settings_reset()
	g_providers_page.builtin_toggle_r[1] = Rect{100, 100, 34, 20}
	g_providers_page.acp_ids[0] = "acp:grok-build"
	g_providers_page.acp_toggle_r[0] = Rect{100, 200, 34, 20}
	g_providers_page.acp_n = 1
	testing.expect(t, providers_settings_click(app, 110, 110))
	testing.expect(t, providers_settings_click(app, 110, 210))
	testing.expect(t, !agent_defaults_enabled(.Codex))
	testing.expect(t, !agent_defaults_acp_enabled("acp:grok-build"))
	tabs, tn := picker_tabs_for_test(cat[:])
	for tab in tabs[:tn] {
		for r in picker_rows_for(cat[:], "", tab) {
			if r.kind != .Model do continue
			testing.expect(t, cat[r.mi].provider != .Codex, "disabled Codex hidden from picker")
			testing.expect(t, cat[r.mi].id != "acp:grok-build", "disabled Grok hidden from picker")
		}
	}
	// Clicking again turns them back on.
	testing.expect(t, providers_settings_click(app, 110, 110))
	testing.expect(t, providers_settings_click(app, 110, 210))
	testing.expect(t, agent_defaults_enabled(.Codex))
	testing.expect(t, agent_defaults_acp_enabled("acp:grok-build"))
	// ACP agents are listed once each, even when the catalog also holds models inside them.
	ids, n := providers_collect_acp_from([]Model_Spec{
		{id = "acp:opencode", provider = .Acp},
		{id = "acp:grok-build", provider = .Acp},
		{id = "acp:grok-build/grok-4", provider = .Acp},
		{id = "claude-opus-5-5", provider = .Claude},
	})
	testing.expect_value(t, n, 2)
	testing.expect(t, ids[0] == "acp:opencode" && ids[1] == "acp:grok-build")
	for loc in Locale {
		testing.expect(t, len(providers_settings_title(loc)) > 0)
		for s in P_Str do testing.expect(t, len(providers_str(loc, s)) > 0)
	}
}

@(test)
test_providers_model_switches_hide_models_from_picker :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	acp_models_keep("grok-pvtest", {
		{id = "grok-4.7", name = "grok-4.7"},
		{id = "grok-4.6", name = "grok-4.6"},
	})
	cat := [2]Model_Spec{
		{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude},
		{id = "acp:grok-pvtest", label = "Grok", provider = .Acp, logo_id = .Grok},
	}
	app := new(App_State)
	defer free(app)
	providers_settings_reset()
	// Built-in model: shown by default, hidden once switched off, back once on.
	testing.expect(t, agent_defaults_model_enabled("claude-opus-5-5"))
	testing.expect(t, len(picker_rows_for(cat[:], "claude", picker_provider_tab_test(.Claude))) > 0)
	providers_open_detail(app, "claude")
	testing.expect(t, providers_detail_open())
	g_providers_page.model_id_lens[0] = copy(g_providers_page.model_ids[0][:], "claude-opus-5-5")
	g_providers_page.model_row_r[0] = Rect{300, 100, 400, 44}
	g_providers_page.model_n = 1
	testing.expect(t, providers_settings_click(app, 320, 120))
	testing.expect(t, !agent_defaults_model_enabled("claude-opus-5-5"))
	tabs, n := picker_tabs_for_test(cat[:])
	for tab in tabs[:n] do for r in picker_rows_for(cat[:], "", tab) do testing.expect(t, r.kind != .Model || cat[r.mi].id != "claude-opus-5-5", "disabled model hidden from picker")
	testing.expect_value(t, len(picker_rows_for(cat[:], "claude", picker_provider_tab_test(.Claude))), 0)
	// Back goes to the provider list.
	g_providers_page.back_r = Rect{0, 0, 100, 30}
	testing.expect(t, providers_settings_title_click(app, 10, 10))
	testing.expect(t, !providers_detail_open())

	// ACP model: "acp:grok-pvtest/grok-4.7" is listed and toggled independently.
	grok_subs :: proc(rows: []Picker_Row) -> (ids: [4]string, n: int) {
		for r in rows do if r.kind == .Sub && n < len(ids) {
			ids[n] = r.sub.id
			n += 1
		}
		return
	}
	before, bn := grok_subs(picker_rows_for(cat[:], "grok", picker_acp_tab_test(cat[1])))
	testing.expect_value(t, bn, 2)
	agent_defaults_set_model_enabled("acp:grok-pvtest/grok-4.7", false)
	after, an := grok_subs(picker_rows_for(cat[:], "grok", picker_acp_tab_test(cat[1])))
	testing.expect_value(t, an, 1)
	testing.expect(t, an == 1 && after[0] == "grok-4.6", "disabled ACP model hidden from search")
	models := providers_collect_models("acp:grok-pvtest", context.temp_allocator)
	testing.expect_value(t, len(models), 2)
	testing.expect(t, models[0].id == "acp:grok-pvtest/grok-4.7" && models[0].label == "grok-4.7")
}

// DIRI_PROVIDERS_PNG=<dir> writes frames of the provider list, a provider's model view and its search.
@(test)
test_providers_detail_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/providers-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PROVIDERS_PNG", context.allocator)
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
		providers_settings_reset()
		agent_defaults_reset_test()
	}
	agent_defaults_reset_test()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) {for _ in 0 ..< 40 do _ = frame(f)}
	click :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(f)
	}
	shot :: proc(f: ^F, png: string, has_png: bool, name: string) {
		if !has_png do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", png, name), f.qc, f.w, f.h, &bg[0])
	}
	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	providers_settings_reset()
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Providers
	g_app.settings_scroll.offset = 0
	settle(&f)
	shot(&f, png, has_png, "01-providers")

	// Click the Claude Code row to open its models.
	row := g_providers_page.builtin_row_r[0]
	if !testing.expect(t, row.w > 0, "provider row drawn") do return
	click(&f, row.x + 40.0, row.y + row.h * 0.5)
	testing.expect(t, providers_detail_open() && providers_open_id() == "claude")
	settle(&f)
	testing.expect(t, g_providers_page.model_n > 0, "models listed")
	shot(&f, png, has_png, "02-claude-models")

	// Search narrows the rows; toggling a row hides it from the picker.
	ev := Event{kind = .Text, text_len = i32(len("opus"))}
	copy(ev.text[:], "opus")
	_ = frame(&f, ev)
	settle(&f)
	testing.expect(t, g_providers_page.model_n > 0 && g_providers_page.model_n <= 3, "search narrows models")
	shot(&f, png, has_png, "03-search")
	model_id := string(g_providers_page.model_ids[0][:g_providers_page.model_id_lens[0]])
	click(&f, g_providers_page.model_row_r[0].x + 40.0, g_providers_page.model_row_r[0].y + 20.0)
	testing.expect(t, !agent_defaults_model_enabled(model_id), "row click switches its model off")
	shot(&f, png, has_png, "04-model-off")

	// The provider title/arrow goes back to the list (and must be drawn, not cleared by the page).
	testing.expect(t, g_providers_page.back_r.w > 0, "back title hit area exists")
	click(&f, g_providers_page.back_r.x + 30.0, g_providers_page.back_r.y + 14.0)
	testing.expect(t, !providers_detail_open(), "clicking the provider name/arrow returns to the provider list")
	shot(&f, png, has_png, "05-back-to-list")

	// A long ACP model list lists every model and scrolls to the end.
	models := make([dynamic]Acp_Model, 0, 60, context.temp_allocator)
	for k in 0 ..< 55 do append(&models, Acp_Model{id = fmt.tprintf("model-%02d", k), name = fmt.tprintf("Model %02d", k)})
	acp_models_keep("ztest", models[:])
	providers_open_detail(&g_app, "acp:ztest")
	settle(&f)
	testing.expect_value(t, g_providers_page.model_n, 55)
	_ = frame(&f, Event{kind = .Scroll, x = g_providers_page.model_row_r[0].x + 40.0, y = g_providers_page.model_row_r[0].y + 20.0, dy = -400})
	settle(&f)
	testing.expect(t, g_app.settings_scroll.offset > 0, "wheel scrolls the model list")
	testing.expect(t, g_providers_page.model_n == 55, "all models remain listed while scrolled")
}
