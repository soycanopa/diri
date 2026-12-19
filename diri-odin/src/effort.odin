package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── Reasoning effort ────────────────────────────────────────────────────────
// The levels each model supports come from its CLI (Claude `initialize`, Codex
// models_cache.json, agy effort-suffixed model variants); nothing is assumed. `Default`
// sends no effort, so the CLI uses its own setting. The composer keeps one choice per
// provider; a model that lacks the chosen level runs at Default.

Effort_Level :: enum u8 {
	Default,
	Off, // Codex "none"
	Minimal,
	Low,
	Medium,
	High,
	XHigh,
	Max,
	Ultra,
	Persistent,
}

Effort_Set :: bit_set[Effort_Level; u16]

effort_parse :: proc(s: string) -> (Effort_Level, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "none":    return .Off, true
	case "minimal": return .Minimal, true
	case "low":     return .Low, true
	case "medium":  return .Medium, true
	case "high":    return .High, true
	case "xhigh":   return .XHigh, true
	case "max":        return .Max, true
	case "ultra":      return .Ultra, true
	case "persistent": return .Persistent, true
	}
	return .Default, false
}

// The value the CLIs accept; "" for Default.
effort_wire :: proc(e: Effort_Level) -> string {
	switch e {
	case .Default: return ""
	case .Off:     return "none"
	case .Minimal: return "minimal"
	case .Low:     return "low"
	case .Medium:  return "medium"
	case .High:    return "high"
	case .XHigh:   return "xhigh"
	case .Max:        return "max"
	case .Ultra:      return "ultra"
	case .Persistent: return "persistent"
	}
	return ""
}

effort_label :: proc(e: Effort_Level) -> string {
	switch e {
	case .Default: return "Default"
	case .Off:     return "Off"
	case .Minimal: return "Minimal"
	case .Low:     return "Low"
	case .Medium:  return "Medium"
	case .High:    return "High"
	case .XHigh:   return "Extra high"
	case .Max:        return "Max"
	case .Ultra:      return "Ultra"
	case .Persistent: return "Persistent"
	}
	return ""
}

// Picker rows for a model: Default first, then its levels low to high. Empty when the
// model reports no levels.
effort_options :: proc(spec: Model_Spec, out: ^[16]Effort_Level) -> int {
	if spec.efforts == {} do return 0
	n := 0
	// A model whose plain ID already runs at a level (agy variants) lists only its levels.
	if spec.default_effort == .Default {
		out[n] = .Default
		n += 1
	}
	for e in Effort_Level {
		if e != .Default && e in spec.efforts {
			out[n] = e
			n += 1
		}
	}
	return n
}

// ── Composer choice (main thread), persisted in ~/.diri-odin/effort.json ────

Effort_Acp_Entry :: struct {
	agent:  string, // base model ID, "acp:grok-build"
	effort: Effort_Level,
}

when ODIN_TEST { // one app per test thread, like the model (model_catalog.odin)
	@(private = "file", thread_local) g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file", thread_local) g_effort_acp:    [dynamic]Effort_Acp_Entry
	@(private = "file", thread_local) g_effort_loaded: bool
} else {
	@(private = "file") g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file") g_effort_acp:    [dynamic]Effort_Acp_Entry
	@(private = "file") g_effort_loaded: bool
}

@(private = "file")
effort_path :: proc() -> string {
	return fmt.tprintf("%s/effort.json", diri_ensure_data_dir())
}

@(private = "file")
effort_acp_clear_unlocked :: proc() {
	for e in g_effort_acp do delete(e.agent, runtime.heap_allocator())
	clear(&g_effort_acp)
}

@(private = "file")
effort_parse_saved :: proc(s: string) -> (Effort_Level, bool) {
	t := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if len(t) == 0 || t == "default" || t == "auto" do return .Default, true
	return effort_parse(t)
}

@(private = "file")
effort_load :: proc() {
	if g_effort_loaded do return
	g_effort_loaded = true
	when ODIN_TEST do return
	data, err := os.read_entire_file_from_path(effort_path(), context.temp_allocator)
	if err != nil do return
	val, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return
	obj, ok := val.(json.Object)
	if !ok do return
	for p in Agent_Provider {
		if e, ok_e := effort_parse_saved(json_obj_str(obj, provider_name(p), "")); ok_e do g_effort_sel[p] = e
	}
	effort_acp_clear_unlocked()
	for key, v in obj {
		k := string(key)
		if !strings.has_prefix(k, ACP_MODEL_PREFIX) do continue
		base, _ := acp_model_split(k)
		if len(base) <= len(ACP_MODEL_PREFIX) do continue
		str, is_s := v.(json.String)
		if !is_s do continue
		e, ok_e := effort_parse_saved(string(str))
		if !ok_e do continue
		append(&g_effort_acp, Effort_Acp_Entry{agent = strings.clone(base, runtime.heap_allocator()), effort = e})
	}
}

// The daemon outlives the app's choices: read the file again.
effort_reload :: proc() {
	g_effort_loaded = false
	effort_load()
}

@(private = "file")
effort_save_unlocked :: proc() {
	when ODIN_TEST do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	first := true
	for prov in Agent_Provider {
		if g_effort_sel[prov] == .Default do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, provider_name(prov))
		strings.write_byte(&sb, ':')
		json_write_str(&sb, effort_wire(g_effort_sel[prov]))
	}
	for e in g_effort_acp {
		if len(e.agent) == 0 do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, e.agent)
		strings.write_byte(&sb, ':')
		json_write_str(&sb, e.effort == .Default ? "default" : effort_wire(e.effort))
	}
	strings.write_string(&sb, "}\n")
	path := effort_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb)) == nil do _ = os.rename(tmp, path)
}

