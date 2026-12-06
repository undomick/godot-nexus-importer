class_name NexusImportConfig
extends RefCounted

## Import sidecar params the Nexus importer needs and the drift checks against them.


static func nexus_import_config_needs_fix(gltf_path: String) -> bool:
	var meta := NexusUtils.get_nexus_metadata(gltf_path)
	if meta.is_empty():
		return false
	var import_path := gltf_path + ".import"
	if not FileAccess.file_exists(import_path):
		return true
	var loaded := NexusUtils.load_text_config(import_path)
	if not loaded.ok:
		return true
	return import_config_has_drift(gltf_path, loaded.config, meta)


static func import_config_has_drift(
	gltf_path: String, import_config: ConfigFile, meta: Dictionary
) -> bool:
	return _sync_import_config_params(gltf_path, import_config, meta, false)


static func apply_desired_import_config_params(
	gltf_path: String, import_config: ConfigFile, meta: Dictionary
) -> bool:
	return _sync_import_config_params(gltf_path, import_config, meta, true)


static func _sync_import_config_params(
	gltf_path: String, import_config: ConfigFile, meta: Dictionary, do_write: bool
) -> bool:
	var drifted := false
	if import_config.get_value("params", "import_script/path", "") != NexusPaths.IMPORT_POST_PROCESSOR:
		drifted = true
		if do_write:
			import_config.set_value("params", "import_script/path", NexusPaths.IMPORT_POST_PROCESSOR)
	# With suffix hints on, Godot renames Walk_Loop to Walk and rebuilds or drops nodes named
	# *_col, *_rigid, *-noimp before the processors can match them to the export metadata.
	if import_config.get_value("params", "nodes/use_name_suffixes", true):
		drifted = true
		if do_write:
			import_config.set_value("params", "nodes/use_name_suffixes", false)
	if meta.has("root_type"):
		var desired_root := NexusSceneUtils.nexus_root_type_to_class_name(str(meta.get("root_type", "")))
		if import_config.get_value("params", "nodes/root_type", "") != desired_root:
			drifted = true
			if do_write:
				import_config.set_value("params", "nodes/root_type", desired_root)
	if gltf_has_custom_lods(gltf_path):
		if import_config.get_value("params", "meshes/generate_lods", true):
			drifted = true
			if do_write:
				import_config.set_value("params", "meshes/generate_lods", false)
	var light_mode = meta.get("nexus_light_bake_mode", -1)
	if light_mode != -1:
		var desired_light := 2 if light_mode == 1 else 0
		# Missing counts as drift: Godot fills in Static (1), not Disabled.
		if import_config.get_value("params", "meshes/light_baking", -1) != desired_light:
			drifted = true
			if do_write:
				import_config.set_value("params", "meshes/light_baking", desired_light)
	if gltf_has_tangent_attributes(gltf_path):
		if import_config.get_value("params", "meshes/ensure_tangents", true):
			drifted = true
			if do_write:
				import_config.set_value("params", "meshes/ensure_tangents", false)
	if _sync_fresh_import_gltf_options(import_config, do_write):
		drifted = true
	return drifted


## Godot 4.5 and 4.7 fill a glTF option missing from an existing sidecar with a legacy value instead
## of the default, so a sidecar Godot has not imported with gets the defaults of a fresh import.
static func _sync_fresh_import_gltf_options(import_config: ConfigFile, do_write: bool) -> bool:
	if godot_imported_with(import_config):
		return false
	var drifted := false
	var options := _fresh_import_gltf_options()
	for key in options:
		if import_config.has_section_key("params", key):
			continue
		drifted = true
		if do_write:
			import_config.set_value("params", key, options[key])
	return drifted


static func godot_imported_with(import_config: ConfigFile) -> bool:
	return import_config.has_section_key("remap", "importer")


## Only options this Godot version knows: it drops unknown keys, which would read as drift forever.
static func _fresh_import_gltf_options() -> Dictionary:
	var options := {"gltf/naming_version": 2}
	var info := Engine.get_version_info()
	if info.major > 4 or info.minor >= 7:
		options["gltf/texture_map_mode"] = 1
	return options


static func gltf_has_custom_lods(gltf_path: String) -> bool:
	if gltf_path.is_empty() or not FileAccess.file_exists(gltf_path):
		return false
	var json_text := NexusUtils.get_gltf_json_text(gltf_path)
	return not json_text.is_empty() and "nexus_is_lod" in json_text


static func gltf_has_tangent_attributes(gltf_path: String) -> bool:
	if gltf_path.is_empty() or not FileAccess.file_exists(gltf_path):
		return false
	var json_text := NexusUtils.get_gltf_json_text(gltf_path)
	return not json_text.is_empty() and "\"TANGENT\"" in json_text
