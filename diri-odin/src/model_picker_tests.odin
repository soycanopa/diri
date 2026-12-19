package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"
import "core:testing"

// The model picker through the real app_frame (headless Metal): one list, search, the
// Intelligence slider (click, drag, arrows), and its entrance and exit.
// DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_picker_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-picker-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return

	open :: proc(settle := 30) {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_picker_open_reset(&g_app)
		sc_settle(settle)
	}
	popup :: proc() -> Rect {
		top, _ := behavior_top_overlay(&g_app.beh)
		return top.bounds
	}
	move :: proc(x, y: f32, settle := 3) {
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_settle(settle)
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}
	cat := model_catalog_slice()
	// Claude's levels, as `claude` reports them (the test catalog has none).
	saved_eff := make([]Effort_Set, len(cat), context.temp_allocator)
	for &m, i in cat {
		saved_eff[i] = m.efforts
		if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
	}
	defer for &m, i in model_catalog_slice() do if i < len(saved_eff) do m.efforts = saved_eff[i]
	spec := model_current(&g_app)
	if !testing.expect(t, spec.provider == .Claude, "a Claude model is chosen") do return
	effort_select(.Claude, .High)
	// Two other chats ran Sonnet and a GPT model more recently: they lead the list.
	sonnet, gpt := "", ""
	for m in cat {
		if m.provider == .Claude && len(sonnet) == 0 && contains_ci(m.label, "sonnet") do sonnet = m.id
		if m.provider == .Codex && len(gpt) == 0 do gpt = m.id
	}
	if !testing.expect(t, len(sonnet) > 0 && len(gpt) > 0, "catalog has Sonnet and a GPT") do return
	ths := g_app.client.state.threads[:]
	if !testing.expect(t, len(ths) >= 3) do return
	now := diri_now_unix()
	ths[1].model_id, ths[1].updated_at = strings.clone(sonnet), now + 20
	ths[2].model_id, ths[2].updated_at = strings.clone(gpt), now + 10

	// Entrance: 80 ms, fade and a 4 px slide out of the button; one shot per 60 Hz frame.
	open(0)
	for i in 0 ..< 7 {
		sc_shot(fmt.tprintf("00-opening-%d", i))
		sc_frame()
	}
	sc_settle()
	sc_shot("01-open")
	testing.expect(t, popup().w == PICKER_W, "provider tabs above one provider's list")
	claude_tab := picker_provider_tab_test(.Claude)
	codex_tab := picker_provider_tab_test(.Codex)
	favorites_tab := picker_favorites_tab_test()
	testing.expect(t, picker_tab_eq_test(g_picker.tab, claude_tab), "opens on Claude")
	rec := picker_rows_test(cat)
	testing.expect(t, len(rec) > 0 && cat[rec[0]].provider == .Claude, "the Claude tab lists Claude models")

	// Provider tabs: Favorites first, then active providers; each tab lists only its provider.
	tabs, tn := picker_tabs_for_test(cat)
	testing.expect(t, tn >= 2 && picker_tab_eq_test(tabs[0], favorites_tab), "tab bar starts with Favorites")
	tab_click :: proc(popup_r: Rect, cat_: []Model_Spec, tab: Picker_Tab) {
		rects, ts, n := picker_tabs_layout_test(popup_r, cat_)
		for i in 0 ..< n {
			if !picker_tab_eq_test(ts[i], tab) do continue
			cx, cy := rects[i].x + rects[i].w * 0.5, rects[i].y + rects[i].h * 0.5
			sc_frame(Event{kind = .Mouse_Move, x = cx, y = cy})
			sc_frame(Event{kind = .Mouse_Down, x = cx, y = cy, key = Key_Code(1)})
			sc_frame(Event{kind = .Mouse_Up, x = cx, y = cy})
			sc_settle(4)
			return
		}
	}
	tab_click(popup(), cat, codex_tab)
	sc_shot("01b-codex-tab")
	testing.expect(t, picker_tab_eq_test(g_picker.tab, codex_tab))
	for i in picker_rows_test(cat) do testing.expect_value(t, cat[i].provider, .Codex)
	tab_click(popup(), cat, favorites_tab)
	sc_shot("01c-favorites-empty")
	testing.expect(t, picker_tab_eq_test(g_picker.tab, favorites_tab))
	testing.expect_value(t, len(picker_rows_test(cat)), 0)
	testing.expect_value(t, g_app.beh.overlay_count, 1) // empty Favorites stays open
	tab_click(popup(), cat, claude_tab)
	testing.expect(t, picker_tab_eq_test(g_picker.tab, claude_tab))
	// Star the first real Claude model, then see it listed on Favorites.
	star_rows := picker_kinds_test(cat)
	crypto_row: Picker_Row
	have_star := false
	for r in star_rows {
		if r.kind == .Model {
			crypto_row = r
			have_star = true
			break
		}
	}
	if !testing.expect(t, have_star, "a Claude model row sits under Default") do return
	star_id := cat[crypto_row.mi].id
	vr := picker_list_vp_test(popup(), cat, true)
	rr := picker_row_rect_test(vr, crypto_row)
	sr := picker_star_rect_test(rr)
	sc_frame(Event{kind = .Mouse_Move, x = sr.x + sr.w * 0.5, y = sr.y + sr.h * 0.5})
	sc_frame(Event{kind = .Mouse_Down, x = sr.x + sr.w * 0.5, y = sr.y + sr.h * 0.5, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = sr.x + sr.w * 0.5, y = sr.y + sr.h * 0.5})
	sc_settle(4)
	sc_shot("01d-starred")
	testing.expect(t, agent_defaults_model_favorite(star_id), "the star saves the model")
	testing.expect(t, picker_tab_eq_test(g_picker.tab, claude_tab), "starring stays on the tab")
	testing.expect_value(t, g_app.beh.overlay_count, 1)
	tab_click(popup(), cat, favorites_tab)
	sc_shot("01e-favorites")
	fav_rows := picker_kinds_test(cat)
	testing.expect(t, len(fav_rows) == 1 && fav_rows[0].kind == .Model && cat[fav_rows[0].mi].id == star_id, "Favorites lists the starred model")
	// Clicking the filled star in Favorites removes it again.
	fr := picker_row_rect_test(picker_list_vp_test(popup(), cat, true), fav_rows[0])
	fs := picker_star_rect_test(fr)
	sc_frame(Event{kind = .Mouse_Down, x = fs.x + fs.w * 0.5, y = fs.y + fs.h * 0.5, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = fs.x + fs.w * 0.5, y = fs.y + fs.h * 0.5})
	sc_settle(4)
	testing.expect(t, !agent_defaults_model_favorite(star_id), "the star removes the favorite")
	testing.expect_value(t, len(picker_rows_test(cat)), 0)
	tab_click(popup(), cat, claude_tab)

	tr := model_picker_slider_rect(popup(), cat)
	if !testing.expect(t, tr.w > 0, "Claude's levels make a slider") do return
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)

	// Hover a row, then the track: the bubble previews the level under the pointer.
	p := popup()
	lv := picker_list_vp_test(p, cat, true)
	move(p.x + 80, lv.y + PICKER_ROW * 1.5)
	sc_shot("02-row-hover")
	gif := 0
	g :: proc(n: ^int) {sc_shot(fmt.tprintf("g-%03d", n^)); n^ += 1}
	for i in 0 ..= 12 { // the pointer walks right along the track
		sc_frame(Event{kind = .Mouse_Move, x = tr.x + tr.w * (0.1 + 0.07 * f32(i)), y = tr.y + tr.h * 0.5})
		for _ in 0 ..< 3 {sc_frame(); g(&gif)}
	}
	move(tr.x + tr.w * 0.75, tr.y + tr.h * 0.5, 20)
	sc_shot("03-slider-hover")

	// Click near the right end: that level, and the menu stays open.
	x := tr.x + tr.w - 6
	sc_frame(Event{kind = .Mouse_Down, x = x, y = tr.y + tr.h * 0.5, key = Key_Code(1)})
	for _ in 0 ..< 12 {sc_frame(); g(&gif)}
	sc_shot("03b-max")
	sc_settle(30)
	sc_shot("03c-max-settled")
	testing.expect_value(t, effort_selected(.Claude), opts[n - 1])
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	sc_key(.Right)
	sc_settle(5)
	testing.expect_value(t, effort_selected(.Claude), opts[n - 1]) // already at the model's top level
	// Drag left while pressed: it follows the pointer and snaps to levels.
	for i in 1 ..= 16 {
		sc_frame(Event{kind = .Mouse_Move, x = x + (tr.x + tr.w * 0.36 - x) * f32(i) / 16, y = tr.y + tr.h * 0.5})
		g(&gif)
	}
	sc_shot("04-dragging")
	sc_frame(Event{kind = .Mouse_Up, x = tr.x + tr.w * 0.36, y = tr.y + tr.h * 0.5})
	for _ in 0 ..< 20 {sc_frame(); g(&gif)}
	want := opts[int(f32(n - 1) * (tr.w * 0.36 - PICKER_SL_INSET) / (tr.w - PICKER_SL_INSET * 2) + 0.5)]
	testing.expect_value(t, effort_selected(.Claude), want)
	move(p.x + 80, p.y + PICKER_PAD + PICKER_TABS_H + PICKER_PAD + 10)
	sc_shot("05-released")

	// Arrows step it.
	before := effort_selected(.Claude)
	sc_key(.Right)
	sc_settle()
	testing.expect(t, effort_selected(.Claude) > before, "→ raises it")
	sc_shot("06-arrow")

	// Search ranks across providers and forgives: "op55" is Opus 5.5.
	typed("op55")
	sc_shot("07-search-fuzzy")
	if hits := picker_rows_test(cat); testing.expect(t, len(hits) > 0, "op55 matches") do testing.expect(t, contains_ci(cat[hits[0]].label, "opus"), "Opus first")
	for _ in 0 ..< 4 do sc_key(.Backspace)
	// A level after the name: shown on the rows that have it, and set on Enter.
	typed("son")
	sc_shot("07-search")
	for r in picker_rows_test(cat) do testing.expect(t, contains_ci(cat[r].label, "son"), "no scattered-letter matches")
	typed(" hi") // half-typed: the list doesn't empty
	testing.expect(t, len(picker_rows_test(cat)) > 0, "half-typed level keeps the rows")
	typed("gh")
	sc_shot("07-search-level")
	sc_key(.Enter)
	testing.expect_value(t, model_selected_id(), sonnet)
	testing.expect_value(t, effort_selected(.Claude), Effort_Level.High)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	model_select_id(&g_app, "claude-opus-5-5")
	open()
	typed("zzz")
	sc_shot("08-no-match")
	sc_key(.Escape)
	testing.expect(t, g_picker.qn == 0 && g_app.beh.overlay_count > 0, "Escape clears the search first")

	// Exit: 60 ms fade after Escape closes it.
	sc_key(.Escape)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	g_app.dark_mode = false
	open()
	sc_shot("09-light")
	sc_frame(Event{kind = .Key_Down, key = .Escape})
	sc_shot("10-closing")
	sc_settle()
	testing.expect(t, !g_picker.shown, "gone after the fade")
}

