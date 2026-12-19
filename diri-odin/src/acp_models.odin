package diri

// The models an agent such as OpenCode, Cursor or Devin offers inside itself.
//
// A model ID "acp:<agent>" runs the agent on its own default; "acp:<agent>/<model>" asks it for
// one model, named the way the agent names it ("acp:opencode/opencode/big-pickle").
//
// Nothing here is hardcoded. The list is what the agent last reported:
//   session/new and session/load answer with it, so one chat with an agent fills its list;
//   `opencode models` prints the same list without starting a session, so OpenCode's is there
//   before the first chat (models_refresh_work).
// It is kept per agent in ~/.diri-odin/agent-models/<agent>.json: the daemon writes, the app reads.
// A model that isn't in the list still works: the agent itself accepts or refuses it.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

Acp_Model :: struct {
	id, name: string,
	efforts:  Effort_Set,
}

// How a session takes a model (the two ways agents have shipped).
Acp_Model_Way :: enum u8 {
	None,   // it offers no choice
	Config, // session/set_config_option
	Set,    // session/set_model
}

Acp_Model_Choice :: struct {
	way:     Acp_Model_Way,
	option:  string, // Config: the option's ID
	current: string,
	models:  [dynamic]Acp_Model,
}

// A session's reasoning effort configOption (ACP category "thought_level").
Acp_Effort_Choice :: struct {
	option:  string,     // configId to send in session/set_config_option
	current: string,     // currentValue reported by the agent
	efforts: Effort_Set, // parsed Effort_Level values offered by options[]
}

// "acp:opencode/opencode/big-pickle" -> "acp:opencode", "opencode/big-pickle".
acp_model_split :: proc(model_id: string) -> (base, model: string) {
	if !strings.has_prefix(model_id, ACP_MODEL_PREFIX) do return model_id, ""
	if i := strings.index_byte(model_id, '/'); i >= 0 do return model_id[:i], model_id[i + 1:]
	return model_id, ""
}

// What a session/new or session/load result offers. Strings point into `res`.
acp_model_choice :: proc(res: json.Object, allocator := context.temp_allocator) -> (c: Acp_Model_Choice) {
	c.models = make([dynamic]Acp_Model, 0, 16, allocator)
	add :: proc(c: ^Acp_Model_Choice, v: json.Value, id_key: string) {
		o, ok := v.(json.Object)
		if !ok do return
		if sub, has := o["options"].(json.Array); has { // a named group of options
			for s in sub do add(c, s, id_key)
			return
		}
		id := json_obj_str(o, id_key, "")
		if len(id) > 0 do append(&c.models, Acp_Model{id = id, name = json_obj_str(o, "name", id)})
	}
	if opts, ok := res["configOptions"].(json.Array); ok {
		for v in opts {
			o, is_o := v.(json.Object)
			if !is_o || json_obj_str(o, "type", "select") != "select" do continue
			id := json_obj_str(o, "id", "")
			if json_obj_str(o, "category", "") != "model" && id != "model" do continue
			c.way, c.option, c.current = .Config, id, json_obj_str(o, "currentValue", "")
			if arr, is_a := o["options"].(json.Array); is_a do for s in arr do add(&c, s, "value")
			return
		}
	}
	if m, ok := res["models"].(json.Object); ok {
		c.way, c.current = .Set, json_obj_str(m, "currentModelId", "")
		if arr, is_a := m["availableModels"].(json.Array); is_a do for s in arr do add(&c, s, "modelId")
	}
	return
}

// Reasoning effort configOption in a session/new, session/load or session/set_config_option result.
// Strings point into `res`.
acp_effort_choice :: proc(res: json.Object) -> (c: Acp_Effort_Choice) {
	add :: proc(c: ^Acp_Effort_Choice, v: json.Value) {
		o, ok := v.(json.Object)
		if !ok do return
		if sub, has := o["options"].(json.Array); has {
			for s in sub do add(c, s)
			return
		}
		val := json_obj_str(o, "value", "")
		if e, ok_e := effort_parse(val); ok_e do c.efforts += {e}
	}
	opts, ok := res["configOptions"].(json.Array)
	if !ok do return
	for v in opts {
		o, is_o := v.(json.Object)
		if !is_o || json_obj_str(o, "type", "select") != "select" do continue
		id := json_obj_str(o, "id", "")
		cat := json_obj_str(o, "category", "")
		if cat != "thought_level" && id != "effort" && id != "thought_level" && id != "reasoning_effort" do continue
		c.option = id
		c.current = json_obj_str(o, "currentValue", "")
		if arr, is_a := o["options"].(json.Array); is_a do for s in arr do add(&c, s)
		return
	}
	return
}

// ── The kept lists ───────────────────────────────────────────────────────────

@(private = "file") ACP_MODELS_FILE_VERSION :: 2

@(private = "file")
Acp_Model_List :: struct {
	agent:           string,
	at:              time.Time, // the file's
	looked:          time.Tick,
	version:         int,
	default_model:   string,
	default_efforts: Effort_Set,
	models:          []Acp_Model,
}
@(private = "file") g_acp_lists:    [dynamic]^Acp_Model_List
@(private = "file") g_acp_lists_mu: sync.Mutex
@(private = "file") ACP_MODELS_LOOK_MS :: 1000

// Lists are never freed: rows and specs point into them. They change a few times a day at most.
@(private = "file")
acp_list_for :: proc(agent: string) -> ^Acp_Model_List {
	for l in g_acp_lists do if l.agent == agent do return l
	al := runtime.heap_allocator()
	if g_acp_lists == nil do g_acp_lists = make([dynamic]^Acp_Model_List, al)
	l := new(Acp_Model_List, al)
	l.agent = strings.clone(agent, al)
	append(&g_acp_lists, l)
	return l
}

@(private = "file")
acp_models_path :: proc(agent: string) -> string {
	return fmt.tprintf("%s/agent-models/%s.json", diri_ensure_data_dir(), agent)
}

@(private = "file")
acp_models_set :: proc(l: ^Acp_Model_List, models: []Acp_Model) {
	al := runtime.heap_allocator()
	out := make([]Acp_Model, len(models), al)
	for m, i in models do out[i] = {id = strings.clone(m.id, al), name = strings.clone(m.name, al), efforts = m.efforts}
	l.models = out
}

