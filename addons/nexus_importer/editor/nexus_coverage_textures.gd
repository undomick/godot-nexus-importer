class_name NexusCoverageTextures
extends RefCounted

## Turns on mipmap alpha test coverage, once per texture, for the coverage textures in material_index.json.

const STATE_FILE_NAME := "texture_import_state.json"
const PARAM_PRESERVE_COVERAGE := "mipmaps/preserve_alpha_test_coverage"
const PARAM_THRESHOLD := "mipmaps/alpha_test_threshold"


static func engine_has_coverage_option() -> bool:
	return Engine.get_version_info().hex >= 0x040800


static func state_path_for(material_index_path: String) -> String:
	return material_index_path.get_base_dir().path_join(STATE_FILE_NAME)


## Returns the textures whose sidecar was changed; they need a reimport. Never call it while an
## import is running: the sidecars it writes belong to the editor until the import ends.
static func configure_new_textures(
	material_index_path: String = NexusPaths.material_index_path()
) -> Array[String]:
	var changed: Array[String] = []
	if not engine_has_coverage_option():
		return changed
	var mat_index := NexusUtils.load_index_json(material_index_path, "material_index.json", false)
	var thresholds := coverage_thresholds(mat_index)
	if thresholds.is_empty():
		return changed
	var state_path := state_path_for(material_index_path)
	var configured := _load_configured(state_path)
	for texture_path in thresholds.keys():
		if configured.has(texture_path):
			continue
		if not _write_sidecar_params(texture_path, thresholds[texture_path]):
			continue
		configured[texture_path] = true
		changed.append(texture_path)
	if not changed.is_empty():
		_save_configured(state_path, configured)
	return changed


## Texture path -> alpha test threshold. A texture shared by materials with different thresholds
## gets the smallest one.
static func coverage_thresholds(mat_index: Dictionary) -> Dictionary:
	var thresholds: Dictionary = {}
	var users: Dictionary = {}
	for mat_id in mat_index.keys():
		var entry = mat_index[mat_id]
		if not entry is Dictionary:
			continue
		var textures = entry.get("coverage_textures", [])
		var raw_threshold = entry.get("coverage_threshold", null)
		if not textures is Array or not (raw_threshold is float or raw_threshold is int):
			continue
		var threshold := float(raw_threshold)
		for raw_path in textures:
			if not raw_path is String:
				continue
			var texture_path := NexusUtils.validate_index_path(raw_path)
			if texture_path.is_empty():
				continue
			thresholds[texture_path] = minf(thresholds.get(texture_path, threshold), threshold)
			if not users.has(texture_path):
				users[texture_path] = {}
			users[texture_path][str(entry.get("name", mat_id))] = threshold
	for texture_path in users.keys():
		_warn_if_thresholds_differ(texture_path, users[texture_path], thresholds[texture_path])
	return thresholds


static func _warn_if_thresholds_differ(texture_path: String, by_material: Dictionary, used: float) -> void:
	var distinct: Dictionary = {}
	for value in by_material.values():
		distinct[value] = true
	if distinct.size() < 2:
		return
	push_warning(
		"Nexus: Materials %s use '%s' with different alpha scissor thresholds; its alpha test coverage uses %s."
		% [", ".join(PackedStringArray(by_material.keys())), texture_path, used]
	)


static func _write_sidecar_params(texture_path: String, threshold: float) -> bool:
	var import_path := texture_path + ".import"
	var loaded := NexusUtils.load_text_config(import_path)
	if not loaded.ok:
		return false
	var config: ConfigFile = loaded.config
	if str(config.get_value("remap", "importer", "")) != "texture":
		return false
	config.set_value("params", PARAM_PRESERVE_COVERAGE, true)
	config.set_value("params", PARAM_THRESHOLD, threshold)
	var err := config.save(import_path)
	if err != OK:
		push_error("Nexus: Could not save '%s': %s" % [import_path, error_string(err)])
		return false
	return true


static func _load_configured(state_path: String) -> Dictionary:
	var configured: Dictionary = {}
	if not FileAccess.file_exists(state_path):
		return configured
	var data = JSON.parse_string(FileAccess.get_file_as_string(state_path))
	if not data is Array:
		return configured
	for path in data:
		if path is String:
			configured[path] = true
	return configured


static func _save_configured(state_path: String, configured: Dictionary) -> void:
	var paths := PackedStringArray(configured.keys())
	paths.sort()
	var file := FileAccess.open(state_path, FileAccess.WRITE)
	if file == null:
		push_error("Nexus: Could not write '%s'." % state_path)
		return
	file.store_string(JSON.stringify(paths, "\t"))
	file.close()
