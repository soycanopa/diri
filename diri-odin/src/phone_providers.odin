package diri

import "core:fmt"
import "core:strings"

// Settings › Providers on the phone: which agents are enabled on this Mac and
// which of their models are shown in the model picker. The Mac's agent-defaults
// file stays the source of truth, so the same switches govern both apps.

@(private = "file")
Provider_Text :: struct {
	sb: strings.Builder, // heap
}

@(private = "file")
provider_write_model :: proc(sb: ^strings.Builder, id, label: string, enabled: bool, first: ^bool) {
	if !first^ do strings.write_byte(sb, ',')
	first^ = false
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, id)
	strings.write_string(sb, `,"label":`)
	phone_json_str(sb, label)
	fmt.sbprintf(sb, `,"enabled":%v}`, enabled)
}

@(private = "file")
provider_begin :: proc(sb: ^strings.Builder, id, name, detail: string, enabled, installed: bool, first: ^bool) {
	if !first^ do strings.write_byte(sb, ',')
	first^ = false
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, id)
	strings.write_string(sb, `,"name":`)
	phone_json_str(sb, name)
	strings.write_string(sb, `,"detail":`)
	phone_json_str(sb, detail)
	fmt.sbprintf(sb, `,"enabled":%v,"installed":%v,"models":[`, enabled, installed)
}

@(private = "file")
builtin_provider_id :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex: return "codex"
	case .Antigravity: return "antigravity"
	case .Acp: return "acp"
	}
	return ""
}

@(private = "file")
builtin_account_key :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex: return "codex"
	case .Antigravity: return "gemini"
	case .Acp: return ""
	}
	return ""
}

@(private = "file")
acp_account_key :: proc(agent_id: string) -> string {
	switch agent_id {
	case "grok-build": return "grok"
	case "opencode": return "opencode"
	case "muse": return "muse"
	case "minimax": return "minimax"
	case "claude-acp": return "claude"
	case "codex-acp": return "codex"
	}
	return ""
}

@(private = "file")
provider_account_detail :: proc(account_key: string, installed: bool) -> string {
	if !installed do return "Not installed"
	if len(account_key) > 0 {
		if p, ok := account_provider_from(account_key); ok {
			if id := g_accounts.active[p]; len(id) > 0 {
				if a := accounts_find(&g_accounts, id); a != nil {
					if len(a.name) > 0 do return a.name
					if len(a.plan) > 0 do return a.plan
				}
			}
		}
	}
	return "No account"
}

phone_providers :: proc(res: ^Phone_Response) {
	q: Provider_Text
	q.sb = strings.builder_make()
	defer strings.builder_destroy(&q.sb)
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Provider_Text) {
		agent_defaults_reload()
		strings.write_string(&q.sb, `{"providers":[`)
		first := true
		// Only providers that are installed and active on this Mac: the Mac Settings ›
		// Providers list (and not every ACP manifest from the registry).
		for p in ([3]Agent_Provider{.Claude, .Codex, .Antigravity}) {
			installed := model_provider_status(p) != .Unavailable
			has := false
			if installed {
				for &m in model_catalog_slice() do if m.provider == p { has = true; break }
			}
			if !has do continue
			id := builtin_provider_id(p)
			detail := provider_account_detail(builtin_account_key(p), true)
			provider_begin(&q.sb, id, agent_provider_label(p), detail, agent_defaults_enabled(p), true, &first)
			first_model := true
			for &m in model_catalog_slice() {
				if m.provider != p do continue
				provider_write_model(&q.sb, m.id, m.label, agent_defaults_model_enabled(m.id), &first_model)
			}
			strings.write_string(&q.sb, `]}`)
		}
		// Installed ACP agents in the live model catalog, one row per agent. The catalog is
		// detected from the executables on disk, so unsupported/not-installed agents never
		// reach the phone.
		acp_live := model_provider_status(.Acp) != .Unavailable
		seen: [dynamic]string
		defer delete(seen)
		for &m in model_catalog_slice() {
			if m.provider != .Acp || !acp_live do continue
			id, _ := acp_model_split(m.id)
			if len(id) <= len(ACP_MODEL_PREFIX) do continue
			dup := false
			for s in seen do if s == id { dup = true; break }
			if dup do continue
			append(&seen, id)
			agent_key := strings.trim_prefix(id, ACP_MODEL_PREFIX)
			manifest, found := acp_manifest_by_id(agent_key)
			if !found do continue
			detail := provider_account_detail(acp_account_key(manifest.id), true)
			provider_begin(&q.sb, id, manifest.name, detail, agent_defaults_acp_enabled(id), true, &first)
			first_model := true
			for s in acp_models_for(id) {
				name, _ := acp_model_name(s)
				if len(name) == 0 do name = s.id
				sub_id := fmt.tprintf("%s/%s", id, s.id)
				provider_write_model(&q.sb, sub_id, name, agent_defaults_model_enabled(sub_id), &first_model)
			}
			strings.write_string(&q.sb, `]}`)
		}
		strings.write_string(&q.sb, `]}`)
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	phone_ok(res, strings.to_string(q.sb))
}

phone_provider_set :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	id := strings.trim_space(json_obj_str(o, "id", ""))
	on := json_obj_bool(o, "enabled", true)
	if len(id) > 0 && strings.has_prefix(id, ACP_MODEL_PREFIX) {
		if _, known := acp_manifest_for_model(id); !known {
			phone_error(res, 400, "unknown provider")
			return
		}
		agent_defaults_set_acp_enabled(id, on)
		phone_ok(res)
		return
	}
	p: Agent_Provider
	known := true
	switch id {
	case "claude": p = .Claude
	case "codex": p = .Codex
	case "antigravity", "gemini": p = .Antigravity
	case: known = false
	}
	if !known {
		phone_error(res, 400, "unknown provider")
		return
	}
	agent_defaults_set_enabled(p, on)
	phone_ok(res)
}

phone_provider_model_set :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	id := strings.trim_space(json_obj_str(o, "id", ""))
	if len(id) == 0 {
		phone_error(res, 400, "missing model id")
		return
	}
	agent_defaults_set_model_enabled(id, json_obj_bool(o, "enabled", true))
	phone_ok(res)
}