@(private = "file")
acp_parse_efforts_arr :: proc(o: json.Object, key: string) -> (efforts: Effort_Set) {
	if lv, has := o[key]; has {
		if arr, is_a := lv.(json.Array); is_a {
			for item in arr {
				if s, is_s := item.(json.String); is_s {
					if e, ok_e := effort_parse(string(s)); ok_e do efforts += {e}
				}
			}
		}
	}
	return
}

@(private = "file")
acp_write_efforts_arr :: proc(sb: ^strings.Builder, efforts: Effort_Set) {
	strings.write_byte(sb, '[')
	first := true
	for e in Effort_Level {
		if e == .Default || e not_in efforts do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, effort_wire(e))
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
acp_models_save_unlocked :: proc(l: ^Acp_Model_List) {
	l.version = ACP_MODELS_FILE_VERSION
	when !ODIN_TEST {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"version":%d`, ACP_MODELS_FILE_VERSION)
		if len(l.default_model) > 0 {
			strings.write_string(&sb, `,"default_model":`)
			json_write_str(&sb, l.default_model)
		}
		if l.default_efforts != {} {
			strings.write_string(&sb, `,"default_efforts":`)
			acp_write_efforts_arr(&sb, l.default_efforts)
		}
		strings.write_string(&sb, `,"models":[`)
		for m, i in l.models {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"id":`)
			json_write_str(&sb, m.id)
			strings.write_string(&sb, `,"name":`)
			json_write_str(&sb, m.name)
			if m.efforts != {} {
				strings.write_string(&sb, `,"efforts":`)
				acp_write_efforts_arr(&sb, m.efforts)
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
		path := acp_models_path(l.agent)
		_ = os.make_directory(fmt.tprintf("%s/agent-models", diri_ensure_data_dir()))
		tmp := fmt.tprintf("%s.%d.tmp", path, os.get_pid())
		if os.write_entire_file(tmp, strings.to_string(sb)) == nil && os.rename(tmp, path) == nil {
			if fi, err := os.stat(path, context.temp_allocator); err == nil do l.at = fi.modification_time
		}
	}
}

@(private = "file")
acp_models_load_unlocked :: proc(l: ^Acp_Model_List) {
	when !ODIN_TEST {
		if l.looked != {} && time.duration_milliseconds(time.tick_since(l.looked)) < ACP_MODELS_LOOK_MS do return
		l.looked = time.tick_now()
		path := acp_models_path(l.agent)
		fi, err := os.stat(path, context.temp_allocator)
		if err != nil || fi.modification_time == l.at do return
		l.at = fi.modification_time
		data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
		if rerr != nil do return
		val, jerr := json.parse(data, allocator = context.temp_allocator)
		root, ok := val.(json.Object)
		if jerr != .None || !ok do return
		l.version = json_obj_int(root, "version", 1)
		if dm := json_obj_str(root, "default_model", ""); len(dm) > 0 {
			l.default_model = strings.clone(dm, runtime.heap_allocator())
		}
		l.default_efforts = acp_parse_efforts_arr(root, "default_efforts")
		c: Acp_Model_Choice
		c.models = make([dynamic]Acp_Model, context.temp_allocator)
		if arr, is_a := root["models"].(json.Array); is_a {
			for v in arr do if o, is_o := v.(json.Object); is_o {
				if id := json_obj_str(o, "id", ""); len(id) > 0 {
					append(&c.models, Acp_Model{
						id      = id,
						name    = json_obj_str(o, "name", id),
						efforts = acp_parse_efforts_arr(o, "efforts"),
					})
				}
			}
		}
		acp_models_set(l, c.models[:])
	}
}

// The models `agent_id` ("opencode") offers. Empty until it has told. Any thread.
acp_models :: proc(agent_id: string) -> []Acp_Model {
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	return l.models
}

// True when `agent_id`'s cached model list is missing or predates effort metadata.
acp_models_needs_refresh :: proc(agent_id: string) -> bool {
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	return len(l.models) == 0 || l.version < ACP_MODELS_FILE_VERSION
}

acp_models_for :: proc(model_id: string) -> []Acp_Model {
	base, _ := acp_model_split(model_id)
	if !strings.has_prefix(base, ACP_MODEL_PREFIX) do return nil
	return acp_models(base[len(ACP_MODEL_PREFIX):])
}

// Reasoning effort levels offered by `model_id` ("acp:opencode/..." or bare "acp:opencode").
acp_model_efforts :: proc(model_id: string) -> Effort_Set {
	base, want := acp_model_split(model_id)
	if !strings.has_prefix(base, ACP_MODEL_PREFIX) do return {}
	agent := base[len(ACP_MODEL_PREFIX):]
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent)
	acp_models_load_unlocked(l)
	if len(want) > 0 {
		for m in l.models do if m.id == want do return m.efforts
		if hit := acp_model_match(l.models, want); len(hit) > 0 {
			for m in l.models do if m.id == hit do return m.efforts
		}
		return {}
	}
	if l.default_efforts != {} do return l.default_efforts
	if len(l.default_model) > 0 {
		for m in l.models do if m.id == l.default_model do return m.efforts
	}
	return {}
}

// Keeps what an agent reported. An empty list is no news. When `preserve_efforts` is true
// (e.g. a session's model list that omits per-model variants), earlier efforts stay.
acp_models_keep :: proc(agent_id: string, models: []Acp_Model, preserve_efforts := true) {
	if len(models) == 0 do return
	old := acp_models(agent_id)
	merged := make([]Acp_Model, len(models), context.temp_allocator)
	for m, i in models {
		mm := m
		if preserve_efforts && mm.efforts == {} {
			for o in old do if o.id == mm.id {
				mm.efforts = o.efforts
				break
			}
		}
		merged[i] = mm
	}
	same := len(old) == len(merged)
	if same do for m, i in merged do if old[i] != m do same = false
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	if same && l.version >= ACP_MODELS_FILE_VERSION do return
	acp_models_set(l, merged)
	acp_models_save_unlocked(l)
}

// Records effort levels an active session reported for `model_id` (and optionally as the agent's default).
acp_models_update_efforts :: proc(agent_id, model_id: string, efforts: Effort_Set, is_default := false) {
	if len(agent_id) == 0 || (len(model_id) == 0 && !is_default) do return
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	changed := false
	if is_default {
		if len(model_id) > 0 && l.default_model != model_id {
			l.default_model = strings.clone(model_id, runtime.heap_allocator())
			l.default_efforts = efforts
			changed = true
		} else if efforts != {} && l.default_efforts != efforts {
			l.default_efforts = efforts
			changed = true
		}
	}
	if len(model_id) > 0 && efforts != {} {
		for m, i in l.models {
			if m.id == model_id {
				if m.efforts != efforts {
					al := runtime.heap_allocator()
					out := make([]Acp_Model, len(l.models), al)
					copy(out, l.models)
					out[i].efforts = efforts
					l.models = out
					changed = true
				}
				break
			}
		}
	}
	if changed do acp_models_save_unlocked(l)
}

// `opencode models`: one ID per line. Names and efforts an earlier session gave stay.
acp_models_keep_lines :: proc(agent_id, text: string) {
	out := make([dynamic]Acp_Model, 0, 64, context.temp_allocator)
	old := acp_models(agent_id)
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		id := strings.trim_space(raw)
		if len(id) == 0 || strings.index_byte(id, '/') <= 0 || strings.contains_any(id, " \t\x1b") do continue
		m := Acp_Model{id = id, name = id}
		for o in old do if o.id == id {
			m.name = o.name
			m.efforts = o.efforts
			break
		}
		append(&out, m)
	}
	acp_models_keep(agent_id, out[:])
}

