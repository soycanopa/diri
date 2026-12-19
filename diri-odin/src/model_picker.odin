package diri

import "core:strings"

// ── Model picker ────────────────────────────────────────────────────────────
// Icon tabs above the search field: Favorites first, then the active providers (Claude, Codex,
// Antigravity, Grok) and one tab per active ACP agent with its own agent logo. Each tab lists only its
// provider's or agent's models; the search field filters the current tab. Every model row has a
// star that saves it to Favorites, and an agent's own row leaves the choice to the agent.
//
// Under the list, the chosen model's Intelligence slider (its reasoning levels) and, for Claude,
// Code Mode (code_mode.odin). The footer follows the chosen model, not the pointer, so it holds still
// while the pointer crosses the list.

PICKER_W         :: 300.0
PICKER_PAD       :: 6.0
PICKER_SEARCH_H  :: 36.0
PICKER_TABS_H    :: 26.0
PICKER_ROW       :: 30.0 // pitch; rows are PICKER_ROW - 2 tall
PICKER_MAX_LIST  :: 7 * PICKER_ROW
PICKER_SLIDER_H  :: 36.0
PICKER_TOGGLE_H  :: 30.0
PICKER_STAR_W    :: 26.0
PICKER_TABS_MAX  :: 48
PICKER_SL_INSET  :: 4.0 // handle travel stops this far from the track's ends
PICKER_SL_SLOP   :: 8.0 // the track takes presses this far above and below it

// Motion: opens on the fast tier, closes one quicker; the slider moves on the moderate tier.
PICKER_OPEN_S   :: 0.08
PICKER_CLOSE_S  :: 0.06
PICKER_SLIDE_S  :: 0.16
PICKER_KNOB_S   :: 0.16
PICKER_MAX_GLOW_S :: 0.18
PICKER_MAX_FLASH_S :: 0.55
PICKER_BUBBLE_S :: 0.08
PICKER_BUBBLE_DELAY :: 0.1

Picker_Row_Kind :: enum u8 {Model, Note, Sub, Update, Cli_Default} // Update: codex_update.odin; Cli_Default: agent_defaults.odin

Picker_Tab_Kind :: enum u8 {
	Favorites,
	Provider, // Claude, Codex, Antigravity, Grok
	Acp,      // one active ACP agent ("acp:<agent>")
}

Picker_Tab :: struct {
	kind:  Picker_Tab_Kind,
	prov:  Agent_Provider, // kind .Provider
	agent: string,         // kind .Acp: the catalog entry ID
	label: string,         // tooltip title
	logo:  Logo_Kind,      // draw_agent_logo id, .None = none
}

Picker_Row :: struct {
	kind: Picker_Row_Kind,
	mi:   int,            // catalog index: the model, or the agent of a Sub / Back row
	prov: Agent_Provider, // Note
	sub:  Acp_Model,
	y:    f32,            // top, in list content
	mask: u64,            // letters of its name the search matched (first 64 bytes)
	score: int,           // search rank, higher first
}

Model_Picker :: struct {
	query:     [48]u8,
	qn:        int,
	tab:       Picker_Tab,
	at:        int,    // highlighted row, -1 = none
	scroll:    f32,
	reveal:    bool,   // bring `at` into view on the next frame
	hover:     Fluid_Hover,
	slide:     Spring, // the list sliding in after switching tabs: 0 → 1
	slide_dir: f32,
	open:      Spring,
	shown:     bool, // drawn last frame; the close fades this one out
	// Intelligence slider
	knob:      Spring, // handle, 0..1 along the track
	knob_set:  bool,
	pressed:   bool,
	fill_phase: f32,   // dither shimmer clock while the fill is moving
	max_glow:   Spring, // persistent glow at the model's top level
	max_flash:  f32,    // one-shot sheen progress 0..1 when landing on the top level
	max_flash_on: bool,
	was_max:    bool,
	hover_k:   int, // step under the pointer, -1 = none
	hover_in:  f32, // seconds the pointer has been over the track
	bubble:    Spring,
	mx, my:    f32,
	// Scoped mode (e.g. schedule editor): local model & effort, never mutating ~/.diri-odin/effort.json
	scoped:       bool,
	sel_id_buf:   [160]u8,
	sel_id_len:   int,
	local_effort: Effort_Level,
}
g_picker := Model_Picker{at = -1, hover_k = -1}

model_picker_open_reset :: proc(app: ^App_State) {
	_ = models_reload_acp() // acp_catalog.odin
	models_refresh_maybe() // retries missing CLIs on background thread (rate-limited by MODEL_RETRY_SECS)
	model_picker_open(model_catalog_slice(), model_selected_id())
}

// It opens on the choice's provider tab, and inside the agent when one of its own models runs.
model_picker_open :: proc(cat: []Model_Spec, sel_id: string) {
	p := &g_picker
	was := p.open
	p^ = {at = -1, hover_k = -1}
	p.open = was
	p.open.target = 1
	p.slide = spring_init(1)
	picker_locate_model(cat, sel_id)
	picker_highlight_selected(cat, sel_id)
}

// Opens the picker with its own local selection and effort (for schedules, without mutating the composer).
model_picker_open_scoped :: proc(cat: []Model_Spec, sel_id: string, effort: Effort_Level) {
	model_picker_open(cat, sel_id)
	p := &g_picker
	p.scoped = true
	p.sel_id_len = copy(p.sel_id_buf[:], sel_id)
	p.local_effort = effort
}

model_picker_scoped_effort :: proc() -> Effort_Level {
	return g_picker.local_effort
}

@(private = "file")
picker_sel_id :: proc() -> string {
	return g_picker.scoped ? string(g_picker.sel_id_buf[:g_picker.sel_id_len]) : model_selected_id()
}

@(private = "file")
picker_cur_effort :: proc(spec: Model_Spec) -> Effort_Level {
	if g_picker.scoped do return effort_clamp(spec, g_picker.local_effort)
	return effort_for_spec(spec)
}

@(private = "file")
picker_apply_effort :: proc(spec: Model_Spec, e: Effort_Level) {
	if g_picker.scoped {
		g_picker.local_effort = e
	} else {
		effort_select_for_spec(spec, e)
	}
}

@(private = "file")
picker_cat_index :: proc(cat: []Model_Spec, id: string) -> int {
	for m, i in cat do if m.id == id do return i
	return -1
}

@(private = "file")
picker_tab_favorites :: proc() -> Picker_Tab {
	return Picker_Tab{kind = .Favorites, logo = .None}
}

@(private = "file")
picker_tab_provider :: proc(p: Agent_Provider) -> Picker_Tab {
	label := "Claude"
	switch p {
	case .Claude:      label = "Claude"
	case .Codex:       label = "Codex"
	case .Antigravity: label = "Antigravity"
	case .Grok:       label = "Grok Build"
	case .Acp:
	}
	return Picker_Tab{kind = .Provider, prov = p, label = label, logo = model_logo_for_provider(p)}
}

@(private = "file")
picker_tab_acp :: proc(m: Model_Spec) -> Picker_Tab {
	return Picker_Tab{kind = .Acp, prov = .Acp, agent = m.id, label = m.label, logo = m.logo_id}
}

@(private = "file")
picker_tab_eq :: proc(a, b: Picker_Tab) -> bool {
	if a.kind != b.kind do return false
	switch a.kind {
	case .Favorites: return true
	case .Provider:  return a.prov == b.prov
	case .Acp:       return a.agent == b.agent
	}
	return false
}

@(private = "file")
picker_tab_is_favorites :: proc(tab: Picker_Tab) -> bool {return tab.kind == .Favorites}

// Tabs shown above the search: Favorites first, then active built-in providers, then one tab
// per active ACP agent, each with its own logo when the agent has one.
@(private = "file")
picker_tabs_for :: proc(cat: []Model_Spec) -> (tabs: [PICKER_TABS_MAX]Picker_Tab, n: int) {
	tabs[n] = picker_tab_favorites()
	n += 1
	for p in ([4]Agent_Provider{.Claude, .Codex, .Antigravity, .Grok}) {
		if !agent_defaults_enabled(p) do continue
		if n >= PICKER_TABS_MAX do return
		tabs[n] = picker_tab_provider(p)
		n += 1
	}
	for m in cat {
		if m.provider != .Acp || !agent_defaults_acp_enabled(m.id) do continue
		t := picker_tab_acp(m)
		dup := false
		for x in tabs[:n] do if picker_tab_eq(x, t) do dup = true
		if dup || n >= PICKER_TABS_MAX do continue
		tabs[n] = t
		n += 1
	}
	return
}

