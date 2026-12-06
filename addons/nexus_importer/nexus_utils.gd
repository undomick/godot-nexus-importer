@tool
class_name NexusUtils
extends RefCounted

## Central utility functions for the Nexus Importer.

const NEXUS_ASSET_META_KEY = "NEXUS_ASSET_METADATA"
const FALLBACK_NODE_NAME = "Resonance"
const NODE_NAME_INVALID_CHARS: Array[String] = ["@", ".", ":", "/", "\"", "%"]

static var _gltf_json_cache: Dictionary = {}
static var _warned_backslash_index_path: bool = false
static var _reported_broken_indices: Dictionary = {}

## Test hook: replaces DirAccess.rename_absolute(from, to) in index writes when valid.
static var index_rename: Callable

## Magic and chunk type for binary glTF (.glb), little-endian.
const _GLB_MAGIC = 0x46546C67
const _GLB_CHUNK_JSON = 0x4E4F534A

## True if the path uses a glTF 2.0 container supported by Nexus (.gltf or .glb).
static func is_gltf_container_path(path: String) -> bool:
	var e := path.get_extension().to_lower()
	return e == "gltf" or e == "glb"

## Whether import should swap mesh materials to Nexus .tres via material_index.
## Typical shareable GLB sets material_pipeline=gltf and keeps embedded materials.
static func should_swap_nexus_materials(scene_meta: Dictionary) -> bool:
	return str(scene_meta.get("material_pipeline", "nexus")) != "gltf"

## Reads the UTF-8 JSON chunk from an open .glb file (must be at position 0). Returns "" on failure.
static func extract_json_text_from_glb_file(file: FileAccess) -> String:
	if file.get_length() < 20:
		return ""
	file.seek(0)
	if file.get_32() != _GLB_MAGIC:
		return ""
	var version := file.get_32()
	if version != 2:
		return ""
	file.get_32()
	var chunk_len := file.get_32()
	var chunk_type := file.get_32()
	if chunk_type != _GLB_CHUNK_JSON:
		return ""
	var data := file.get_buffer(chunk_len)
	if data.is_empty() or not _bytes_are_valid_utf8(data):
		return ""
	return data.get_string_from_utf8()

## Returns true when every byte sequence is valid UTF-8 (Godot 4.7 has no PackedByteArray.is_valid_utf8).
static func _bytes_are_valid_utf8(data: PackedByteArray) -> bool:
	var i := 0
	var size := data.size()
	while i < size:
		var b: int = data[i]
		if b < 0x80:
			i += 1
		elif (b & 0xE0) == 0xC0:
			if i + 1 >= size or (data[i + 1] & 0xC0) != 0x80:
				return false
			i += 2
		elif (b & 0xF0) == 0xE0:
			if i + 2 >= size:
				return false
			for j in range(1, 3):
				if (data[i + j] & 0xC0) != 0x80:
					return false
			i += 3
		elif (b & 0xF8) == 0xF0:
			if i + 3 >= size:
				return false
			for j in range(1, 4):
				if (data[i + j] & 0xC0) != 0x80:
					return false
			i += 4
		else:
			return false
	return true

static func file_has_binary_magic(data: PackedByteArray) -> bool:
	if data.size() < 2:
		return false
	# PNG
	if data.size() >= 4 and data[0] == 0x89 and data[1] == 0x50 and data[2] == 0x4E and data[3] == 0x47:
		return true
	# JPEG
	if data[0] == 0xFF and data[1] == 0xD8:
		return true
	# GIF
	if data.size() >= 3 and data[0] == 0x47 and data[1] == 0x49 and data[2] == 0x46:
		return true
	# RIFF (WebP, etc.)
	if data.size() >= 4 and data[0] == 0x52 and data[1] == 0x49 and data[2] == 0x46 and data[3] == 0x46:
		return true
	# GLB
	if data.size() >= 4 and data.decode_u32(0) == _GLB_MAGIC:
		return true
	return false

static func _read_file_bytes(path: String) -> PackedByteArray:
	if path.is_empty() or not FileAccess.file_exists(path):
		return PackedByteArray()
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var length := file.get_length()
	if length <= 0:
		file.close()
		return PackedByteArray()
	var data := file.get_buffer(length)
	file.close()
	return data

## Reads a text file as UTF-8. Returns "" if missing, unreadable, binary, or not valid UTF-8.
static func read_utf8_text(path: String) -> String:
	var data := _read_file_bytes(path)
	if data.is_empty():
		return ""
	if file_has_binary_magic(data):
		return ""
	if not _bytes_are_valid_utf8(data):
		return ""
	return data.get_string_from_utf8()