// `opencode models --verbose`: alternating `provider/model-id` header lines and JSON objects with
// `name`, `providerID` and `variants`. Falls back to `acp_models_keep_lines` on plain output.
acp_models_parse_opencode_verbose :: proc(text: string, old: []Acp_Model, allocator := context.temp_allocator) -> (out: [dynamic]Acp_Model, verbose: bool) {
	out = make([dynamic]Acp_Model, 0, 64, allocator)
	n := len(text)
	pos := 0
	for pos < n {
		// Next header line: provider/model-id
		nl := strings.index_byte(text[pos:], '\n')
		line_end := nl >= 0 ? pos + nl : n
		id := strings.trim_space(text[pos:line_end])
		pos = nl >= 0 ? line_end + 1 : n
		if len(id) == 0 || id[0] == '{' || strings.index_byte(id, '/') <= 0 || strings.contains_any(id, " \t\x1b") do continue
		// Skip whitespace before the JSON block
		jstart := pos
		for jstart < n && (text[jstart] == ' ' || text[jstart] == '\t' || text[jstart] == '\r' || text[jstart] == '\n') do jstart += 1
		if jstart >= n || text[jstart] != '{' do continue
		// Find matching closing '}' respecting JSON strings
		depth := 0
		in_str := false
		esc := false
		jend := -1
		for k in jstart ..< n {
			ch := text[k]
			if in_str {
				if esc {
					esc = false
				} else if ch == '\\' {
					esc = true
				} else if ch == '"' {
					in_str = false
				}
				continue
			}
			if ch == '"' {
				in_str = true
			} else if ch == '{' {
				depth += 1
			} else if ch == '}' {
				depth -= 1
				if depth == 0 {
					jend = k + 1
					break
				}
			}
		}
		if jend < 0 do break
		pos = jend
		verbose = true
		val, jerr := json.parse_string(text[jstart:jend], allocator = context.temp_allocator)
		obj, is_o := val.(json.Object)
		if jerr != .None || !is_o do continue
		name := json_obj_str(obj, "name", "")
		prov := json_obj_str(obj, "providerID", "")
		disp := id
		if len(name) > 0 {
			disp = len(prov) > 0 ? fmt.aprintf("%s/%s", prov, name, allocator = allocator) : strings.clone(name, allocator)
		} else {
			for o in old do if o.id == id && o.name != o.id {
				disp = o.name
				break
			}
		}
		efforts: Effort_Set
		if vv, has := obj["variants"]; has {
			if vo, is_vo := vv.(json.Object); is_vo {
				for vk in vo {
					if e, ok_e := effort_parse(vk); ok_e do efforts += {e}
				}
			}
		}
		append(&out, Acp_Model{id = strings.clone(id, allocator), name = disp, efforts = efforts})
	}
	return
}

// Reads OpenCode's configured default model (`"model": "provider/id"`) from opencode.json, if set.
opencode_config_default_model :: proc(home: string, allocator := context.temp_allocator) -> string {
	if len(home) == 0 do return ""
	cands: [2]string
	nc := 0
	if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && len(xdg) > 1 && strings.has_prefix(xdg, home) {
		cands[nc] = fmt.tprintf("%s/opencode/opencode.json", strings.trim_right(xdg, "/"))
		nc += 1
	}
	cands[nc] = fmt.tprintf("%s/.config/opencode/opencode.json", strings.trim_right(home, "/"))
	nc += 1
	for c in cands[:nc] {
		data, err := os.read_entire_file_from_path(c, context.temp_allocator)
		if err != nil || len(data) == 0 || len(data) > 2 << 20 do continue
		val, jerr := json.parse(data, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, ok := val.(json.Object)
		if !ok do continue
		if m := strings.trim_space(json_obj_str(root, "model", "")); len(m) > 0 && strings.index_byte(m, '/') > 0 {
			return strings.clone(m, allocator)
		}
	}
	return ""
}

acp_models_keep_opencode_verbose :: proc(agent_id, text: string, default_model := "") {
	old := acp_models(agent_id)
	out, verbose := acp_models_parse_opencode_verbose(text, old, context.temp_allocator)
	if !verbose || len(out) == 0 {
		acp_models_keep_lines(agent_id, text)
		return
	}
	acp_models_keep(agent_id, out[:], preserve_efforts = false)
	if len(default_model) > 0 {
		eff: Effort_Set
		for m in out do if m.id == default_model {
			eff = m.efforts
			break
		}
		acp_models_update_efforts(agent_id, default_model, eff, is_default = true)
	}
}

// `grok models`: header lines, then one `  - id` or `  * id (default)` line per available model.
// Logged out it lists only the `default` pseudo-model, which is not a real model. Returns false
// when no real model was listed so a failed or logged-out probe keeps the previous list.
acp_models_parse_grok :: proc(text: string, old: []Acp_Model, allocator := context.temp_allocator) -> (out: [dynamic]Acp_Model, ok: bool) {
	out = make([dynamic]Acp_Model, 0, 32, allocator)
	in_list := false
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if !in_list {
			if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "available models:") do in_list = true
			continue
		}
		if len(line) == 0 || (line[0] != '-' && line[0] != '*') do continue
		item := strings.trim_space(line[1:])
		if len(item) == 0 do continue
		id := item
		if i := strings.index_any(item, " \t"); i > 0 do id = item[:i]
		if id == "default" || strings.contains_any(id, "\x1b") do continue
		m := Acp_Model{id = strings.clone(id, allocator), name = strings.clone(id, allocator)}
		for o in old do if o.id == id {
			if len(o.name) > 0 do m.name = strings.clone(o.name, allocator)
			m.efforts = o.efforts
			break
		}
		append(&out, m)
	}
	return out, len(out) > 0
}