@(private = "file")
picker_tab_label :: proc(tab: Picker_Tab, loc: Locale) -> string {
	if picker_tab_is_favorites(tab) do return tr(loc, .Picker_Favorites)
	return tab.label
}

@(private = "file")
picker_tab_for_model :: proc(cat: []Model_Spec, sel_id: string) -> Picker_Tab {
	base, _ := acp_model_split(sel_id)
	if i := picker_cat_index(cat, base); i >= 0 && cat[i].provider == .Acp do return picker_tab_acp(cat[i])
	if strings.has_prefix(base, ACP_MODEL_PREFIX) {
		m := model_spec_by_id(base)
		return Picker_Tab{kind = .Acp, prov = .Acp, agent = base, label = m.label, logo = m.logo_id}
	}
	if prov, ok := model_cli_default_provider(sel_id); ok do return picker_tab_provider(prov)
	if i := picker_cat_index(cat, sel_id); i >= 0 do return picker_tab_provider(cat[i].provider)
	return picker_tab_provider(model_spec_by_id(sel_id).provider)
}

@(private = "file")
picker_fallback_tab :: proc(tabs: [PICKER_TABS_MAX]Picker_Tab, n: int) -> Picker_Tab {
	// Favorites is first; prefer a content tab when one exists.
	for i in 1 ..< n do return tabs[i]
	return n > 0 ? tabs[0] : picker_tab_favorites()
}

@(private = "file")
picker_default_tab :: proc(cat: []Model_Spec, sel_id: string) -> Picker_Tab {
	tabs, n := picker_tabs_for(cat)
	want := picker_tab_for_model(cat, sel_id)
	for t in tabs[:n] do if picker_tab_eq(t, want) do return want
	return picker_fallback_tab(tabs, n)
}

@(private = "file")
picker_normalize_tab :: proc(cat: []Model_Spec) {
	p := &g_picker
	tabs, n := picker_tabs_for(cat)
	for t in tabs[:n] do if picker_tab_eq(t, p.tab) do return
	p.tab = picker_fallback_tab(tabs, n)
}

@(private = "file")
picker_locate_model :: proc(cat: []Model_Spec, sel_id: string) {
	g_picker.tab = picker_default_tab(cat, sel_id)
}

@(private = "file")
picker_highlight_selected :: proc(cat: []Model_Spec, sel_id: string) {
	p := &g_picker
	base, sub := acp_model_split(sel_id)
	p.at = -1
	for r, k in picker_rows(cat) {
		if p.at >= 0 do break
		if r.kind == .Model && cat[r.mi].id == sel_id do p.at = k
		if r.kind == .Sub && cat[r.mi].id == base && r.sub.id == sub do p.at = k
		if r.kind == .Cli_Default {
			if r.prov == .Acp {
				if r.mi >= 0 && r.mi < len(cat) && cat[r.mi].id == sel_id do p.at = k
			} else if model_cli_default_id(r.prov) == sel_id {
				p.at = k
			}
		}
	}
	if p.at < 0 do p.at = picker_next(cat, -1, 1)
	p.reveal = true
}

// Puts the highlight on `id`'s row (tests, and keyboard focus from outside), switching to its tab.
model_picker_highlight :: proc(cat: []Model_Spec, id: string) {
	picker_locate_model(cat, id)
	picker_highlight_selected(cat, id)
}

// The highlighted row's model, or "".
model_picker_highlighted :: proc(cat: []Model_Spec) -> string {
	rows := picker_rows(cat)
	if g_picker.at < 0 || g_picker.at >= len(rows) do return ""
	return picker_pick(cat, rows[g_picker.at])
}

// ── Rows ────────────────────────────────────────────────────────────────────

// ── Search ──────────────────────────────────────────────────────────────────
// Words match a name at a word start, anywhere in it, or as letters in order ("op55" finds Claude
// Opus 5.5); results are ranked, best first. A level at the end ("sonnet max") isn't part of the
// name: it is shown on the rows that have it, and picking one sets it too.

@(private = "file")
picker_level_word :: proc(w: string) -> (Effort_Level, bool) {
	switch w {
	case "default", "auto":   return .Default, true
	case "off", "none":       return .Off, true
	case "min", "minimal":    return .Minimal, true
	case "low":               return .Low, true
	case "med", "medium":     return .Medium, true
	case "high":              return .High, true
	case "xhigh", "extra":    return .XHigh, true
	case "max":                   return .Max, true
	case "ultra":                 return .Ultra, true
	case "persistent", "persist": return .Persistent, true
	}
	return .Default, false
}

@(private = "file")
picker_level_prefix :: proc(w: string) -> bool {
	lw := strings.to_lower(w, context.temp_allocator)
	for full in ([?]string{"default", "minimal", "low", "medium", "high", "xhigh", "extra", "max", "ultra", "persistent"}) do if strings.has_prefix(full, lw) do return true
	return false
}

// The query without a trailing level, and that level. A lone word is always a name.
picker_parse_query :: proc(q: string) -> (names: string, level: Effort_Level, has: bool) {
	t := strings.trim_space(q)
	low := strings.to_lower(t, context.temp_allocator)
	if strings.has_suffix(low, " extra high") do return strings.trim_space(t[:len(t) - len(" extra high")]), .XHigh, true
	i := strings.last_index_byte(t, ' ')
	if i < 0 do return t, .Default, false
	lv, ok := picker_level_word(low[i + 1:])
	if !ok do return t, .Default, false
	return strings.trim_space(t[:i]), lv, true
}

@(private = "file")
picker_alnum :: proc(c: u8) -> bool {return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c >= 0x80}

@(private = "file")
picker_mark :: proc(mask: ^u64, from, n: int) {
	for k in from ..< min(from + n, 64) do mask^ |= u64(1) << uint(k)
}

// How well one typed word fits `name` (0 = not at all), marking the letters it used.
picker_word_score :: proc(name, word: string, mask: ^u64) -> int {
	if len(word) == 0 do return 0
	ln := strings.to_lower(name, context.temp_allocator)
	lw := strings.to_lower(word, context.temp_allocator)
	any := -1
	for i := 0; i + len(lw) <= len(ln); i += 1 {
		if ln[i:i + len(lw)] != lw do continue
		if i == 0 || !picker_alnum(ln[i - 1]) {
			picker_mark(mask, i, len(lw))
			return i == 0 ? 4 : 3
		}
		if any < 0 do any = i
	}
	if any >= 0 {
		picker_mark(mask, any, len(lw))
		return 2
	}
	// Letters in order, starting at a word ("op55"), so scattered letters don't count.
	if len(lw) < 2 do return 0
	for st in 0 ..< len(ln) {
		if ln[st] != lw[0] || (st > 0 && picker_alnum(ln[st - 1])) do continue
		m: u64
		j := 0
		for i in st ..< len(ln) {
			if j < len(lw) && ln[i] == lw[j] {
				if i < 64 do m |= u64(1) << uint(i)
				j += 1
			}
		}
		if j < len(lw) do continue
		mask^ |= m
		return 1
	}
	return 0
}

// All words must fit the name or, failing that, the other names it goes by (provider, agent, ID).
picker_score :: proc(q, name: string, also: ..string) -> (score: int, mask: u64) {
	words := q
	for w in strings.split_iterator(&words, " ") {
		if len(w) == 0 do continue
		sc := picker_word_score(name, w, &mask)
		if sc == 0 {
			throw: u64
			for a in also do if picker_word_score(a, w, &throw) > 0 {sc = 1; break}
		}
		if sc == 0 do return 0, 0
		score += sc
	}
	return max(score, 1), mask
}

@(private = "file")
picker_push :: proc(out: ^[dynamic]Picker_Row, r: Picker_Row, y: ^f32) {
	rr := r
	rr.y = y^
	append(out, rr)
	y^ += PICKER_ROW
}

@(private = "file")
picker_sub_by_id :: proc(agent, id: string) -> (Acp_Model, bool) {
	for m in acp_models_for(agent) do if m.id == id do return m, true
	return {}, false
}

// The picker ID of a model inside an ACP agent ("acp:grok-build/grok-4.7").
@(private = "file")
picker_acp_model_id :: proc(agent, sub: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({agent, "/", sub}, allocator)
}