// A newer Codex is out: one row under Codex's models offers it; Enter starts the update and the
// menu stays open to show it; a failed update offers to try again; a finished one removes the row.
// DIRI_PICKER_PNG=<dir> also writes the frames.
@(test)
test_model_picker_codex_update_row :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/model-picker-codex-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_PICKER_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	saved_upd := g_codex_update
	defer {
		g_codex_update = saved_upd
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return
	cat := model_catalog_slice()

	update_row :: proc(cat: []Model_Spec) -> int {
		for r, k in picker_kinds_test(cat) do if r.kind == .Update do return k
		return -1
	}
	g_codex_update = {}
	codex_update_apply(false, false, "0.173.0", "0.177.4")
	g_app.beh.overlay_count = 0
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(cat)), roving_index = i32(model_row_by_id(model_selected_id()))})
	model_picker_open_reset(&g_app)
	sc_settle(30)
	picker_switch_tab_test(cat, picker_provider_tab_test(.Codex))
	sc_settle(5)
	k := update_row(cat)
	if !testing.expect(t, k > 0, "the update row is listed") do return
	rows := picker_kinds_test(cat)
	testing.expect(t, rows[k - 1].kind == .Model && cat[rows[k - 1].mi].provider == .Codex, "right under Codex's models")
	g_picker.at, g_picker.reveal = k, true
	sc_settle(20)
	sc_shot("codex-1-available")

	sc_key(.Enter)
	sc_settle(10)
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Running)
	testing.expect(t, g_app.beh.overlay_count > 0, "the menu stays open")
	sc_shot("codex-2-updating")

	codex_update_apply(true, false, "0.173.0", "0.177.4")
	sc_settle(10)
	sc_shot("codex-3-failed")

	codex_update_apply(true, true, "0.177.4", "0.177.4")
	sc_settle(10)
	testing.expect_value(t, update_row(cat), -1)
	sc_shot("codex-4-updated")
}