acp_models_keep_grok :: proc(agent_id, text: string) {
	old := acp_models(agent_id)
	out, ok := acp_models_parse_grok(text, old, context.temp_allocator)
	if !ok do return
	acp_models_keep(agent_id, out[:])
}

// ── Muse Code and MiniMax Code catalogs ─────────────────────────────────────

// Muse Code's cached provider catalog (`.../muse/model-catalog/*.json`): hidden rows are not
// offered, visible rows carry the model id, label and reasoning tiers the ACP session lists.
acp_models_parse_muse_catalog :: proc(text: string, allocator := context.temp_allocator) -> (out: [dynamic]Acp_Model, ok: bool) {
	out = make([dynamic]Acp_Model, 0, 16, allocator)
	val, err := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	rv, has := root["rows"]
	if !has do return
	rows, is_a := rv.(json.Array)
	if !is_a do return
	for item in rows {
		o, is_row := item.(json.Object)
		if !is_row do continue
		if strings.equal_fold(json_obj_str(o, "visibility", "visible"), "hidden") do continue
		id := json_obj_str(o, "model_id", "")
		if len(id) == 0 do continue
		dup := false
		for m in out do if m.id == id {dup = true; break}
		if dup do continue
		name := json_obj_str(o, "display_label", id)
		eff := Effort_Set{}
		if ev, has_e := o["reasoning_effort_variants"]; has_e {
			if arr, is_a := ev.(json.Array); is_a {
				for eitem in arr {
					tier := ""
					if eo, is_eo := eitem.(json.Object); is_eo {
						tier = json_obj_str(eo, "tier", "")
					} else if es, is_es := eitem.(json.String); is_es {
						tier = string(es)
					}
					if e, ok_e := effort_parse(tier); ok_e do eff += {e}
				}
			}
		}
		append(&out, Acp_Model{id = strings.clone(id, allocator), name = strings.clone(name, allocator), efforts = eff})
	}
	return out, len(out) > 0
}

@(private = "file")
MM_Model_State :: struct {
	id, name:        string,
	disabled:        bool,
	variants:        [dynamic]string,
	variant_dead:    [dynamic]bool,
	thinking_mode:   string,
	efforts:         Effort_Set,
}

@(private = "file")
yaml_indent :: proc(raw: string) -> int {
	n := 0
	for n < len(raw) && raw[n] == ' ' do n += 1
	return n
}

@(private = "file")
yaml_kv :: proc(raw: string) -> (indent: int, key, value: string, ok: bool) {
	line := strings.trim_right(raw, " \t\r")
	indent = yaml_indent(line)
	t := line[indent:]
	if len(t) == 0 || t[0] == '#' || t[0] == '-' do return 0, "", "", false
	colon := -1
	in_s, in_d := false, false
	for i in 0 ..< len(t) {
		c := t[i]
		if c == '\'' && !in_d {
			in_s = !in_s
		} else if c == '"' && !in_s {
			in_d = !in_d
		} else if c == ':' && !in_s && !in_d {
			colon = i
			break
		}
	}
	if colon <= 0 do return 0, "", "", false
	key = strings.trim_space(t[:colon])
	value = strings.trim_space(t[colon + 1:])
	if len(value) > 0 && value[0] == '#' do value = ""
	if len(value) >= 2 && ((value[0] == '"' && value[len(value) - 1] == '"') || (value[0] == '\'' && value[len(value) - 1] == '\'')) {
		value = value[1 : len(value) - 1]
	}
	return indent, key, value, true
}

@(private = "file")
yaml_scalar :: proc(raw: string) -> string {
	v := strings.trim_space(raw)
	if len(v) >= 2 && ((v[0] == '"' && v[len(v) - 1] == '"') || (v[0] == '\'' && v[len(v) - 1] == '\'')) do v = v[1 : len(v) - 1]
	return v
}