@(private = "file")
picker_acp_enabled_count :: proc(agent: string) -> int {
	n := 0
	for s in acp_models_for(agent) do if agent_defaults_model_enabled(picker_acp_model_id(agent, s.id)) do n += 1
	return n
}

// Whether a row can be starred / is shown in the Favorites tab.
picker_row_favoritable :: proc(r: Picker_Row) -> bool {
	return r.kind == .Model || r.kind == .Sub
}

@(private = "file")
picker_favorite_row :: proc(cat: []Model_Spec, id: string) -> (r: Picker_Row, ok: bool) {
	base, sub := acp_model_split(id)
	if len(sub) > 0 {
		mi := picker_cat_index(cat, base)
		if mi < 0 do return
		m := cat[mi]
		if m.provider != .Acp || !agent_defaults_acp_enabled(m.id) || !agent_defaults_model_enabled(id) do return
		s, found := picker_sub_by_id(m.id, sub)
		if !found do return
		return Picker_Row{kind = .Sub, mi = mi, sub = s}, true
	}
	mi := picker_cat_index(cat, id)
	if mi < 0 do return
	m := cat[mi]
	if m.provider == .Acp {
		// A bare agent ID is its Default entry, not a real model: never a favorite row.
		return
	}
	if !agent_defaults_enabled(m.provider) || !agent_defaults_model_enabled(m.id) do return
	return Picker_Row{kind = .Model, mi = mi}, true
}

@(private = "file")
picker_favorite_rows :: proc(cat: []Model_Spec, q: string) -> []Picker_Row {
	raw := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
	ids := agent_defaults_favorites(context.temp_allocator)
	for id in ids {
		r, ok := picker_favorite_row(cat, id)
		if !ok do continue
		if len(q) > 0 {
			sc, mask := 0, u64(0)
			#partial switch r.kind {
			case .Sub:
				name, from := acp_model_name(r.sub)
				sc, mask = picker_score(q, name, cat[r.mi].label, from, r.sub.id)
			case .Model:
				m := cat[r.mi]
				if m.provider == .Acp do sc, mask = picker_score(q, m.label, m.short, m.id)
				else do sc, mask = picker_score(q, m.label, provider_name(m.provider), m.id)
			}
			if sc <= 0 do continue
			r.mask, r.score = mask, sc
		}
		append(&raw, r)
	}
	if len(q) > 0 do picker_rank(raw[:])
	out := make([dynamic]Picker_Row, 0, len(raw), context.temp_allocator)
	y: f32 = 0
	for r in raw do picker_push(&out, r, &y)
	return out[:]
}

picker_rows_for :: proc(cat: []Model_Spec, q_in: string, tab: Picker_Tab) -> []Picker_Row {
	out := make([dynamic]Picker_Row, 0, len(cat) + 8, context.temp_allocator)
	y: f32 = 0
	q, _, _ := picker_parse_query(q_in)
	if picker_tab_is_favorites(tab) {
		for r in picker_favorite_rows(cat, q) do picker_push(&out, r, &y)
		if len(q) > 0 && len(out) == 0 {
			if i := strings.last_index_byte(q, ' '); i > 0 && picker_level_prefix(q[i + 1:]) do return picker_rows_for(cat, q[:i], tab)
		}
		return out[:]
	}
	prov, is_prov := tab.prov, tab.kind == .Provider
	if is_prov {
		if !agent_defaults_enabled(prov) do return out[:]
		default_id := model_cli_default_id(prov)
		default_title := model_default_row_title(default_id)
		default_tag := model_default_row_tag(default_id)
		if len(q) > 0 {
			hits := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
			for m, i in cat {
				if m.provider != prov || !agent_defaults_model_enabled(m.id) do continue
				if sc, mask := picker_score(q, m.label, provider_name(m.provider), m.id); sc > 0 do append(&hits, Picker_Row{kind = .Model, mi = i, mask = mask, score = sc})
			}
			if sc, mask := picker_score(q, default_title, provider_name(prov), default_tag, "default", "cli", default_id); sc > 0 {
				append(&hits, Picker_Row{kind = .Cli_Default, prov = prov, mask = mask, score = sc})
			}
			// "sonnet hi" on the way to "sonnet high": the half-typed level doesn't empty the list.
			if len(hits) == 0 {
				if i := strings.last_index_byte(q, ' '); i > 0 && picker_level_prefix(q[i + 1:]) do return picker_rows_for(cat, q[:i], tab)
			}
			picker_rank(hits[:])
			for h in hits do picker_push(&out, h, &y)
			return out[:]
		}
		// The configured default sits at the top, titled "Default"; then only real models.
		picker_push(&out, {kind = .Cli_Default, prov = prov}, &y)
		has := false
		for m, i in cat {
			if m.provider != prov || !agent_defaults_model_enabled(m.id) do continue
			has = true
			picker_push(&out, {kind = .Model, mi = i}, &y)
		}
		if !has {
			if note := model_provider_note(prov, model_provider_status(prov)); len(note) > 0 do picker_push(&out, {kind = .Note, prov = prov}, &y)
		}
		// A newer Codex is out: its models may be missing until it's updated.
		if prov == .Codex && codex_update_row_shown() do picker_push(&out, {kind = .Update, prov = prov}, &y)
		return out[:]
	}
	// One ACP agent's tab: its own models directly, with the agent's Default row on top.
	mi := picker_cat_index(cat, tab.agent)
	if mi < 0 || cat[mi].provider != .Acp || !agent_defaults_acp_enabled(cat[mi].id) do return out[:]
	m := cat[mi]
	default_title := model_default_row_title(m.id)
	default_tag := model_default_row_tag(m.id)
	if len(q) > 0 {
		hits := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
		for s in acp_models_for(m.id) {
			if !agent_defaults_model_enabled(picker_acp_model_id(m.id, s.id)) do continue
			name, from := acp_model_name(s)
			if sc, mask := picker_score(q, name, m.label, from, s.id); sc > 0 {
				append(&hits, Picker_Row{kind = .Sub, mi = mi, sub = s, mask = mask, score = sc})
			}
		}
		if sc, mask := picker_score(q, default_title, m.label, default_tag, "default", "agent", m.id); sc > 0 {
			append(&hits, Picker_Row{kind = .Cli_Default, prov = .Acp, mi = mi, mask = mask, score = sc})
		}
		if len(hits) == 0 {
			if i := strings.last_index_byte(q, ' '); i > 0 && picker_level_prefix(q[i + 1:]) do return picker_rows_for(cat, q[:i], tab)
		}
		picker_rank(hits[:])
		for h in hits do picker_push(&out, h, &y)
		return out[:]
	}
	picker_push(&out, {kind = .Cli_Default, prov = .Acp, mi = mi}, &y)
	for s in acp_models_for(m.id) {
		if !agent_defaults_model_enabled(picker_acp_model_id(m.id, s.id)) do continue
		picker_push(&out, {kind = .Sub, mi = mi, sub = s}, &y)
	}
	return out[:]
}

// Best first; equal scores keep the catalog's order (insertion sort: a few dozen rows).
@(private = "file")
picker_rank :: proc(rows: []Picker_Row) {
	for i in 1 ..< len(rows) {
		r := rows[i]
		j := i
		for j > 0 && rows[j - 1].score < r.score {
			rows[j] = rows[j - 1]
			j -= 1
		}
		rows[j] = r
	}
}

@(private = "file")
picker_rows :: proc(cat: []Model_Spec) -> []Picker_Row {
	p := &g_picker
	picker_normalize_tab(cat)
	return picker_rows_for(cat, string(p.query[:p.qn]), p.tab)
}

@(private = "file")
picker_content_h :: proc(rows: []Picker_Row) -> f32 {
	if len(rows) == 0 do return PICKER_ROW
	return rows[len(rows) - 1].y + PICKER_ROW
}

@(private = "file")
picker_selectable :: proc(r: Picker_Row) -> bool {return r.kind != .Note && !(r.kind == .Update && g_codex_update.state == .Running)}

@(private = "file")
picker_next :: proc(cat: []Model_Spec, from, dir: int) -> int {
	rows := picker_rows(cat)
	for k := from + dir; k >= 0 && k < len(rows); k += dir do if picker_selectable(rows[k]) do return k
	return from
}

// The kinds of the rows shown, and each row's provider (tests).
picker_kinds_test :: proc(cat: []Model_Spec) -> []Picker_Row {return picker_rows(cat)}