static func _file_byte_size(path: String) -> int:
	return _read_file_bytes(path).size()

## Loads a text config via parse(). Returns {"ok": bool, "corrupt": bool, "config": ConfigFile}.
static func load_text_config(path: String) -> Dictionary:
	var config := ConfigFile.new()
	if path.is_empty() or not FileAccess.file_exists(path):
		return {"ok": false, "corrupt": false, "config": config}

	var data := _read_file_bytes(path)
	if data.is_empty():
		return {"ok": false, "corrupt": false, "config": config}

	if file_has_binary_magic(data):
		return {"ok": false, "corrupt": true, "config": ConfigFile.new()}

	var text := ""
	if _bytes_are_valid_utf8(data):
		text = data.get_string_from_utf8()

	if text.is_empty():
		return {"ok": false, "corrupt": true, "config": ConfigFile.new()}

	if config.parse(text) != OK:
		return {"ok": false, "corrupt": true, "config": ConfigFile.new()}

	return {"ok": true, "corrupt": false, "config": config}

## Removes a .import sidecar that contains binary data instead of text. Returns true if deleted.
static func remove_corrupt_import_sidecar(path: String) -> bool:
	if not path.ends_with(".import") or not FileAccess.file_exists(path):
		return false
	var data := _read_file_bytes(path)
	if data.is_empty() or not file_has_binary_magic(data):
		return false
	var abs_path := ProjectSettings.globalize_path(path)
	return DirAccess.remove_absolute(abs_path) == OK

## Full glTF JSON as text: whole file for .gltf, JSON chunk for .glb.
static func get_gltf_json_text(path: String) -> String:
	if path.is_empty() or not FileAccess.file_exists(path):
		return ""
	var cache_key := dict_bind_path(_gltf_json_cache, path)
	var mtime := FileAccess.get_modified_time(path)
	if not cache_key.is_empty() and _gltf_json_cache.has(cache_key):
		var cached: Dictionary = _gltf_json_cache[cache_key]
		if int(cached.get("mtime", -1)) == mtime:
			return str(cached.get("text", ""))
	# The modification time has whole seconds: a read within that second may miss a later write.
	var read_in_mtime_second := Time.get_unix_time_from_system() < mtime + 1
	var text := _read_gltf_json_text(path)
	if not cache_key.is_empty() and not text.is_empty() and not read_in_mtime_second:
		_gltf_json_cache[cache_key] = {"mtime": mtime, "text": text}
	return text


## Parsed glTF JSON, or an empty Dictionary when the file is missing, unreadable or not a JSON object.
static func get_gltf_json(path: String) -> Dictionary:
	var text := get_gltf_json_text(path)
	if text.is_empty():
		return {}
	var json := JSON.new()
	if json.parse(text) != OK:
		return {}
	var data = json.get_data()
	if not data is Dictionary:
		return {}
	return data


static func _read_gltf_json_text(path: String) -> String:
	if path.get_extension().to_lower() != "glb":
		return read_utf8_text(path)
	var file := FileAccess.open(path, FileAccess.READ)
	if not file:
		return ""
	var text := extract_json_text_from_glb_file(file)
	file.close()
	return text


static func invalidate_gltf_json_cache(path: String = "") -> void:
	if path.is_empty():
		_gltf_json_cache.clear()
		return
	var key := dict_find_path_key(_gltf_json_cache, path)
	if not key.is_empty():
		_gltf_json_cache.erase(key)

static func ensure_res_path(path: String) -> String:
	if path.begins_with("res://"):
		return path
	return "res://" + path

## Saving gives every resource without a scene id a random one. A resource built anew on each
## import keeps the bytes of its file only with an id derived from stable data.
static func set_stable_scene_id(resource: Resource, key: String) -> void:
	resource.resource_scene_unique_id = "%s_%x" % [resource.get_class(), hash(key)]


## Safe single path segment for export filenames (parity with Blender sanitize_path_segment).
## Preserves inner dots so Blender-unique names stay distinct on disk.
static func sanitize_path_segment(name: String) -> String:
	var cleaned := ""
	for ch in name:
		var code := ch.unicode_at(0)
		if ch == "/" or ch == "\\" or code < 32:
			cleaned += "_"
		else:
			cleaned += ch
	cleaned = cleaned.strip_edges()
	if cleaned.is_empty() or cleaned == "." or cleaned == "..":
		return "_"
	return cleaned