@(test)
test_model_picker_tabs_and_favorites_rows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	acp_models_keep("pickfavtest", {
		{id = "alpha", name = "PickFav Alpha"},
		{id = "beta", name = "PickFav Beta"},
	})
	cat := [5]Model_Spec{
		{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude},
		{id = "gpt-5.4", label = "GPT-5.4", provider = .Codex},
		{id = "gemini-4-neon-high", label = "Gemini 4 Neon", provider = .Antigravity},
		{id = "acp:pickfavtest", label = "PickFav", provider = .Acp, logo_id = .None},
		{id = "acp:grok-build", label = "Grok", provider = .Acp, logo_id = .Grok},
	}
	claude_tab := picker_provider_tab_test(.Claude)
	codex_tab := picker_provider_tab_test(.Codex)
	anti_tab := picker_provider_tab_test(.Antigravity)
	fav_tab := picker_favorites_tab_test()
	pick_tab := picker_acp_tab_test(cat[3])
	grok_tab := picker_acp_tab_test(cat[4])
	// Favorites first, then active providers, then one tab per active ACP agent with its logo.
	tabs, n := picker_tabs_for_test(cat[:])
	testing.expect(t, n == 6, "six tabs")
	if n == 6 {
		testing.expect(t, picker_tab_eq_test(tabs[0], fav_tab), "Favorites is first")
		testing.expect(t, picker_tab_eq_test(tabs[1], claude_tab) && picker_tab_eq_test(tabs[2], codex_tab) && picker_tab_eq_test(tabs[3], anti_tab), "built-in providers follow")
		testing.expect(t, picker_tab_eq_test(tabs[4], pick_tab) && picker_tab_eq_test(tabs[5], grok_tab), "ACP agents get their own tabs")
		testing.expect(t, tabs[5].logo == .Grok && tabs[4].logo == .None, "ACP tab carries the agent logo")
	}
	claude_rows := picker_rows_for(cat[:], "", claude_tab)
	testing.expect(t, len(claude_rows) >= 2 && claude_rows[0].kind == .Cli_Default && claude_rows[0].prov == .Claude, "Default row sits on top of a provider tab")
	testing.expect(t, claude_rows[len(claude_rows) - 1].kind == .Model, "no Default pseudo row at the bottom")
	for r in claude_rows do testing.expect(t, r.kind != .Model || cat[r.mi].provider == .Claude, "Claude tab lists Claude only")
	for r in picker_rows_for(cat[:], "", codex_tab) do testing.expect(t, r.kind != .Model || cat[r.mi].provider == .Codex, "Codex tab lists Codex only")
	// One ACP agent's tab: its Default row on top, then only its real models.
	acp_rows := picker_rows_for(cat[:], "", pick_tab)
	testing.expect_value(t, len(acp_rows), 3)
	if len(acp_rows) == 3 {
		testing.expect(t, acp_rows[0].kind == .Cli_Default && acp_rows[0].prov == .Acp && cat[acp_rows[0].mi].id == "acp:pickfavtest")
		testing.expect(t, acp_rows[1].kind == .Sub && acp_rows[1].sub.id == "alpha")
		testing.expect(t, acp_rows[2].kind == .Sub && acp_rows[2].sub.id == "beta")
	}
	testing.expect(t, len(picker_rows_for(cat[:], "beta", pick_tab)) == 1, "ACP tab searches its own models")
	// No bare ACP agent IDs are offered as models.
	for r in picker_rows_for(cat[:], "", pick_tab) do testing.expect(t, r.kind != .Model, "no pseudo-model row inside an ACP tab")
	// The configured default model is named on the Default row and resolves from the bare agent ID.
	agent_defaults_set_acp_model("acp:pickfavtest", "acp:pickfavtest/beta")
	testing.expect_value(t, model_default_row_title("acp:pickfavtest"), "PickFav Beta")
	testing.expect_value(t, model_default_row_tag("acp:pickfavtest"), "Agent default")
	testing.expect_value(t, model_resolve_for_launch(Model_Spec{id = "acp:pickfavtest", provider = .Acp}).id, "acp:pickfavtest/beta")
	agent_defaults_set_acp_model("acp:pickfavtest", "")
	// Search stays inside the active tab.
	testing.expect_value(t, len(picker_rows_for(cat[:], "gpt", claude_tab)), 0)
	testing.expect(t, len(picker_rows_for(cat[:], "gpt", codex_tab)) > 0, "Codex search finds GPT there")

	// Disabled providers and ACP agents lose their tab and hide their rows.
	agent_defaults_set_enabled(.Codex, false)
	agent_defaults_set_acp_enabled("acp:pickfavtest", false)
	tabs2, n2 := picker_tabs_for_test(cat[:])
	testing.expect(t, n2 == 4, "disabled tabs leave the bar")
	if n2 == 4 {
		testing.expect(t, picker_tab_eq_test(tabs2[0], fav_tab) && picker_tab_eq_test(tabs2[1], claude_tab) && picker_tab_eq_test(tabs2[2], anti_tab) && picker_tab_eq_test(tabs2[3], grok_tab), "remaining tab order")
	}
	testing.expect_value(t, len(picker_rows_for(cat[:], "", pick_tab)), 0)
	agent_defaults_set_enabled(.Codex, true)
	agent_defaults_set_acp_enabled("acp:pickfavtest", true)

	// Favorites from a built-in provider and from inside an ACP agent, searchable.
	agent_defaults_set_model_favorite("claude-opus-5-5", true)
	agent_defaults_set_model_favorite("acp:pickfavtest/alpha", true)
	favs := picker_rows_for(cat[:], "", fav_tab)
	testing.expect_value(t, len(favs), 2)
	if len(favs) == 2 {
		testing.expect(t, favs[0].kind == .Model && cat[favs[0].mi].id == "claude-opus-5-5")
		testing.expect(t, favs[1].kind == .Sub && favs[1].sub.id == "alpha")
	}
	hits := picker_rows_for(cat[:], "beta", fav_tab)
	testing.expect_value(t, len(hits), 0)
	hits2 := picker_rows_for(cat[:], "alpha", fav_tab)
	testing.expect_value(t, len(hits2), 1)
	// Hidden providers and disabled ACP models stay out of Favorites.
	agent_defaults_set_enabled(.Claude, false)
	favs2 := picker_rows_for(cat[:], "", fav_tab)
	testing.expect(t, len(favs2) == 1 && favs2[0].kind == .Sub && favs2[0].sub.id == "alpha", "disabled provider hidden from Favorites")
	agent_defaults_set_model_enabled("acp:pickfavtest/alpha", false)
	testing.expect_value(t, len(picker_rows_for(cat[:], "", fav_tab)), 0)
}
