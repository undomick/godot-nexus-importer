class_name NexusFirstImport
extends RefCounted

## Holding glTFs back from their first import until their material textures are imported.

# Must match FIRST_IMPORT_PENDING_KEY in nexus_b2g/godot_scene_import.py.
const FIRST_IMPORT_PENDING_KEY := "nexus_first_import_pending"
const TEXTURE_EXTENSIONS := ["png", "jpg", "jpeg", "webp"]


## True while the exporter's "keep" sidecar holds the glTF back from Godot's own first import.
static func waits_for_first_import(gltf_path: String) -> bool:
	var loaded := NexusUtils.load_text_config(gltf_path + ".import")
	return loaded.ok and _holds_first_import(loaded.config)


## Switches held-back sidecars to the scene importer, so the next import of these files is a real one.
static func release_first_imports(paths: Array) -> Array[String]:
	var released: Array[String] = []
	for path in paths:
		if not path is String or not NexusUtils.is_gltf_container_path(path):
			continue
		var import_path: String = path + ".import"
		var loaded := NexusUtils.load_text_config(import_path)
		if not loaded.ok or not _holds_first_import(loaded.config):
			continue
		var config: ConfigFile = loaded.config
		config.erase_section_key("remap", FIRST_IMPORT_PENDING_KEY)
		config.set_value("remap", "importer", "scene")
		config.set_value("remap", "importer_version", 1)
		config.set_value("remap", "type", "PackedScene")
		if config.save(import_path) != OK:
			push_error("Nexus: Could not switch '%s' to the scene importer." % import_path)
			continue
		released.append(path)
	return released


## True until the editor has written the imported file of a texture it is going to import.
static func texture_import_pending(texture_path: String) -> bool:
	var loaded := NexusUtils.load_text_config(texture_path + ".import")
	if not loaded.ok:
		return true
	var config: ConfigFile = loaded.config
	if config.get_value("remap", "valid", true) == false:
		return false
	if config.get_value("remap", "importer", "") in ["keep", "skip"]:
		return false
	var dest_files: Array = config.get_value("deps", "dest_files", [])
	if dest_files.is_empty():
		return true
	for dest in dest_files:
		if not FileAccess.file_exists(str(dest)):
			return true
	return false


## Texture files the materials in material_index.json load, next passes included.
static func exported_material_texture_paths() -> Array[String]:
	var textures: Array[String] = []
	var loaded := NexusUtils.try_load_index_json(
		NexusPaths.material_index_path(), "material_index.json"
	)
	if not loaded.ok:
		return textures
	var visited: Dictionary = {}
	for entry in loaded.entries.values():
		if entry is Dictionary:
			var rel := str(entry.get("relative_path", ""))
			_collect_material_textures(_material_file_on_disk(rel), visited, textures)
	return textures


# In MAT mode the index names the .material, which exists only after the importer converted the
# .tres Blender wrote.
static func _material_file_on_disk(relative_path: String) -> String:
	if relative_path.is_empty():
		return ""
	var path := "res://" + relative_path.trim_prefix("res://")
	if FileAccess.file_exists(path):
		return path
	var tres_path := path.get_basename() + ".tres"
	return tres_path if FileAccess.file_exists(tres_path) else ""


static func _collect_material_textures(
	resource_path: String, visited: Dictionary, textures: Array[String]
) -> void:
	if resource_path.is_empty() or visited.has(resource_path):
		return
	visited[resource_path] = true
	for dep in ResourceLoader.get_dependencies(resource_path):
		var dep_path: String = dep.get_slice("::", dep.get_slice_count("::") - 1)
		var ext := dep_path.get_extension().to_lower()
		if ext in TEXTURE_EXTENSIONS:
			if dep_path not in textures:
				textures.append(dep_path)
		elif ext in ["tres", "material"]:
			_collect_material_textures(dep_path, visited, textures)


# False for a glTF the exporter holds back or one released but not imported yet.
static func gltf_import_done(gltf_path: String) -> bool:
	var loaded := NexusUtils.load_text_config(gltf_path + ".import")
	if not loaded.ok:
		return true
	if _holds_first_import(loaded.config):
		return false
	var dest_files: Array = loaded.config.get_value("deps", "dest_files", [])
	return not dest_files.is_empty() or not NexusImportConfig.godot_imported_with(loaded.config)


static func _holds_first_import(import_config: ConfigFile) -> bool:
	return (
		import_config.get_value("remap", "importer", "") == "keep"
		and import_config.get_value("remap", FIRST_IMPORT_PENDING_KEY, false) == true
	)