effort_selected :: proc(p: Agent_Provider) -> Effort_Level {
	effort_load()
	return g_effort_sel[p]
}

effort_select :: proc(p: Agent_Provider, e: Effort_Level) {
	effort_load()
	changed := g_effort_sel[p] != e
	g_effort_sel[p] = e
	if p == .Acp {
		// Legacy shared selector: apply to per-agent choices too.
		for &entry in g_effort_acp {
			if entry.effort != e {entry.effort = e; changed = true}
		}
	}
	if !changed do return
	effort_save_unlocked()
}

effort_acp_base :: proc(agent_id: string) -> string {
	base, _ := acp_model_split(strings.trim_space(agent_id))
	if len(base) <= len(ACP_MODEL_PREFIX) || !strings.has_prefix(base, ACP_MODEL_PREFIX) do return ""
	return base
}

// Reasoning effort chosen for one ACP agent (falls back to the shared ACP choice).
effort_selected_acp :: proc(agent_id: string) -> Effort_Level {
	base := effort_acp_base(agent_id)
	if len(base) == 0 do return .Default
	effort_load()
	for e in g_effort_acp do if e.agent == base do return e.effort
	return g_effort_sel[.Acp]
}

effort_select_acp :: proc(agent_id: string, e: Effort_Level) {
	base := effort_acp_base(agent_id)
	if len(base) == 0 do return
	effort_load()
	changed := false
	if g_effort_sel[.Acp] != e {
		g_effort_sel[.Acp] = e // keep effort_selected(.Acp) in step with the latest pick
		changed = true
	}
	found := false
	for &entry in g_effort_acp {
		if entry.agent == base {
			found = true
			if entry.effort != e {entry.effort = e; changed = true}
			break
		}
	}
	if !found {
		append(&g_effort_acp, Effort_Acp_Entry{agent = strings.clone(base, runtime.heap_allocator()), effort = e})
		changed = true
	}
	if changed do effort_save_unlocked()
}

// Selects effort for the target a spec runs on: per ACP agent, or per built-in provider.
effort_selected_for_spec :: proc(spec: Model_Spec) -> Effort_Level {
	if spec.provider == .Acp {
		base := effort_acp_base(spec.id)
		if len(base) > 0 do return effort_selected_acp(base)
		return g_effort_sel[.Acp] // .Acp with malformed ID
	}
	return effort_selected(spec.provider)
}

effort_select_for_spec :: proc(spec: Model_Spec, e: Effort_Level) {
	if spec.provider == .Acp {
		base := effort_acp_base(spec.id)
		if len(base) > 0 {
			effort_select_acp(base, e)
			return
		}
	}
	effort_select(spec.provider, e)
}

// The level a send with `spec` uses: the target's choice when the model supports it.
effort_for_spec :: proc(spec: Model_Spec) -> Effort_Level {
	e := effort_selected_for_spec(spec)
	return e in model_effective_efforts(spec) ? e : .Default
}

// Clamps a requested level to what the model supports (daemon side).
effort_clamp :: proc(spec: Model_Spec, e: Effort_Level) -> Effort_Level {
	return e in model_effective_efforts(spec) ? e : .Default
}

// Composer trigger text: the model name, plus the level when one is chosen.
model_trigger_label :: proc(spec: Model_Spec) -> string {
	e := effort_for_spec(spec)
	if e == .Default || e == spec.default_effort do return spec.label
	return fmt.tprintf("%s · %s", spec.label, effort_label(e))
}

// Steps reasoning effort down (dir < 0) or up (dir > 0) through the levels `spec` supports.
// Returns changed = false when the model supports no effort levels or is already at the end.
effort_step :: proc(spec: Model_Spec, dir: int) -> (next: Effort_Level, changed: bool) {
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	if n <= 1 || dir == 0 do return .Default, false
	cur := effort_for_spec(spec)
	if cur == .Default && spec.default_effort != .Default {
		cur = spec.default_effort
	}
	idx := 0
	for i in 0 ..< n {
		if opts[i] == cur {
			idx = i
			break
		}
	}
	step := dir > 0 ? 1 : -1
	ni := clamp(idx + step, 0, n - 1)
	if ni == idx do return opts[idx], false
	effort_select(spec.provider, opts[ni])
	return opts[ni], true
}

@(private = "file")
g_effort_toast: struct {
	buf:   [64]u8,
	n:     int,
	timer: f32,
}

effort_toast_show :: proc(e: Effort_Level) {
	lbl := fmt.bprintf(g_effort_toast.buf[:], "%s effort", effort_label(e))
	g_effort_toast.n = len(lbl)
	g_effort_toast.timer = 1.15
}

effort_toast_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y, dt: f32) -> bool {
	if g_effort_toast.timer <= 0 || g_effort_toast.n <= 0 do return false
	g_effort_toast.timer = max(0, g_effort_toast.timer - dt)
	notice_capsule_draw(dl, th, sheet, top_y, string(g_effort_toast.buf[:g_effort_toast.n]), g_effort_toast.timer)
	return g_effort_toast.timer > 0
}