// MiniMax Code's `~/.minimax/config.yaml` models under provider.minimax.models, expanded the way
// its ACP config option names them: provider/model plus `#none-thinking` / `#thinking` when the
// model exposes both variants.
acp_models_parse_minimax_config :: proc(text: string, allocator := context.temp_allocator) -> (out: [dynamic]Acp_Model, ok: bool) {
	out = make([dynamic]Acp_Model, 0, 16, allocator)
	lines := strings.split(text, "\n", context.temp_allocator)
	provider_line := -1
	for raw, i in lines {
		if strings.trim_space(raw) != "provider:" do continue
		if yaml_indent(raw) == 0 {
			provider_line = i
			break
		}
	}
	if provider_line < 0 do return
	minimax_line := -1
	for i in provider_line + 1 ..< len(lines) {
		raw := lines[i]
		trimmed := strings.trim_space(raw)
		if len(trimmed) == 0 || trimmed[0] == '#' do continue
		ind, key, val, is_kv := yaml_kv(raw)
		if !is_kv {
			if yaml_indent(raw) <= 0 do break
			continue
		}
		if ind <= 0 do break
		if key == "minimax" && len(val) == 0 {
			minimax_line = i
			break
		}
	}
	if minimax_line < 0 do return
	minimax_indent := yaml_indent(lines[minimax_line])
	models_line := -1
	for i in minimax_line + 1 ..< len(lines) {
		raw := lines[i]
		trimmed := strings.trim_space(raw)
		if len(trimmed) == 0 || trimmed[0] == '#' do continue
		ind := yaml_indent(raw)
		if ind <= minimax_indent do break
		_, key, val, is_kv := yaml_kv(raw)
		if is_kv && key == "models" && len(val) == 0 {
			models_line = i
			break
		}
	}
	if models_line < 0 do return
	models_indent := yaml_indent(lines[models_line])
	cfgs := make([dynamic]MM_Model_State, 0, 8, context.temp_allocator)
	cur: MM_Model_State
	have_cur := false
	model_indent := -1
	prop := ""
	prop_indent := -1
	effort_indent := -1
	for i in models_line + 1 ..< len(lines) {
		raw := lines[i]
		trimmed := strings.trim_space(raw)
		if len(trimmed) == 0 || trimmed[0] == '#' do continue
		ind := yaml_indent(raw)
		if ind <= models_indent {
			if have_cur do append(&cfgs, cur)
			have_cur = false
			break
		}
		if strings.has_prefix(trimmed, "-") && effort_indent >= 0 && ind > effort_indent {
			val := yaml_scalar(strings.trim_space(trimmed[1:]))
			if e, ok_e := effort_parse(val); ok_e do cur.efforts += {e}
			continue
		}
		k_ind, key, val, is_kv := yaml_kv(raw)
		if !is_kv do continue
		if model_indent < 0 do model_indent = k_ind
		if k_ind == model_indent {
			if have_cur do append(&cfgs, cur)
			cur = MM_Model_State{
				id           = key,
				disabled     = false,
				variants     = make([dynamic]string, 0, 4, context.temp_allocator),
				variant_dead = make([dynamic]bool, 0, 4, context.temp_allocator),
			}
			have_cur = true
			prop = ""
			prop_indent = -1
			effort_indent = -1
			continue
		}
		if !have_cur do continue
		if k_ind == model_indent + 2 {
			prop = key
			prop_indent = k_ind
			effort_indent = -1
			switch key {
			case "name": cur.name = val
			case "enabled": if val == "false" do cur.disabled = true
			case "variants":
				clear(&cur.variants)
				clear(&cur.variant_dead)
			case:
			}
			continue
		}
		if k_ind <= model_indent + 2 do continue
		switch prop {
		case "variants":
			if k_ind == prop_indent + 2 && len(val) == 0 {
				append(&cur.variants, key)
				append(&cur.variant_dead, false)
			} else if len(cur.variants) > 0 && key == "disabled" && val == "true" {
				cur.variant_dead[len(cur.variants) - 1] = true
			}
		case "thinking_config":
			if k_ind == prop_indent + 2 && key == "mode" do cur.thinking_mode = val
		case "thinking":
			if key == "effortOptions" {
				effort_indent = k_ind
			}
		}
	}
	if have_cur do append(&cfgs, cur)
	for cfg in cfgs {
		if cfg.disabled || len(cfg.id) == 0 do continue
		display := len(cfg.name) > 0 ? cfg.name : cfg.id
		vs := make([dynamic]string, 0, 4, context.temp_allocator)
		for v, vi in cfg.variants {
			if vi < len(cfg.variant_dead) && cfg.variant_dead[vi] do continue
			mapped := v == "none-thinking" ? "" : v
			dup := false
			for have in vs do if have == mapped {dup = true; break}
			if !dup do append(&vs, mapped)
		}
		items := make([dynamic]string, 0, 4, context.temp_allocator)
		mode := strings.to_lower(strings.trim_space(cfg.thinking_mode), context.temp_allocator)
		switch mode {
		case "forced_on":
			for v in vs do if len(v) > 0 do append(&items, v)
			if len(items) == 0 do append(&items, "thinking")
		case "forced_off":
			for v in vs do if v != "thinking" do append(&items, v)
			if len(items) == 0 do append(&items, "")
		case "hidden":
			for v in vs do if len(v) > 0 && v != "thinking" do append(&items, v)
			if len(items) == 0 do append(&items, "")
		case:
			if len(vs) > 0 do append(&items, ..vs[:])
		}
		many := len(items) > 1
		if len(items) == 0 do append(&items, "")
		for v in items {
			id := fmt.aprintf("minimax/%s", cfg.id, allocator = allocator)
			name := strings.clone(display, allocator)
			if many {
				suffix := len(v) > 0 ? v : "none-thinking"
				id = fmt.aprintf("minimax/%s#%s", cfg.id, suffix, allocator = allocator)
				if len(v) > 0 do name = fmt.aprintf("%s · %s", display, v, allocator = allocator)
			}
			dup := false
			for m in out do if m.id == id {dup = true; break}
			if dup do continue
			append(&out, Acp_Model{id = id, name = name, efforts = cfg.efforts})
		}
	}
	return out, len(out) > 0
}

// A session's model list normally wins, but a probe-owned agent that already has a richer list
// (for example `grok models` before a loaded session narrows to one variant) keeps it.
acp_models_should_keep_session :: proc(agent_id: string, old_n, new_n: int) -> bool {
	if new_n == 0 do return false
	if old_n > new_n && (agent_id == "grok-build" || agent_id == "muse" || agent_id == "minimax") do return false
	return true
}

// ── Names ────────────────────────────────────────────────────────────────────

@(private = "file")
acp_all_digits :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) do if s[i] < '0' || s[i] > '9' do return false
	return true
}

@(private = "file")
acp_all_upper_letters :: proc(s: string) -> bool {
	if len(s) < 2 do return false
	for i in 0 ..< len(s) do if s[i] < 'A' || s[i] > 'Z' do return false
	return true
}