// Geometry and tab helpers the picker frames use (tests).
picker_favorites_tab_test :: proc() -> Picker_Tab {return picker_tab_favorites()}
picker_provider_tab_test :: proc(p: Agent_Provider) -> Picker_Tab {return picker_tab_provider(p)}
picker_acp_tab_test :: proc(m: Model_Spec) -> Picker_Tab {return picker_tab_acp(m)}
picker_tab_eq_test :: proc(a, b: Picker_Tab) -> bool {return picker_tab_eq(a, b)}
picker_tabs_for_test :: proc(cat: []Model_Spec) -> (tabs: [PICKER_TABS_MAX]Picker_Tab, n: int) {return picker_tabs_for(cat)}
picker_tabs_layout_test :: proc(popup: Rect, cat: []Model_Spec) -> (rects: [PICKER_TABS_MAX]Rect, tabs: [PICKER_TABS_MAX]Picker_Tab, n: int) {return picker_tabs_layout(popup, cat)}
picker_list_vp_test :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> Rect {return picker_list_vp(popup, cat, efforts)}
picker_row_rect_test :: proc(vp: Rect, r: Picker_Row) -> Rect {return picker_row_rect(vp, r)}
picker_star_rect_test :: proc(rr: Rect) -> Rect {return picker_star_rect(rr)}
picker_switch_tab_test :: proc(cat: []Model_Spec, tab: Picker_Tab) {picker_switch_tab(cat, tab)}

// Catalog indices of the Model rows shown (tests).
picker_rows_test :: proc(cat: []Model_Spec) -> []int {
	out := make([dynamic]int, 0, 16, context.temp_allocator)
	for r in picker_rows(cat) do if r.kind == .Model do append(&out, r.mi)
	return out[:]
}

// ── Layout ──────────────────────────────────────────────────────────────────

// The chosen model's footer: the slider's steps, and whether Code Mode shows.
@(private = "file")
picker_footer :: proc(cat: []Model_Spec, efforts: bool) -> (spec: Model_Spec, steps: int, opts: [16]Effort_Level, toggle: bool) {
	if !efforts do return
	sel := picker_sel_id()
	base_sel, sub_sel := acp_model_split(sel)
	if prov, ok := model_cli_default_provider(sel); ok {
		spec = model_cli_default_spec(prov)
	} else if len(base_sel) > len(ACP_MODEL_PREFIX) && strings.has_prefix(base_sel, ACP_MODEL_PREFIX) {
		if len(sub_sel) == 0 {
			if s, ok_s := model_default_ui_spec(sel); ok_s {
				spec = s
			} else {
				spec = model_spec_by_id(sel)
			}
		} else {
			spec = model_spec_by_id(sel)
		}
	} else if i := model_index_by_id(sel); i >= 0 && i < len(cat) {
		spec = cat[i]
		if spec.provider == .Acp do spec.efforts = acp_model_efforts(spec.id)
	} else {
		return
	}
	steps = effort_options(spec, &opts)
	if steps < 2 do steps = 0 // one level isn't a choice
	toggle = !g_picker.scoped && spec.provider == .Claude
	return
}

@(private = "file")
picker_footer_h :: proc(cat: []Model_Spec, efforts: bool) -> f32 {
	_, steps, _, toggle := picker_footer(cat, efforts)
	h: f32 = 0
	if steps > 0 do h += PICKER_SLIDER_H
	if toggle do h += (steps > 0 ? 2 : 0) + PICKER_TOGGLE_H
	return h > 0 ? h + PICKER_PAD * 2 + 1 : 0
}

// efforts=false leaves the footer out (a schedule has no reasoning level of its own).
model_picker_size :: proc(cat: []Model_Spec, efforts := true) -> (w, h: f32) {
	list: f32 = PICKER_ROW
	tabs, n := picker_tabs_for(cat)
	for tab in tabs[:n] {
		list = max(list, picker_content_h(picker_rows_for(cat, "", tab)))
	}
	return PICKER_W, PICKER_PAD * 4 + PICKER_TABS_H + PICKER_SEARCH_H + min(list, PICKER_MAX_LIST) + picker_footer_h(cat, efforts)
}

@(private = "file")
picker_tabs_rect :: proc(popup: Rect) -> Rect {
	return Rect{popup.x + PICKER_PAD, popup.y + PICKER_PAD, popup.w - PICKER_PAD * 2, PICKER_TABS_H}
}

@(private = "file")
picker_search_rect :: proc(popup: Rect) -> Rect {
	return Rect{popup.x + PICKER_PAD, popup.y + PICKER_PAD + PICKER_TABS_H + PICKER_PAD, popup.w - PICKER_PAD * 2, PICKER_SEARCH_H - 4}
}

@(private = "file")
picker_tabs_layout :: proc(popup: Rect, cat: []Model_Spec) -> (rects: [PICKER_TABS_MAX]Rect, tabs: [PICKER_TABS_MAX]Picker_Tab, n: int) {
	tabs, n = picker_tabs_for(cat)
	bar := picker_tabs_rect(popup)
	inner := Rect{bar.x + 2, bar.y + 2, max(0, bar.w - 4), max(0, bar.h - 4)}
	slot_w := n > 0 ? inner.w / f32(n) : inner.w
	for i in 0 ..< n {
		rects[i] = Rect{inner.x + f32(i) * slot_w, inner.y, slot_w, inner.h}
	}
	return
}

@(private = "file")
picker_tab_at :: proc(popup: Rect, cat: []Model_Spec, x, y: f32) -> (Picker_Tab, bool) {
	rects, tabs, n := picker_tabs_layout(popup, cat)
	for i in 0 ..< n do if rect_contains(rects[i], x, y) do return tabs[i], true
	return picker_tab_favorites(), false
}

// Open, or still fading out.
model_picker_showing :: proc() -> bool {return g_picker.shown}

model_picker_popup_rect :: proc(trigger: Rect, cat: []Model_Spec, width, height: f32) -> Rect {
	w, h := model_picker_size(cat)
	return anchor_popup(trigger, w, min(height - 80.0, h), width, height)
}

@(private = "file")
picker_list_vp :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> Rect {
	top := popup.y + PICKER_PAD + PICKER_TABS_H + PICKER_PAD + PICKER_SEARCH_H + PICKER_PAD
	return Rect{popup.x, top, popup.w, max(0, popup.y + popup.h - PICKER_PAD - picker_footer_h(cat, efforts) - top)}
}

// Star hit zone on a row (right side).
@(private = "file")
picker_star_rect :: proc(rr: Rect) -> Rect {
	return Rect{rr.x + rr.w - 10.0 - PICKER_STAR_W, rr.y, PICKER_STAR_W, rr.h}
}