## Replaces characters Godot rejects in node names with "_" and prefixes names that start with a digit.
static func sanitize_node_name(name: String) -> String:
	if name.is_empty():
		return FALLBACK_NODE_NAME
	var s := name
	for ch in NODE_NAME_INVALID_CHARS:
		s = s.replace(ch, "_")
	if s[0] >= "0" and s[0] <= "9":
		s = "n_" + s
	return s

## Returns a name unique among direct children of parent (Godot-safe base).
## `exclude` (optional) is a child still present in parent that the caller is
## about to replace; it must not count as a name collision, otherwise the
## replacement would be suffixed _001 next to the still-present placeholder.
static func unique_sibling_name(parent: Node, base_name: String, exclude: Node = null) -> String:
	if parent == null:
		return sanitize_node_name(base_name)
	var safe := sanitize_node_name(base_name)
	if safe.is_empty():
		safe = "Node"
	if not _sibling_name_taken(parent, safe, exclude):
		return safe
	var suffix := 1
	while suffix < 10000:
		var candidate := "%s_%03d" % [safe, suffix]
		if not _sibling_name_taken(parent, candidate, exclude):
			return candidate
		suffix += 1
	return safe + "_dup"


static func _sibling_name_taken(parent: Node, child_name: String, exclude: Node = null) -> bool:
	for child in parent.get_children():
		if child == exclude:
			continue
		if child.name == child_name:
			return true
	return false

## Loads a JSON index file and filters non-object entries (parity with Blender _sanitize_index_entries).
## Returns {"ok": bool, "entries": Dictionary, "error": String}. A broken file is reported here,
## once per path until it loads again.
static func try_load_index_json(path: String, label: String = "index") -> Dictionary:
	if not FileAccess.file_exists(path):
		return {
			"ok": false,
			"entries": {},
			"error": "%s not found at '%s'." % [label, path],
		}

	var text := read_utf8_text(path)
	if text.is_empty() and _file_byte_size(path) > 0:
		return _broken_index_result(path, "cannot be read as UTF-8")

	var json := JSON.new()
	if json.parse(text) != OK:
		return _broken_index_result(path, "is not valid JSON")

	var data = json.get_data()
	if not data is Dictionary:
		return _broken_index_result(path, "does not hold a JSON object")

	_reported_broken_indices.erase(path)
	return {
		"ok": true,
		"entries": _sanitize_index_entries(data, label),
		"error": "",
	}


static func _broken_index_result(path: String, problem: String) -> Dictionary:
	var message := "'%s' %s." % [path, problem]
	if not _reported_broken_indices.has(path):
		_reported_broken_indices[path] = true
		push_error(
			"Nexus: %s The importer treats it as empty and does not change it; fix it or re-export from Blender."
			% message
		)
	return {"ok": false, "entries": {}, "error": message, "reported": true}


## Convenience wrapper around try_load_index_json; logs errors when report_errors is true.
static func load_index_json(
	path: String,
	label: String = "index",
	report_errors: bool = true
) -> Dictionary:
	var result := try_load_index_json(path, label)
	if report_errors and not result.ok and not result.get("reported", false):
		push_error("Nexus: %s" % result.error)
	return result.entries


static func _sanitize_index_entries(data: Dictionary, label: String) -> Dictionary:
	var cleaned: Dictionary = {}
	for key in data.keys():
		var value = data[key]
		if value is Dictionary:
			cleaned[key] = value
		else:
			push_warning(
				"Nexus: %s entry '%s' has invalid type (expected object); skipping." % [label, key]
			)
	return cleaned


## Writes a JSON index through a temp file and a rename. Returns false and leaves the index on disk
## untouched when the write fails or Blender holds the batch export lock.
static func atomic_write_index_json(path: String, data: Dictionary, label: String = "index") -> bool:
	if NexusBatchLock.is_active():
		push_warning("Nexus: Not writing %s while Blender holds the batch export lock." % label)
		return false
	var temp_path := path + ".tmp"
	var abs_path := ProjectSettings.globalize_path(path)
	var abs_temp := ProjectSettings.globalize_path(temp_path)
	var file := FileAccess.open(temp_path, FileAccess.WRITE)
	if file == null:
		push_error("Nexus: Could not open temp file for %s write." % label)
		return false
	var stored := file.store_string(JSON.stringify(data, "\t"))
	file.close()
	if not stored:
		push_error("Nexus: Could not write temp file for %s." % label)
		DirAccess.remove_absolute(abs_temp)
		return false

	if _rename_absolute(abs_temp, abs_path) == OK:
		return true
	if FileAccess.file_exists(path):
		push_error("Nexus: Could not replace %s; the existing file was kept." % label)
		DirAccess.remove_absolute(abs_temp)
		return false
	# On Windows Godot's rename removes the target before it moves the file, so a failed rename
	# can leave no index at all.
	if DirAccess.copy_absolute(abs_temp, abs_path) == OK:
		DirAccess.remove_absolute(abs_temp)
		return true
	push_error("Nexus: Could not write %s; the new data is kept at '%s'." % [label, temp_path])
	return false