@(private = "file")
acp_display_brand :: proc(low: string) -> (out: string, ok: bool) {
	switch low {
	case "gpt":      return "GPT", true
	case "glm":      return "GLM", true
	case "deepseek": return "DeepSeek", true
	case "minimax":  return "MiniMax", true
	case "openai":   return "OpenAI", true
	case "opencode": return "OpenCode", true
	case "ai":       return "AI", true
	case "api":      return "API", true
	case "ui":       return "UI", true
	case "cli":      return "CLI", true
	case "xl":       return "XL", true
	case "llm":      return "LLM", true
	case "swe":      return "SWE", true
	}
	return "", false
}

@(private = "file")
acp_cap_segment :: proc(seg: string, allocator := context.temp_allocator) -> string {
	if len(seg) == 0 do return ""
	low := strings.to_lower(seg, context.temp_allocator)
	if brand, ok := acp_display_brand(low); ok do return brand
	has_upper := false
	for i in 0 ..< len(seg) do if seg[i] >= 'A' && seg[i] <= 'Z' {has_upper = true; break}
	if has_upper do return strings.clone(seg, allocator)
	sb := strings.builder_make(allocator)
	c := seg[0]
	if c >= 'a' && c <= 'z' do c -= 'a' - 'A'
	strings.write_byte(&sb, c)
	if len(seg) > 1 do strings.write_string(&sb, seg[1:])
	return strings.to_string(sb)
}

@(private = "file")
acp_display_token :: proc(tok: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(tok, '.') < 0 do return acp_cap_segment(tok, allocator)
	sb := strings.builder_make(allocator)
	start := 0
	for i in 0 ..= len(tok) {
		if i < len(tok) && tok[i] != '.' do continue
		if i > start {
			if start > 0 do strings.write_byte(&sb, '.')
			strings.write_string(&sb, acp_cap_segment(tok[start:i], allocator))
		}
		start = i + 1
	}
	return strings.to_string(sb)
}

// Raw slugs from an agent's own list read as names: "grok-4.7" -> "Grok 4.7",
// "claude-opus-5-5" -> "Claude Opus 5.5", "M3.1-Flash" -> "M3.1 Flash". Names that are
// already written with spaces are left alone.
acp_model_display_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	t := strings.trim_space(raw)
	if len(t) == 0 do return ""
	if i := strings.index(t, "·"); i > 0 {
		pre := strings.trim_space(t[:i])
		post := strings.trim_space(t[i + len("·"):])
		if len(post) > 0 do post = acp_model_display_name(post, allocator)
		if len(pre) > 0 do pre = acp_model_display_name(pre, allocator)
		return fmt.aprintf("%s · %s", pre, post, allocator = allocator)
	}
	if strings.contains_any(t, " \t") do return strings.clone(t, allocator)
	sb := strings.builder_make(allocator)
	first := true
	prev_digits := false
	prev_acronym := false
	start := 0
	for i in 0 ..= len(t) {
		if i < len(t) && t[i] != '-' && t[i] != '_' do continue
		tok := t[start:i]
		if len(tok) > 0 {
			digits := acp_all_digits(tok) && len(tok) <= 2
			starts_digit := tok[0] >= '0' && tok[0] <= '9'
			if !first {
				if prev_acronym && starts_digit {
					strings.write_byte(&sb, '-') // GPT-5.4, GLM-5.3 stay as their labels write them
				} else if prev_digits && digits {
					strings.write_byte(&sb, '.')
				} else {
					strings.write_byte(&sb, ' ')
				}
			}
			strings.write_string(&sb, acp_display_token(tok, allocator))
			first = false
			prev_digits = digits
			prev_acronym = acp_all_upper_letters(tok)
		}
		start = i + 1
	}
	if first do return strings.clone(t, allocator)
	return strings.to_string(sb)
}

// "OpenCode/Big Pickle" -> "Big Pickle", and who serves it: "OpenCode".
acp_model_name :: proc(m: Acp_Model) -> (name, from: string) {
	if i := strings.last_index_byte(m.name, '/'); i > 0 && i + 1 < len(m.name) {
		return acp_model_display_name(m.name[i + 1:]), strings.trim_space(m.name[:i])
	}
	return acp_model_display_name(m.name), ""
}

// The short name of the model in `model_id`, or "" when it names none.
acp_model_label :: proc(model_id: string) -> string {
	_, want := acp_model_split(model_id)
	if len(want) == 0 do return ""
	for m in acp_models_for(model_id) do if m.id == want {
		name, _ := acp_model_name(m)
		return name
	}
	if i := strings.last_index_byte(want, '/'); i > 0 && i + 1 < len(want) do return strings.trim_space(want[i + 1:])
	return strings.trim_space(want)
}

// Every reasoning level any of an agent's models reports.
acp_agent_supported_efforts :: proc(agent_id: string) -> Effort_Set {
	out: Effort_Set
	id := strings.has_prefix(agent_id, ACP_MODEL_PREFIX) ? agent_id : fmt.tprintf("%s%s", ACP_MODEL_PREFIX, agent_id)
	for m in acp_models_for(id) do out |= m.efforts
	out |= acp_model_efforts(id)
	return out
}

// The listed model `want` means: its ID, or its last part when only one model has it ("big-pickle"
// for "opencode/big-pickle"). "" when none does.
acp_model_match :: proc(models: []Acp_Model, want: string) -> string {
	for m in models do if strings.equal_fold(m.id, want) do return m.id
	hit := ""
	for m in models {
		name := len(m.name) > 0 ? m.name : m.id
		if i := strings.last_index_byte(name, '/'); i > 0 && i + 1 < len(name) do name = name[i + 1:]
		if !strings.equal_fold(strings.trim_space(name), want) do continue
		if len(hit) > 0 do return ""
		hit = m.id
	}
	return hit
}