@(private = "file")
picker_row_rect :: proc(vp: Rect, r: Picker_Row) -> Rect {
	return Rect{vp.x + PICKER_PAD, vp.y + r.y - g_picker.scroll, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
}

// Whether (x, y) is on row `r` where it shows.
@(private = "file")
picker_row_hit :: proc(vp: Rect, r: Picker_Row, x, y: f32) -> bool {
	return rect_contains(vp, x, y) && rect_contains(picker_row_rect(vp, r), x, y)
}

@(private = "file")
picker_footer_top :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> f32 {
	return popup.y + popup.h - picker_footer_h(cat, efforts) + PICKER_PAD + 1
}

@(private = "file")
picker_slider_rect :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> Rect {
	_, steps, _, _ := picker_footer(cat, efforts)
	if steps == 0 do return {}
	return Rect{popup.x + PICKER_PAD, picker_footer_top(popup, cat, efforts), popup.w - PICKER_PAD * 2, PICKER_SLIDER_H}
}

model_picker_slider_rect :: proc(popup: Rect, cat: []Model_Spec) -> Rect {return picker_slider_rect(popup, cat, true)}

// Claude's Code Mode row, under the slider; zero when the chosen model isn't Claude's.
model_picker_code_mode_rect :: proc(popup: Rect, cat: []Model_Spec, efforts := true) -> Rect {
	_, steps, _, toggle := picker_footer(cat, efforts)
	if !toggle do return {}
	y := picker_footer_top(popup, cat, efforts) + (steps > 0 ? PICKER_SLIDER_H + 2 : 0)
	return Rect{popup.x + PICKER_PAD, y, popup.w - PICKER_PAD * 2, PICKER_TOGGLE_H - 2}
}

@(private = "file")
picker_step_x :: proc(track: Rect, k, n: int) -> f32 {
	return track.x + PICKER_SL_INSET + f32(k) / f32(max(1, n - 1)) * (track.w - PICKER_SL_INSET * 2)
}

@(private = "file")
picker_frac_at :: proc(track: Rect, x: f32) -> f32 {
	return clamp((x - track.x - PICKER_SL_INSET) / max(1, track.w - PICKER_SL_INSET * 2), 0, 1)
}

@(private = "file")
picker_cur_step :: proc(spec: Model_Spec, opts: [16]Effort_Level, n: int) -> int {
	cur := picker_cur_effort(spec)
	if cur == .Default do cur = spec.default_effort
	for k in 0 ..< n do if opts[k] == cur do return k
	return 0
}

@(private = "file")
picker_slider_hit :: proc(track: Rect, x, y: f32) -> bool {
	return track.w > 0 && rect_contains(Rect{track.x, track.y - PICKER_SL_SLOP, track.w, track.h + PICKER_SL_SLOP * 2}, x, y)
}

// ── Input ───────────────────────────────────────────────────────────────────

@(private = "file")
picker_switch_tab :: proc(cat: []Model_Spec, tab: Picker_Tab) {
	p := &g_picker
	if picker_tab_eq(p.tab, tab) do return
	tabs, n := picker_tabs_for(cat)
	old_i, new_i := 0, 0
	for t, i in tabs[:n] {
		if picker_tab_eq(t, p.tab) do old_i = i
		if picker_tab_eq(t, tab) do new_i = i
	}
	p.tab = tab
	p.qn, p.scroll = 0, 0
	p.hover = {}
	picker_normalize_tab(cat)
	picker_highlight_selected(cat, picker_sel_id())
	p.slide, p.slide_dir = spring_init(0), new_i >= old_i ? 1 : -1
	p.slide.target = 1
}

@(private = "file")
picker_toggle_favorite :: proc(cat: []Model_Spec, r: Picker_Row) {
	id := picker_pick(cat, r)
	if len(id) == 0 do return
	agent_defaults_set_model_favorite(id, !agent_defaults_model_favorite(id))
	if !picker_tab_is_favorites(g_picker.tab) do return
	// The Favorites list just lost or gained a row: keep the highlight on a real row.
	rows := picker_rows(cat)
	if len(rows) == 0 {
		g_picker.at = -1
	} else {
		g_picker.at = clamp(g_picker.at, 0, len(rows) - 1)
		if !picker_selectable(rows[g_picker.at]) do g_picker.at = picker_next(cat, g_picker.at - 1, 1)
	}
	g_picker.reveal = true
}

@(private = "file")
picker_pick :: proc(cat: []Model_Spec, r: Picker_Row) -> string {
	switch r.kind {
	case .Model: return cat[r.mi].id
	case .Sub:   return strings.concatenate({cat[r.mi].id, "/", r.sub.id}, context.temp_allocator)
	case .Cli_Default:
		if r.prov == .Acp && r.mi >= 0 && r.mi < len(cat) do return cat[r.mi].id
		return model_cli_default_id(r.prov)
	case .Note, .Update:
	}
	return ""
}

@(private = "file")
picker_row_spec :: proc(cat: []Model_Spec, r: Picker_Row) -> (Model_Spec, bool) {
	switch r.kind {
	case .Model:
		spec := cat[r.mi]
		if spec.provider == .Acp do spec.efforts = acp_model_efforts(spec.id)
		return spec, true
	case .Cli_Default:
		if r.prov == .Acp && r.mi >= 0 && r.mi < len(cat) {
			if s, ok := model_default_ui_spec(cat[r.mi].id); ok do return s, true
			return model_spec_by_id(cat[r.mi].id), true
		}
		return model_cli_default_spec(r.prov), true
	case .Sub:
		return model_spec_by_id(picker_pick(cat, r)), true
	case .Note, .Update:
	}
	return {}, false
}

// The level typed after the names ("sonnet max"), when `m` has it.
@(private = "file")
picker_typed_level :: proc(m: Model_Spec) -> (Effort_Level, bool) {
	_, lv, has := picker_parse_query(string(g_picker.query[:g_picker.qn]))
	if !has || m.efforts == {} || (lv != .Default && lv not_in m.efforts) do return .Default, false
	return lv, true
}

// A pick; a typed level comes with it.
@(private = "file")
picker_take :: proc(cat: []Model_Spec, r: Picker_Row, efforts: bool) -> string {
	pick := picker_pick(cat, r)
	if efforts && (r.kind == .Model || r.kind == .Cli_Default || r.kind == .Sub) {
		if spec, ok := picker_row_spec(cat, r); ok {
			if lv, has_lv := picker_typed_level(spec); has_lv do picker_apply_effort(spec, lv)
		}
	}
	return pick
}

@(private = "file")
picker_step_effort :: proc(cat: []Model_Spec, efforts: bool, d: int) -> bool {
	spec, steps, opts, _ := picker_footer(cat, efforts)
	if steps == 0 do return false
	k := clamp(picker_cur_step(spec, opts, steps) + d, 0, steps - 1)
	picker_apply_effort(spec, opts[k])
	return true
}

// The pointer moved: rows follow it, and a pressed slider is dragged.
model_picker_hover :: proc(popup: Rect, cat: []Model_Spec, x, y: f32, efforts := true) {
	p := &g_picker
	p.mx, p.my = x, y
	track := picker_slider_rect(popup, cat, efforts)
	if p.pressed {
		spec, steps, opts, _ := picker_footer(cat, efforts)
		if steps == 0 {p.pressed = false; return}
		t := picker_frac_at(track, x)
		p.knob = spring_init(t)
		k := int(t * f32(steps - 1) + 0.5)
		if opts[k] != opts[picker_cur_step(spec, opts, steps)] do picker_apply_effort(spec, opts[k])
		return
	}
	p.hover_k = -1
	if picker_slider_hit(track, x, y) {
		_, steps, _, _ := picker_footer(cat, efforts)
		p.hover_k = int(picker_frac_at(track, x) * f32(steps - 1) + 0.5)
		return
	}
	vp := picker_list_vp(popup, cat, efforts)
	if !rect_contains(vp, x, y) do return
	for r, k in picker_rows(cat) do if picker_selectable(r) && picker_row_hit(vp, r, x, y) do p.at = k
}

model_picker_release :: proc() {
	g_picker.pressed = false
}

// A press inside the popup. `pick` is a model to run with; used=false: it wasn't the picker's.
model_picker_click :: proc(popup: Rect, cat: []Model_Spec, x, y: f32, efforts := true) -> (pick: string, used: bool) {
	p := &g_picker
	if !rect_contains(popup, x, y) do return "", false
	if tab, ok := picker_tab_at(popup, cat, x, y); ok {
		picker_switch_tab(cat, tab)
		return "", true
	}
	track := picker_slider_rect(popup, cat, efforts)
	if picker_slider_hit(track, x, y) {
		spec, steps, opts, _ := picker_footer(cat, efforts)
		k := int(picker_frac_at(track, x) * f32(steps - 1) + 0.5)
		picker_apply_effort(spec, opts[k])
		p.pressed = true
		p.knob.target = picker_frac_at(track, x)
		return "", true
	}
	if cm := model_picker_code_mode_rect(popup, cat, efforts); cm.w > 0 && rect_contains(cm, x, y) {
		code_mode_toggle(&g_app) // code_mode.odin; the menu stays open to show it
		return "", true
	}
	vp := picker_list_vp(popup, cat, efforts)
	if !rect_contains(vp, x, y) do return "", true
	for r, k in picker_rows(cat) {
		rr := picker_row_rect(vp, r)
		if !picker_selectable(r) || !picker_row_hit(vp, r, x, y) do continue
		p.at = k
		if r.kind == .Update {
			codex_update_start() // the menu stays open to show it
			return "", true
		}
		if picker_row_favoritable(r) && rect_contains(picker_star_rect(rr), x, y) {
			picker_toggle_favorite(cat, r)
			return "", true
		}
		return picker_take(cat, r, efforts), true
	}
	return "", true
}

// The list moves under a pointer at (x, y): the row now there is the one a click would pick, so it is
// the one highlighted.
model_picker_wheel :: proc(popup: Rect, cat: []Model_Spec, x, y, dy: f32, efforts := true) {
	g_picker.scroll -= dy
	picker_clamp(popup, cat, efforts, false)
	if !g_picker.pressed do model_picker_hover(popup, cat, x, y, efforts)
}

@(private = "file")
picker_clamp :: proc(popup: Rect, cat: []Model_Spec, efforts, reveal: bool) {
	p := &g_picker
	rows := picker_rows(cat)
	area := picker_list_vp(popup, cat, efforts)
	if reveal && p.at >= 0 && p.at < len(rows) {
		// Clear of the scroll fades, unless it's the first or last row.
		m := min(f32(PICKER_ROW), area.h * 0.25)
		y := rows[p.at].y
		p.scroll = clamp(p.scroll, y + PICKER_ROW + m - area.h, y - m)
	}
	p.scroll = clamp(p.scroll, 0, max(0, picker_content_h(rows) - area.h))
}

// Keys and text while the picker is open. used=false: not the picker's (Escape with nothing typed
// closes it). `pick` is a model to run with.
model_picker_event :: proc(popup: Rect, cat: []Model_Spec, ev_in: Event, efforts := true) -> (pick: string, used: bool) {
	ev := ev_in
	p := &g_picker
	rows := picker_rows(cat)
	if ev.kind == .Text {
		text := string(ev.text[:ev.text_len])
		if p.qn == 0 && text == " " do return "", false
		if p.qn + len(text) > len(p.query) do return "", true
		p.qn += copy(p.query[p.qn:], text)
		p.scroll = 0
		p.at = picker_next(cat, -1, 1)
		return "", true
	}
	if ev.kind != .Key_Down || ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL) != 0 do return "", false
	if ev.key == .Tab {
		tabs, n := picker_tabs_for(cat)
		if n > 0 {
			idx := 0
			for t, i in tabs[:n] do if picker_tab_eq(t, p.tab) do idx = i
			step := (ev.mods & MOD_SHIFT) != 0 ? n - 1 : 1
			picker_switch_tab(cat, tabs[(idx + step) % n])
		}
		return "", true
	}
	cur: Picker_Row
	has := p.at >= 0 && p.at < len(rows)
	if has do cur = rows[p.at]
	#partial switch ev.key {
	case .Down, .Up:
		p.at = picker_next(cat, has ? p.at : -1, ev.key == .Down ? 1 : -1)
		if !has && ev.key == .Up do p.at = picker_next(cat, len(rows), -1)
	case .Right:
		if !picker_step_effort(cat, efforts, 1) do return "", false
	case .Left:
		if !picker_step_effort(cat, efforts, -1) do return "", false
	case .Backspace:
		if p.qn == 0 do return "", false
		p.qn -= 1
		for p.qn > 0 && p.query[p.qn] & 0xC0 == 0x80 do p.qn -= 1
		p.scroll = 0
		p.at = picker_next(cat, -1, 1)
	case .Escape:
		if p.qn == 0 do return "", false
		p.qn, p.scroll = 0, 0
		p.at = picker_next(cat, -1, 1)
	case .Space:
		return "", p.qn > 0 // arrives as text
	case .Enter:
		if !has do return "", true
		if cur.kind == .Update {
			codex_update_start()
			break
		}
		return picker_take(cat, cur, efforts), true
	case:
		return "", false
	}
	picker_clamp(popup, cat, efforts, true)
	return "", true
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Fades and shifts what was drawn since `from`: the popup's entrance and exit, the agent list's slide.
@(private = "file")
picker_fade :: proc(dl: ^Draw_List, from: i32, alpha, dx, dy: f32) {
	if alpha >= 0.999 && dx == 0 && dy == 0 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= alpha
		q.border_a *= alpha
		q.x += dx
		q.y += dy
		if q.clip_w > 0 {
			q.clip_x += dx
			q.clip_y += dy
		}
		if q.fade_size > 0 {
			q.fade_y0 += dy
			q.fade_y1 += dy
		}
	}
}