static func _rename_absolute(from: String, to: String) -> Error:
	if index_rename.is_valid():
		return index_rename.call(from, to)
	return DirAccess.rename_absolute(from, to)


## Validates a project-relative resource path (index entries or glTF metadata).
## Returns the full res:// path if safe, empty string otherwise.
## Rejects: paths with "..", absolute system paths. Backslashes are normalized.
static func validate_index_path(rel_path: String) -> String:
	if rel_path.is_empty():
		return ""
	var path = rel_path.strip_edges()
	if path.begins_with("res://"):
		path = path.substr(6)
	if path.contains("\\"):
		if not _warned_backslash_index_path:
			_warned_backslash_index_path = true
			push_warning(
				"Nexus: Index paths with backslashes are normalized to forward slashes."
			)
		path = path.replace("\\", "/")
	if path.contains("..") or path.begins_with("/"):
		return ""
	if path.is_empty():
		return ""
	return "res://" + path

## Canonical res:// glTF path for queue/dedup (accepts res:// or absolute under project root).
static func to_res_gltf_path(path: String) -> String:
	if path.is_empty():
		return ""
	var normalized := path.strip_edges().replace("\\", "/")
	if normalized.begins_with("res://"):
		return normalized
	var project_root := ProjectSettings.globalize_path("res://").replace("\\", "/")
	if project_root.is_empty():
		return ""
	if not project_root.ends_with("/"):
		project_root += "/"
	var absolute := normalized
	if not absolute.is_absolute_path():
		absolute = project_root.path_join(normalized)
	absolute = absolute.replace("\\", "/")
	if not absolute.begins_with(project_root):
		return ""
	return "res://" + absolute.substr(project_root.length())


## Slash-normalized path for dict keys and FileAccess. Preserves case.
## Prefer to_res_gltf_path when the file lives under the Godot project.
static func canonical_res_path(path: String) -> String:
	var p := to_res_gltf_path(path)
	if p.is_empty():
		p = path.replace("\\", "/").strip_edges()
	return p


## Case-folded identity for comparisons and dict lookup. Do not use for FileAccess.
static func path_identity_key(path: String) -> String:
	return canonical_res_path(path).to_lower()


## Existing dict key matching path after slash/case normalize, or "".
static func dict_find_path_key(d: Dictionary, path: String) -> String:
	var canonical := canonical_res_path(path)
	if canonical.is_empty():
		return ""
	if d.has(canonical):
		return canonical
	var folded := path_identity_key(canonical)
	for key in d.keys():
		if path_identity_key(str(key)) == folded:
			return str(key)
	return ""


## Key to insert under: reuse a case-variant already in d, else canonical_res_path.
static func dict_bind_path(d: Dictionary, path: String) -> String:
	var existing := dict_find_path_key(d, path)
	if not existing.is_empty():
		return existing
	return canonical_res_path(path)


## Reads NEXUS_ASSET_METADATA from a .gltf or .glb file.
## Checks extras, scenes[0].extras and asset.extras (in that order).
static func get_nexus_metadata(asset_path: String) -> Dictionary:
	var gltf_data := get_gltf_json(asset_path)
	if gltf_data.is_empty():
		return {}

	var meta = _nexus_meta_from_extras_object(gltf_data)
	if meta.is_empty():
		var scenes = gltf_data.get("scenes", [])
		if scenes is Array and not scenes.is_empty() and scenes[0] is Dictionary:
			meta = _nexus_meta_from_extras_object(scenes[0])
	if meta.is_empty():
		meta = _nexus_meta_from_extras_object(gltf_data.get("asset", {}))
	return meta


static func _nexus_meta_from_extras_object(obj) -> Dictionary:
	if not obj is Dictionary:
		return {}
	var extras = obj.get("extras", {})
	if not extras is Dictionary:
		return {}
	var meta = extras.get(NEXUS_ASSET_META_KEY, {})
	return meta if meta is Dictionary else {}