// Reads a model the way people and other agents write it: "opencode/big-pickle",
// "opencode-go/some-model", "devin/swe-2-flash", "acp:cursor/gpt-6", "google/gemini-4-hydrogen".
// `id` is the model ID to run. known=false: the words aren't of this form.
acp_model_resolve :: proc(query: string, allocator := context.temp_allocator) -> (id: string, known: bool) {
	q := strings.trim_space(query)
	slash := strings.index_byte(q, '/')
	if slash <= 0 || slash + 1 >= len(q) || strings.contains_any(q, " \n\t") do return "", false
	if strings.has_prefix(q, ACP_MODEL_PREFIX) {
		_, ok := acp_manifest_for_model(q)
		return ok ? strings.clone(q, allocator) : "", ok
	}
	// A model some agent lists, under exactly that name.
	for &m in acp_agents() {
		for l in acp_models(m.id) do if strings.equal_fold(l.id, q) do return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, l.id, allocator = allocator), true
	}
	head, tail := q[:slash], q[slash + 1:]
	for &m in acp_agents() {
		if !strings.equal_fold(head, m.id) && !strings.equal_fold(head, m.name) && !strings.equal_fold(head, m.bins[0]) do continue
		if hit := acp_model_match(acp_models(m.id), tail); len(hit) > 0 do return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, hit, allocator = allocator), true
		// OpenCode names every model provider/model, and is a provider itself.
		if m.id == "opencode" && strings.index_byte(tail, '/') < 0 do return fmt.aprintf("%sopencode/%s", ACP_MODEL_PREFIX, q, allocator = allocator), true
		return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, tail, allocator = allocator), true
	}
	// OpenCode's own services ("opencode-go/…") that this Mac hasn't listed.
	if strings.has_prefix(strings.to_lower(head, context.temp_allocator), "opencode") do return fmt.aprintf("%sopencode/%s", ACP_MODEL_PREFIX, q, allocator = allocator), true
	// The maker's name in front of a model Diri knows by itself.
	prov: Agent_Provider
	switch strings.to_lower(head, context.temp_allocator) {
	case "google", "gemini", "antigravity", "agy": prov = .Antigravity
	case "anthropic", "claude":                    prov = .Claude
	case "openai", "codex":                        prov = .Codex
	case "xai", "grok", "grok-build", "cursor":    prov = .Grok
	case: return "", false
	}
	for s in model_catalog_slice() {
		if s.provider != prov do continue
		if strings.equal_fold(s.id, tail) || strings.equal_fold(s.label, tail) || strings.equal_fold(s.short, tail) do return strings.clone(s.id, allocator), true
	}
	for s in model_catalog_slice() { // agy lists each reasoning level: "gemini-4-hydrogen-high"
		if s.provider == prov && strings.has_prefix(strings.to_lower(s.id, context.temp_allocator), strings.to_lower(tail, context.temp_allocator)) do return strings.clone(s.id, allocator), true
	}
	return "", false
}

// "opencode, cursor": the installed ones, for an agent that named one Diri doesn't know.
acp_installed_names :: proc() -> string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	dirs := acp_search_dirs()
	for &m in acp_agents() do if len(acp_find_agent_bin(&m, dirs)) > 0 do append(&out, m.id)
	return len(out) > 0 ? strings.join(out[:], ", ", context.temp_allocator) : "none installed"
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_acp_model_choice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	get :: proc(s: string) -> Acp_Model_Choice {
		v, _ := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
		return acp_model_choice(v.(json.Object))
	}
	// OpenCode 1.19.5.
	a := get(`{"sessionId":"s","configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"build"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"opencode/big-pickle","options":[{"value":"opencode/big-pickle","name":"OpenCode/Big Pickle"},{"value":"x/y","name":"X/Y"}]}]}`)
	testing.expect(t, a.way == .Config && a.option == "model" && a.current == "opencode/big-pickle" && len(a.models) == 2)
	name, from := acp_model_name(a.models[0])
	testing.expect(t, name == "Big Pickle" && from == "OpenCode")
	g := get(`{"configOptions":[{"id":"m","category":"model","options":[{"group":"a","name":"A","options":[{"value":"1","name":"One"}]},{"group":"b","name":"B","options":[{"value":"2","name":"Two"}]}]}]}`)
	testing.expect(t, g.option == "m" && len(g.models) == 2 && g.models[1].id == "2")
	b := get(`{"models":{"currentModelId":"a","availableModels":[{"modelId":"a","name":"A"},{"modelId":"b"}]}}`)
	testing.expect(t, b.way == .Set && len(b.models) == 2 && b.models[1].name == "b")
	testing.expect_value(t, get(`{"sessionId":"s"}`).way, Acp_Model_Way.None)
}

@(test)
test_acp_model_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base, sub := acp_model_split("acp:opencode/opencode/big-pickle")
	testing.expect(t, base == "acp:opencode" && sub == "opencode/big-pickle")
	base, sub = acp_model_split("acp:cursor")
	testing.expect(t, base == "acp:cursor" && sub == "")
	// Kilo: no other test gives it a list.
	acp_models_keep_lines("kilo", "kilo/fast-one\n\x1b[2mnoise\x1b[0m\nkilo/Slow-One\n")
	testing.expect_value(t, len(acp_models("kilo")), 2)
	R :: proc(t: ^testing.T, q, want: string, loc := #caller_location) {
		id, _ := acp_model_resolve(q)
		testing.expect_value(t, id, want, loc)
	}
	R(t, "kilo/slow-one", "acp:kilo/kilo/Slow-One")
	R(t, "devin/swe-2-flash", "acp:devin/swe-2-flash")
	R(t, "opencode-go/beam-contributor", "acp:opencode/opencode-go/beam-contributor")
	R(t, "acp:cursor/gpt-6", "acp:cursor/gpt-6")
	R(t, "opencode/no-list-yet", "acp:opencode/opencode/no-list-yet")
	R(t, "acp:nobody/x", "")
	testing.expect_value(t, acp_model_match({{id = "a/x"}, {id = "b/x"}, {id = "b/y"}}, "x"), "") // which one?
	testing.expect_value(t, acp_model_match({{id = "a/x"}, {id = "b/y"}}, "Y"), "b/y")
	R(t, "src/main.odin", "")
	R(t, "opus", "")
	testing.expect_value(t, acp_model_label("acp:opencode/opencode-go/beam-contributor"), "beam-contributor")
	spec := model_spec_by_id("acp:opencode/opencode-go/beam-contributor")
	testing.expect(t, spec.provider == .Acp && spec.id == "acp:opencode/opencode-go/beam-contributor" && spec.logo_id == .OpenCode)
}