// The composer's picker: surface, contents and motion. Call it every frame while open, and with
// open=false after it closes, until it has faded (it returns whether it is still moving).
model_picker_draw_popup :: proc(dl: ^Draw_List, popup, trigger: Rect, cat: []Model_Spec, sel_id: string, mx, my: f32, th: ^Theme, pt, dt: f32, open: bool) -> bool {
	p := &g_picker
	if !open && !p.shown do return false
	p.open.target = open ? 1 : 0
	anim := spring_step(&p.open, dt, open ? PICKER_OPEN_S : PICKER_CLOSE_S)
	if !open && p.open.value < 0.01 {
		p.shown = false
		p.open = {}
		return false
	}
	p.shown = true
	o := p.open.value
	toward := popup.y + popup.h * 0.5 < trigger.y ? f32(1) : f32(-1) // slides out of the button
	dy := (1 - o) * 4 * toward
	start := dl.count
	mp_glass := glass_enabled() && !glass_workspace_covered()
	mp_tok: Glass_Token
	if mp_glass {
		shifted := Rect{popup.x, popup.y + dy, popup.w, popup.h}
		mp_tok = glass_surface_begin(dl, GLASS_ID_MODEL_PICKER, shifted, 14.0, alpha = clamp(o, 0.0, 1.0), interactive = true)
	} else {
		draw_surface(dl, popup, 3, 14.0, th, 2)
	}
	old := clip_push(dl, popup)
	anim |= draw_model_picker(dl, popup, cat, sel_id, mx, my, th, pt, dt)
	dl.clip = old
	picker_fade(dl, start, o, 0, dy)
	if mp_glass do glass_surface_end(dl, mp_tok)
	return anim
}

@(private = "file")
picker_tab_pill :: proc(slot: Rect) -> Rect {
	w := min(34.0, max(16.0, slot.w - 2.0))
	return Rect{slot.x + (slot.w - w) * 0.5, slot.y, w, slot.h}
}

@(private = "file")
draw_picker_tabs :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, mx, my: f32, th: ^Theme) {
	bar := picker_tabs_rect(popup)
	draw_rect(dl, bar, th.hover_fill, bar.h * 0.5, th.border, 1.0)
	rects, tabs, n := picker_tabs_layout(popup, cat)
	active := 0
	for i in 0 ..< n do if picker_tab_eq(tabs[i], g_picker.tab) do active = i
	if active >= n do active = 0
	if n > 0 {
		ar := picker_tab_pill(rects[active])
		thumb := th.dark ? th.surfaces[3] : th.surfaces[1]
		if !th.dark do draw_shadow(dl, ar, ar.h * 0.5, 4.0, 1.0, Color{0, 0, 0, 0.05})
		draw_rect(dl, ar, thumb, ar.h * 0.5, th.border, 0.5)
	}
	for i in 0 ..< n {
		r := rects[i]
		tab := tabs[i]
		hov := rect_contains(r, mx, my)
		on := i == active
		tx, ty := r.x + r.w * 0.5, r.y + r.h * 0.5
		sz := clamp(r.w * 0.45, 8.0, 14.5)
		col := (on || hov) ? th.text : th.text_muted
		if picker_tab_is_favorites(tab) {
			draw_ui_icon(dl, .Star_Filled, tx, ty, max(8.0, sz - 1.0), col)
		} else if tab.logo != .None {
			logo_col := on ? agent_logo_tint(tab.logo, th) : (hov ? th.text : th.text_muted)
			draw_agent_logo(dl, tab.logo, tx, ty, sz, logo_col)
		} else {
			draw_ui_icon(dl, .Message_Chat_Circle, tx, ty, max(8.0, sz - 1.0), col)
		}
		tip(r, picker_tab_label(tab, g_app.locale), "", 7600 + i)
	}
}