@(test)
test_acp_models_grok_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	head :: "You are logged in with cursor.com.\n\nDefault model: grok-4.7\n\nAvailable models:\n"
	text := head +
		"  - default\n" +
		"  * grok-4.7 (default)\n" +
		"  - grok-4.6\n" +
		"  - claude-opus-5-5\n" +
		"  - claude-opus-5\n" +
		"\n"
	out, ok := acp_models_parse_grok(text, nil, context.temp_allocator)
	testing.expect(t, ok && len(out) == 4)
	testing.expect(t, out[0].id == "grok-4.7" && out[1].id == "grok-4.6" && out[3].id == "claude-opus-5", "real model ids, default pseudo-model skipped")
	// Logged out: only `default`, so no real list and an earlier one stays.
	out2, ok2 := acp_models_parse_grok("You are not authenticated.\n\nDefault model: default\n\nAvailable models:\n  * default (default)\n", nil, context.temp_allocator)
	testing.expect(t, !ok2 && len(out2) == 0)
	acp_models_keep_grok("grok-vtest", text)
	testing.expect_value(t, len(acp_models("grok-vtest")), 4)
	acp_models_keep_grok("grok-vtest", "You are not authenticated.\n\nAvailable models:\n  * default (default)\n")
	testing.expect_value(t, len(acp_models("grok-vtest")), 4)
}


@(test)
test_acp_models_muse_catalog_and_minimax_config :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	muse := `{"schema_version":3,"provider_id":"meta","profile_id":"tbh","rows":[
		{"model_id":"assetgen-nano-1.0","display_label":"AssetGen Nano","visibility":"hidden"},
		{"model_id":"muse-wonder-1.0","display_label":"Muse Wonder 1.0","visibility":"visible","reasoning_effort_variants":[{"tier":"low"},{"tier":"high"}]},
		{"model_id":"muse-ember-1.1","display_label":"Muse Ember 1.1","visibility":"visible","reasoning_effort_variants":[{"tier":"medium"}]}
	]}`
	mm, mok := acp_models_parse_muse_catalog(muse, context.temp_allocator)
	testing.expect(t, mok && len(mm) == 2 && mm[0].id == "muse-wonder-1.0" && mm[0].name == "Muse Wonder 1.0" && mm[0].efforts == {.Low, .High} && mm[1].id == "muse-ember-1.1", "muse catalog")

	cfg := `logLevel: info
provider:
  minimax:
    name: MiniMax
    models:
      MiniMax-M3:
        name: M3
        variants:
          none-thinking:
            thinking:
              type: disabled
          thinking:
            thinking:
              type: adaptive
        thinking_config:
          mode: switchable
      MiniMax-M3.1-Flash:
        name: M3.1-Flash
        variants:
          none-thinking: {}
          thinking: {}
        thinking:
          effortOptions:
            - low
            - high
        thinking_config:
          mode: forced_on
      Disabled-Model:
        name: Off
        enabled: false
      MiniMax-M4:
        name: M4
    custom_provider:
      other:
        models:
          Wrong:
            name: Nope
`
	out, ok := acp_models_parse_minimax_config(cfg, context.temp_allocator)
	testing.expect(t, ok && len(out) == 4, "minimax models")
	ids := make([dynamic]string, 0, 8, context.temp_allocator)
	for m in out do append(&ids, m.id)
	testing.expect(t, slice.contains(ids[:], "minimax/MiniMax-M3#none-thinking") && slice.contains(ids[:], "minimax/MiniMax-M3#thinking"), "switchable variants")
	testing.expect(t, slice.contains(ids[:], "minimax/MiniMax-M3.1-Flash") && slice.contains(ids[:], "minimax/MiniMax-M4"), "plain models")
	testing.expect(t, !slice.contains(ids[:], "minimax/Disabled-Model") && !slice.contains(ids[:], "minimax/Wrong"), "disabled and other blocks skipped")
	for m in out {
		if m.id == "minimax/MiniMax-M3.1-Flash" do testing.expect(t, m.efforts == {.Low, .High} && m.name == "M3.1-Flash", "efforts and name")
		if m.id == "minimax/MiniMax-M3#thinking" do testing.expect_value(t, m.name, "M3 · thinking")
	}
	testing.expect(t, !acp_models_should_keep_session("grok-build", 30, 1), "rich grok list kept over one-variant session")
	testing.expect(t, acp_models_should_keep_session("grok-build", 30, 31), "newer session list kept")
	testing.expect(t, acp_models_should_keep_session("opencode", 2, 1), "other agents use session list")
}

@(test)
test_acp_model_display_names_and_agent_efforts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	D :: proc(t: ^testing.T, raw, want: string, loc := #caller_location) {
		got := acp_model_display_name(raw)
		testing.expect_value(t, got, want, loc)
	}
	D(t, "grok-4.7", "Grok 4.7")
	D(t, "grok-4.6", "Grok 4.6")
	D(t, "claude-opus-5-5", "Claude Opus 5.5")
	D(t, "muse-wonder-1.0", "Muse Wonder 1.0")
	D(t, "M3.1-Flash", "M3.1 Flash")
	D(t, "DeepSeek-Flash-1214", "DeepSeek Flash 1214")
	D(t, "M3 · thinking", "M3 · Thinking")
	D(t, "GPT-5.4", "GPT-5.4")
	D(t, "Big Pickle", "Big Pickle")
	name, from := acp_model_name({id = "x", name = "grok-4.7"})
	testing.expect(t, name == "Grok 4.7" && from == "")
	name2, from2 := acp_model_name({id = "x", name = "OpenCode/Big Pickle"})
	testing.expect(t, name2 == "Big Pickle" && from2 == "OpenCode")

	acp_models_keep("display-effort-test", {
		{id = "a-low", name = "a-low", efforts = {.Low}},
		{id = "b-high", name = "b-high", efforts = {.High, .Max}},
	})
	sup := acp_agent_supported_efforts("acp:display-effort-test")
	testing.expect(t, sup == Effort_Set{.Low, .High, .Max})
}