// The picker's contents inside `popup`; efforts=false leaves the footer out.
draw_model_picker :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, sel_id: string, mx, my: f32, th: ^Theme, pt, dt: f32, efforts := true) -> (anim: bool) {
	p := &g_picker
	rows := picker_rows(cat)
	if p.reveal {
		picker_clamp(popup, cat, efforts, true)
		p.reveal = false
	} else do picker_clamp(popup, cat, efforts, false)

	// Tabs and search
	draw_picker_tabs(dl, popup, cat, mx, my, th)
	sr := picker_search_rect(popup)
	draw_ui_icon(dl, .Search_Md, sr.x + 14, sr.y + sr.h * 0.5, 13.0, th.text_muted)
	tx := sr.x + 28
	if p.qn > 0 {
		w := draw_text_ellipsized(dl, string(p.query[:p.qn]), tx, sr, sr.w - 36, pt, th.text, .Regular)
		draw_rect(dl, Rect{tx + w + 1, sr.y + sr.h * 0.5 - pt * 0.62, 1.5, pt * 1.24}, th.text)
	} else {
		draw_text_ellipsized(dl, tr(g_app.locale, .Search_Models), tx, sr, sr.w - 36, pt, th.text_muted, .Regular)
	}
	draw_rect(dl, Rect{popup.x, sr.y + PICKER_SEARCH_H - 1, popup.w, 1}, th.border)

	// List
	vp := picker_list_vp(popup, cat, efforts)
	area := vp
	list_start := dl.count
	{
		hot := p.at >= 0 && p.at < len(rows)
		old := clip_push(dl, area)
		defer dl.clip = old
		hr: Rect
		if hot do hr = picker_row_rect(vp, rows[p.at])
		fluid_hover_target(&p.hover, hr, hot)
		anim |= fluid_hover_step(&p.hover, dt)
		draw_fluid_hover(dl, &p.hover, th.hover_fill, 8.0)
		base, cur_sub := acp_model_split(sel_id)
		fade := scroll_fade_push(dl, area, p.scroll, picker_content_h(rows))
		defer dl.fade = fade
		if len(rows) == 0 {
			msg := tr(g_app.locale, .No_Matches)
			if picker_tab_is_favorites(p.tab) && p.qn == 0 do msg = tr(g_app.locale, .Picker_No_Favorites)
			r := Rect{vp.x + PICKER_PAD, area.y - p.scroll, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
			draw_text_ellipsized(dl, msg, r.x + 10, r, r.w - 20, pt, th.text_muted, .Regular)
		}
		for r, k in rows {
			rr := picker_row_rect(vp, r)
			if rr.y + rr.h < area.y || rr.y > area.y + area.h do continue
			draw_picker_row(dl, rr, cat, r, k == p.at, base, cur_sub, sel_id, mx, my, th, pt, efforts)
		}
	}
	if p.slide.value < 0.999 {
		anim |= spring_step(&p.slide, dt, PICKER_SLIDE_S)
		picker_fade(dl, list_start, p.slide.value, (1 - p.slide.value) * 14 * p.slide_dir, 0)
	}

	if !efforts do return
	fh := picker_footer_h(cat, efforts)
	if fh <= 0 do return
	draw_rect(dl, Rect{popup.x, popup.y + popup.h - PICKER_PAD - fh + PICKER_PAD, popup.w, 1}, th.border)
	anim |= draw_picker_slider(dl, popup, cat, mx, my, th, pt, dt)
	draw_picker_code_mode(dl, popup, cat, mx, my, th, pt)
	return
}

@(private = "file")
draw_picker_row :: proc(dl: ^Draw_List, rr: Rect, cat: []Model_Spec, r: Picker_Row, hot: bool, base, cur_sub, sel_id: string, mx, my: f32, th: ^Theme, pt: f32, efforts: bool) {
	cy := rr.y + rr.h * 0.5
	lx := rr.x + 32
	right := rr.x + rr.w - 10
	if picker_row_favoritable(r) do right -= PICKER_STAR_W
	switch r.kind {
	case .Note:
		logo := model_logo_for_provider(r.prov)
		c := th.text_muted
		c[3] *= 0.6
		draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, c)
		draw_text_ellipsized(dl, model_provider_note(r.prov, model_provider_status(r.prov)), lx, rr, right - lx, pt, th.text_muted, .Regular)
	case .Update:
		label, action := codex_update_row_text(g_app.locale)
		running := g_codex_update.state == .Running
		draw_ui_icon(dl, .Refresh_Cw_01, rr.x + 17, cy, 12.0, hot && !running ? th.text : th.text_muted)
		if len(action) > 0 {
			aw := measure_text(action, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, action, right - aw, rr, aw, pt - 1.5, hot ? th.text : th.text_muted, .Regular)
			right -= aw + 10
		}
		draw_text_ellipsized(dl, label, lx, rr, max(0, right - lx), pt, running ? th.text_muted : hot ? th.text : th.text_secondary, .Regular)
	case .Model:
		m := cat[r.mi]
		if m.provider == .Acp do m.efforts = acp_model_efforts(m.id)
		chosen := m.id == sel_id
		logo := m.provider == .Acp ? m.logo_id : model_logo_for_provider(m.provider)
		if logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot || chosen ? agent_logo_tint(logo, th) : th.text_muted)
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		// The level it runs at: the one typed after its name, else, on the highlighted row, its own.
		tag := ""
		strong := false
		if lv, ok := picker_typed_level(m); ok && efforts {
			tag, strong = effort_label(lv), true
		} else if hot && efforts && m.efforts != {} {
			if e := picker_cur_effort(m); e != .Default do tag = effort_label(e)
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		draw_picker_name(dl, m.label, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	case .Cli_Default:
		pick_id := picker_pick(cat, r)
		chosen := pick_id == sel_id
		logo := model_logo_for_provider(r.prov)
		if r.prov == .Acp && r.mi >= 0 && r.mi < len(cat) do logo = cat[r.mi].logo_id
		if logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot || chosen ? agent_logo_tint(logo, th) : th.text_muted)
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		spec, has_spec := picker_row_spec(cat, r)
		tag := ""
		strong := false
		if has_spec {
			if lv, ok := picker_typed_level(spec); ok && efforts {
				tag, strong = effort_label(lv), true
			} else if hot && efforts && model_effective_efforts(spec) != {} {
				if e := picker_cur_effort(spec); e != .Default do tag = effort_label(e)
			}
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		title := model_default_row_title(pick_id)
		// Small "Agent default" / "CLI default" caption beside the model's name.
		sub := model_default_row_tag(pick_id)
		if len(sub) > 0 {
			name_w := measure_text(title, pt, .Regular)
			sw := min(measure_text(sub, pt - 1.5, .Regular), max(0, right - lx - name_w - 10))
			if sw >= 20 {
				draw_text_ellipsized(dl, sub, right - sw, rr, sw, pt - 1.5, th.text_muted, .Regular)
				right -= sw + 10
			}
		}
		draw_picker_name(dl, title, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	case .Sub:
		name, from := acp_model_name(r.sub)
		agent_lbl := cat[r.mi].label
		if g_picker.tab.kind != .Acp do from = agent_lbl // Favorites: whose model it is
		else if strings.equal_fold(from, agent_lbl) do from = ""
		if logo := cat[r.mi].logo_id; logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot ? agent_logo_tint(logo, th) : th.text_muted)
		chosen := base == cat[r.mi].id && r.sub.id == cur_sub
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		// Effort tag: typed level after the name, or the current level on the highlighted row.
		sub_spec := Model_Spec{provider = .Acp, efforts = r.sub.efforts}
		tag := ""
		strong := false
		if lv, ok := picker_typed_level(sub_spec); ok && efforts {
			tag, strong = effort_label(lv), true
		} else if hot && efforts && r.sub.efforts != {} {
			if e := picker_cur_effort(sub_spec); e != .Default do tag = effort_label(e)
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		// Who serves it, when that isn't the agent itself (or in Favorites).
		if len(from) > 0 {
			fw := min(measure_text(from, pt - 1.5, .Regular), rr.w * 0.4)
			draw_text_ellipsized(dl, from, right - fw, rr, fw, pt - 1.5, th.text_muted, .Regular)
			right -= fw + 8
		}
		draw_picker_name(dl, name, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	}
	if picker_row_favoritable(r) {
		star := picker_star_rect(rr)
		id := picker_pick(cat, r)
		fav := agent_defaults_model_favorite(id)
		star_hot := rect_contains(star, mx, my)
		col := fav ? th.text : (star_hot ? th.text_secondary : th.text_muted)
		draw_ui_icon(dl, fav ? .Star_Filled : .Star, star.x + star.w * 0.5, cy, 12.5, col)
	}
}

// A name with the letters the search matched drawn brighter.
@(private = "file")
draw_picker_name :: proc(dl: ^Draw_List, name: string, mask: u64, x: f32, rr: Rect, max_w, pt: f32, col: Color, th: ^Theme) {
	if mask == 0 || measure_text(name, pt, .Regular) > max_w {
		draw_text_ellipsized(dl, name, x, rr, max_w, pt, col, .Regular)
		return
	}
	dim := th.text_muted
	base := rr.y + rr.h * 0.5 + pt * 0.35
	i := 0
	for i < len(name) {
		hit := i < 64 && mask & (u64(1) << uint(i)) != 0
		j := i + 1
		for j < len(name) && (j < 64 && mask & (u64(1) << uint(j)) != 0) == hit do j += 1
		draw_text(dl, name[i:j], x + measure_text(name[:i], pt, .Regular), base, pt, hit ? th.text : dim, .Regular)
		i = j
	}
}

// Dark ink that keeps text readable over the bright blue->violet->purple fill.
@(private = "file")
picker_fill_ink :: proc() -> Color {
	return Color{0.025, 0.045, 0.07, 1.0}
}

// Draws text normally, then again in ink where the animated fill sits underneath it.
@(private = "file")
draw_picker_contrast_text :: proc(dl: ^Draw_List, text: string, x: f32, rr: Rect, max_w, pt: f32, style: Font_Style, base, ink: Color, fill_edge: f32) -> f32 {
	w := draw_text_ellipsized(dl, text, x, rr, max_w, pt, base, style)
	cw := min(fill_edge, x + max_w) - x
	if cw > 0.5 {
		old := clip_push(dl, Rect{x, rr.y, cw, rr.h})
		_ = draw_text_ellipsized(dl, text, x, rr, max_w, pt, ink, style)
		dl.clip = old
	}
	return w
}

// Dithered blue->violet->purple fill for the effort track (shader.metal / quad.shader kind 27).
@(private = "file")
draw_picker_fill :: proc(dl: ^Draw_List, track: Rect, rad, fill, alpha, phase, max_glow, flash: f32) {
	if fill <= 0.001 || alpha <= 0.001 do return
	draw_push(dl, Quad{
		x = track.x, y = track.y, w = track.w, h = track.h,
		r = max_glow, g = flash, b = 1, a = alpha,
		corner_radius = rad,
		kind = 27,
		u0 = fill, v0 = phase,
		u1 = fill, v1 = phase,
	})
}

// Intelligence: the chosen model's reasoning levels on a track. Label left, level right, a thin
// handle where the fill ends; hovering previews a level with a bubble over it.
@(private = "file")
draw_picker_slider :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, mx, my: f32, th: ^Theme, pt, dt: f32) -> (anim: bool) {
	p := &g_picker
	spec, steps, opts, _ := picker_footer(cat, true)
	track := picker_slider_rect(popup, cat, true)
	if steps == 0 || track.w <= 0 do return
	k := picker_cur_step(spec, opts, steps)
	want := f32(k) / f32(steps - 1)
	at_max := steps > 1 && k == steps - 1
	if !p.knob_set {
		p.knob = spring_init(want)
		p.max_glow = spring_init(at_max ? 1 : 0)
		p.was_max = at_max
		p.knob_set = true
	}
	if at_max && !p.was_max {
		p.max_flash_on = true
		p.max_flash = 0
	}
	if !at_max {
		p.max_flash_on = false
		p.max_flash = 0
	}
	p.was_max = at_max
	reduced := diri_os_reduce_motion()
	if reduced {
		p.max_flash_on = false
		p.max_flash = 0
	}
	if p.max_flash_on {
		p.max_flash += dt / PICKER_MAX_FLASH_S
		if p.max_flash >= 1 {
			p.max_flash = 0
			p.max_flash_on = false
		}
		anim = true
	}
	p.max_glow.target = at_max ? 1 : 0
	glow_anim := spring_step(&p.max_glow, dt, PICKER_MAX_GLOW_S)
	anim |= glow_anim
	if !p.pressed do p.knob.target = want // pressed: the press point, or the pointer while dragging
	knob_anim := spring_step(&p.knob, dt, PICKER_KNOB_S)
	anim |= knob_anim
	fill_frac := clamp(p.knob.value, 0, 1)
	if !reduced && fill_frac > 0.001 {
		p.fill_phase += dt
		anim = true
	}
	hov := picker_slider_hit(track, mx, my) && p.hover_k >= 0
	if !hov do p.hover_k = -1
	rad: f32 = 10
	fill_edge := track.x + fill_frac * track.w
	ink := picker_fill_ink()
	draw_rect(dl, track, th.hover_fill, rad)
	if hov && !p.pressed && p.hover_k > k {
		prev := f32(p.hover_k) / f32(steps - 1)
		draw_picker_fill(dl, track, rad, prev, 0.38, p.fill_phase, 0, 0)
	}
	draw_picker_fill(dl, track, rad, fill_frac, 1.0, p.fill_phase, clamp(p.max_glow.value, 0, 1), p.max_flash_on ? p.max_flash : 0)

	label := "Intelligence"
	value := effort_label(opts[k])
	lw := draw_picker_contrast_text(dl, label, track.x + 12, track, track.w * 0.5, pt, .Regular, th.text_secondary, ink, fill_edge)
	vw := min(measure_text(value, pt, .Medium), track.w * 0.4)
	draw_picker_contrast_text(dl, value, track.x + track.w - 12 - vw, track, vw, pt, .Medium, th.text, ink, fill_edge)

	// Steps, while the pointer is on the track, where the words leave room for them.
	if hov || p.pressed do for s in 0 ..< steps {
		x := picker_step_x(track, s, steps)
		if s == k || x < track.x + 12 + lw + 8 || x > track.x + track.w - 12 - vw - 8 do continue
		d: f32 = s == p.hover_k ? 3.75 : 3
		c := x < fill_edge ? ink : th.text_muted
		c[3] *= s == p.hover_k ? 0.9 : 0.5
		draw_rect(dl, Rect{x - d * 0.5, track.y + track.h * 0.5 - d * 0.5, d, d}, c, d * 0.5)
	}

	// Handle: a thin pill capping the animated fill so its edge never ends flat.
	pill_w: f32 = hov || p.pressed ? 5.5 : 5.0
	pill_h: f32 = hov || p.pressed ? 24.0 : 22.0
	pill_x := clamp(fill_edge - pill_w * 0.5, track.x + 2.0, track.x + track.w - pill_w - 2.0)
	pill_r := Rect{pill_x, track.y + (track.h - pill_h) * 0.5, pill_w, pill_h}
	draw_shadow(dl, pill_r, pill_w * 0.5, 4.0, 1.0, Color{0, 0, 0, p.pressed ? 0.32 : 0.24})
	draw_rect(dl, pill_r, Color{1, 1, 1, p.pressed ? 0.98 : 0.95}, pill_w * 0.5, Color{0, 0, 0, 0.08}, 0.5)

	// Bubble: the level a click gives, after a short rest over the track; not while pressing.
	if hov && !p.pressed do p.hover_in += dt
	else do p.hover_in = 0
	if hov && !p.pressed && p.hover_in < PICKER_BUBBLE_DELAY do anim = true
	p.bubble.target = hov && !p.pressed && p.hover_in >= PICKER_BUBBLE_DELAY ? 1 : 0
	anim |= spring_step(&p.bubble, dt, p.bubble.target > 0 ? PICKER_BUBBLE_S : PICKER_BUBBLE_S * 0.75)
	if p.bubble.value > 0.01 && p.hover_k >= 0 {
		text := effort_label(opts[p.hover_k])
		bpt: f32 = 12
		bw := measure_text(text, bpt, .Medium) + 16
		bh: f32 = 24
		bx := clamp(picker_step_x(track, p.hover_k, steps) - bw * 0.5, popup.x + 4, popup.x + popup.w - 4 - bw)
		by := track.y - 8 - bh + (1 - p.bubble.value) * 4
		start := dl.count
		br := Rect{bx, by, bw, bh}
		draw_rect(dl, br, th.primary_bg, 7)
		draw_text_ellipsized(dl, text, bx + 8, br, bw - 16, bpt, th.primary_fg, .Medium)
		picker_fade(dl, start, p.bubble.value, 0, 0)
	}
	return
}

// A setting of the chat, not of the model: it stays with the chat whichever Claude model runs it.
@(private = "file")
draw_picker_code_mode :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, mx, my: f32, th: ^Theme, pt: f32) {
	r := model_picker_code_mode_rect(popup, cat)
	if r.w <= 0 do return
	on, locked := code_mode_current(&g_app)
	hov := rect_contains(r, mx, my) && !locked
	if hov do draw_rect(dl, r, th.hover_fill, 8.0)
	draw_text_ellipsized(dl, "Code Mode", r.x + 12, r, max(0, r.w - 60), pt, locked ? th.text_muted : th.text_secondary, .Regular)
	start := dl.count
	draw_settings_switch(dl, Rect{r.x + r.w - 8 - 26, r.y + (r.h - 16) * 0.5, 26, 16}, on, hov, th)
	if locked do picker_fade(dl, start, 0.5, 0, 0)
	tip(r, locked ? "Set when the chat starts" : "Claude runs its tools from code, several at a time")
}
