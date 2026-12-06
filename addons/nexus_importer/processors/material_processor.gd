@tool
extends RefCounted

## Targets may be StandardMaterial3D, ORMMaterial3D, or ShaderMaterial (.tres + .gdshader from shader graph convert).
## For material_pipeline=gltf, externalize_embedded writes editable .tres sidecars next to the GLB.

const EXPECTED_SHADER_CONVERT_VERSION := 5

var _material_index: Dictionary = {}
var _index_mtime: int = -1
var _warned_versions: Dictionary = {}
## instance_id -> loaded Material for one import pass (dedupe across surfaces/meshes).
var _externalize_cache: Dictionary = {}
## Reserved sidecar paths for this import (avoid name collisions before files exist).
var _externalize_claimed_paths: Dictionary = {}
## Old relative_path -> .material relative_path, not yet written to material_index.json.
var _index_path_updates: Dictionary = {}
## Source mesh -> mesh after the swap or externalize pass, so nodes that share a mesh keep sharing it.
var _swapped_meshes: Dictionary = {}
static var _pending_fs_paths: Array[String] = []

func _load_material_index() -> bool:
	var path = NexusPaths.material_index_path()
	if not FileAccess.file_exists(path):
		_index_mtime = -1
		_material_index = {}
		_index_path_updates.clear()
		return false

	var mtime := FileAccess.get_modified_time(path)
	if mtime == _index_mtime and not _material_index.is_empty():
		return true

	var load_result := NexusUtils.try_load_index_json(path, "material_index.json")
	if not load_result.ok:
		_index_mtime = -1
		_material_index = {}
		_index_path_updates.clear()
		return false

	_material_index = load_result.entries
	_index_mtime = mtime
	_index_path_updates.clear()
	return not _material_index.is_empty()

## Applies the path updates to material_index.json as it is on disk now, so entries Blender wrote
## since the index was loaded are kept.
func flush_index_if_dirty() -> void:
	if _index_path_updates.is_empty():
		return
	var path := NexusPaths.material_index_path()
	var load_result := NexusUtils.try_load_index_json(path, "material_index.json")
	if not load_result.ok:
		push_warning("Nexus Material: Not updating material_index.json: %s" % load_result.error)
		return
	var entries: Dictionary = load_result.entries
	for entry in entries.values():
		var old_rel := str(entry.get("relative_path", ""))
		if _index_path_updates.has(old_rel):
			entry["relative_path"] = _index_path_updates[old_rel]
	if not NexusUtils.atomic_write_index_json(path, entries, "material_index.json"):
		return
	_index_path_updates.clear()
	_material_index = entries
	_index_mtime = FileAccess.get_modified_time(path)

func _delete_tres_file(path: String) -> void:
	if path.is_empty() or not path.ends_with(".tres"):
		return
	if not FileAccess.file_exists(path) or NexusBatchLock.is_active():
		return
	var abs_path := ProjectSettings.globalize_path(path)
	var err := DirAccess.remove_absolute(abs_path)
	if err != OK:
		push_warning("Nexus Material: Could not delete '%s' (%s)." % [path, error_string(err)])

func _tres_to_material_path(path: String) -> String:
	if path.ends_with(".tres"):
		return path.get_basename() + ".material"
	return path

func _file_on_disk(path: String) -> bool:
	return not path.is_empty() and FileAccess.file_exists(path)

func _touch_editor_files(paths: Array) -> void:
	if not Engine.is_editor_hint():
		return
	var fs := EditorInterface.get_resource_filesystem()
	var scanning := fs == null or fs.is_scanning()
	for path in paths:
		if not path is String or path.is_empty():
			continue
		if scanning:
			if path not in _pending_fs_paths:
				_pending_fs_paths.append(path)
		else:
			fs.update_file(path)

func flush_pending_filesystem_updates() -> void:
	if _pending_fs_paths.is_empty():
		return
	if not Engine.is_editor_hint():
		_pending_fs_paths.clear()
		return
	var fs := EditorInterface.get_resource_filesystem()
	if fs == null or fs.is_scanning():
		return
	var pending := _pending_fs_paths.duplicate()
	_pending_fs_paths.clear()
	for path in pending:
		fs.update_file(path)

func _point_index_at_material(mat_entry: Dictionary, mat_path: String) -> void:
	var rel := mat_path.replace("res://", "")
	var old_rel := str(mat_entry.get("relative_path", ""))
	if old_rel == rel:
		return
	mat_entry["relative_path"] = rel
	_index_path_updates[old_rel] = rel

func _reload_saved_material(mat_path: String, saved: Material) -> void:
	var mode := ResourceLoader.CACHE_MODE_REPLACE
	if saved is ShaderMaterial and (saved.next_pass != null or saved.shader != null):
		mode = ResourceLoader.CACHE_MODE_REPLACE_DEEP
	ResourceLoader.load(mat_path, "", mode)

func _convert_to_material_if_needed(resource_path: String, mat_entry: Dictionary) -> String:
	var mat_ext := str(mat_entry.get("material_ext", "TRES"))
	if mat_ext != "MAT" or resource_path.is_empty():
		return resource_path

	var tres_path := resource_path
	var mat_path := resource_path
	if resource_path.ends_with(".tres"):
		mat_path = _tres_to_material_path(resource_path)
	elif resource_path.ends_with(".material"):
		mat_path = resource_path
		tres_path = resource_path.get_basename() + ".tres"
	else:
		return resource_path

	if not _file_on_disk(tres_path):
		if _file_on_disk(mat_path):
			_point_index_at_material(mat_entry, mat_path)
			return mat_path
		return resource_path

	# The editor loads a .tres with a missing texture as an empty slot, so converting before the
	# textures are imported would save the .material without them and delete the .tres.
	if not _dependencies_imported(tres_path):
		return mat_path if _file_on_disk(mat_path) else resource_path

	var main_mat = ResourceLoader.load(tres_path, "", ResourceLoader.CACHE_MODE_REPLACE)
	if not is_instance_valid(main_mat):
		push_warning("Nexus Material: Could not load '%s' for .material conversion." % tres_path)
		return mat_path if _file_on_disk(mat_path) else resource_path

	var pass1_tres := _save_pass1_material(main_mat)
	var save_err := ResourceSaver.save(main_mat, mat_path)
	if save_err != OK:
		push_warning("Nexus Material: Could not save '%s' (%s)." % [mat_path, error_string(save_err)])
		return resource_path

	_reload_saved_material(mat_path, main_mat)
	_delete_tres_file(tres_path)
	var touched: Array = [mat_path, tres_path]
	if not pass1_tres.is_empty():
		_delete_tres_file(pass1_tres)
		touched.append(pass1_tres.get_basename() + ".material")
		touched.append(pass1_tres)
	_point_index_at_material(mat_entry, mat_path)
	_touch_editor_files(touched)
	return mat_path

func _dependencies_imported(resource_path: String) -> bool:
	for dependency in ResourceLoader.get_dependencies(resource_path):
		var path := dependency.get_slice("::", 2) if dependency.contains("::") else dependency
		if not _dependency_imported(path):
			return false
	return true

func _dependency_imported(path: String) -> bool:
	var sidecar_path := path + ".import"
	if not FileAccess.file_exists(sidecar_path):
		return ResourceLoader.exists(path)
	var sidecar := ConfigFile.new()
	if sidecar.load(sidecar_path) != OK:
		return false
	var dest_files: Array = sidecar.get_value("deps", "dest_files", [])
	if dest_files.is_empty():
		return false
	for dest in dest_files:
		if not FileAccess.file_exists(str(dest)):
			return false
	return true

func _save_pass1_material(main_mat: Material) -> String:
	if not (main_mat is ShaderMaterial) or not (main_mat.next_pass is ShaderMaterial):
		return ""
	var pass_path := str(main_mat.next_pass.resource_path)
	var pass_tres := ""
	if pass_path.ends_with(".tres"):
		pass_tres = pass_path
	elif pass_path.ends_with(".material"):
		var sibling := pass_path.get_basename() + ".tres"
		if _file_on_disk(sibling):
			pass_tres = sibling
	if not _file_on_disk(pass_tres):
		return ""
	var to_save: Material = main_mat.next_pass
	if pass_tres != pass_path:
		var loaded = ResourceLoader.load(pass_tres, "", ResourceLoader.CACHE_MODE_REPLACE)
		if not (loaded is Material):
			return ""
		to_save = loaded
	var pass_mat_path := pass_tres.get_basename() + ".material"
	var pass_err := ResourceSaver.save(to_save, pass_mat_path)
	if pass_err != OK:
		push_warning(
			"Nexus Material: Could not save pass material '%s' (%s)."
			% [pass_mat_path, error_string(pass_err)]
		)
		return ""
	_reload_saved_material(pass_mat_path, to_save)
	return pass_tres

## Editor hook: convert MAT entries when a .tres is already on disk, without a glTF reimport.
func convert_exported_materials() -> void:
	if NexusBatchLock.is_active():
		return
	if not _load_material_index():
		return
	for mat_id in _material_index.keys():
		var mat_entry = _material_index[mat_id]
		if not mat_entry is Dictionary:
			continue
		if str(mat_entry.get("material_ext", "TRES")) != "MAT":
			continue
		var rel_path := str(mat_entry.get("relative_path", ""))
		if rel_path.is_empty():
			continue
		var resource_path := NexusUtils.validate_index_path(rel_path)
		if resource_path.is_empty():
			continue
		_convert_to_material_if_needed(resource_path, mat_entry)
	flush_index_if_dirty()
	flush_pending_filesystem_updates()

func process(node: Node, stats: Dictionary) -> void:
	if not node is MeshInstance3D or not is_instance_valid(node.mesh):
		return
	if not _load_material_index():
		return
	var source_mesh: Mesh = node.mesh
	if _reuse_swapped_mesh(node):
		return

	var mesh_was_duplicated = false
	var swapped_count = 0

	for i in range(node.mesh.get_surface_count()):
		var current_material: Material = node.mesh.surface_get_material(i)
		if not is_instance_valid(current_material) or not current_material.has_meta("extras"):
			continue
		var extras = current_material.get_meta("extras")
		if not extras is Dictionary or not extras.has(NexusGltfExtras.NEXUS_MATERIAL_ID_KEY):
			continue
		var mat_id = extras[NexusGltfExtras.NEXUS_MATERIAL_ID_KEY]
		var mat_entry = _material_index.get(mat_id, {})
		if not mat_entry is Dictionary:
			continue
		var rel_path = mat_entry.get("relative_path", "")
		if rel_path.is_empty():
			continue
		var tres_path = NexusUtils.validate_index_path(rel_path)
		tres_path = _convert_to_material_if_needed(tres_path, mat_entry)
		if tres_path.is_empty() or not ResourceLoader.exists(tres_path):
			continue
		var external_material = ResourceLoader.load(tres_path, "", ResourceLoader.CACHE_MODE_REPLACE)
		if not is_instance_valid(external_material):
			continue
		_check_shader_convert_version(external_material, mat_id)
		if not mesh_was_duplicated:
			node.mesh = node.mesh.duplicate()
			mesh_was_duplicated = true
		node.mesh.surface_set_material(i, external_material)
		if external_material.get_meta("nexus_uses_vertex_color", false):
			_ensure_mesh_vertex_colors(node)
		swapped_count += 1

	_swapped_meshes[source_mesh] = node.mesh
	stats.materials += swapped_count

func _reuse_swapped_mesh(node: MeshInstance3D) -> bool:
	if not _swapped_meshes.has(node.mesh):
		return false
	node.mesh = _swapped_meshes[node.mesh]
	return true

func begin_swap_pass() -> void:
	_swapped_meshes.clear()

func begin_externalize_pass() -> void:
	_swapped_meshes.clear()
	_externalize_cache.clear()
	_externalize_claimed_paths.clear()

func externalize_embedded(node: Node, gltf_path: String, stats: Dictionary) -> void:
	if not node is MeshInstance3D or not is_instance_valid(node.mesh):
		return
	if gltf_path.is_empty() or not NexusUtils.is_gltf_container_path(gltf_path):
		return
	var source_mesh: Mesh = node.mesh
	if _reuse_swapped_mesh(node):
		return

	var mesh_was_duplicated := false
	var externalized_count := 0

	for i in range(node.mesh.get_surface_count()):
		var current_material: Material = node.mesh.surface_get_material(i)
		if not is_instance_valid(current_material):
			continue

		var external_material := _resolve_externalized_material(current_material, gltf_path, i)
		if not is_instance_valid(external_material):
			continue
		if external_material == current_material and not str(current_material.resource_path).is_empty():
			continue

		if not mesh_was_duplicated:
			node.mesh = node.mesh.duplicate()
			mesh_was_duplicated = true
		node.mesh.surface_set_material(i, external_material)
		externalized_count += 1

	_swapped_meshes[source_mesh] = node.mesh
	stats.materials += externalized_count

func _resolve_externalized_material(
	source: Material,
	gltf_path: String,
	surface_index: int
) -> Material:
	var cache_key := source.get_instance_id()
	if _externalize_cache.has(cache_key):
		return _externalize_cache[cache_key]

	var existing_path := str(source.resource_path)
	if not existing_path.is_empty() and ResourceLoader.exists(existing_path):
		_check_shader_convert_version(source, existing_path)
		_externalize_cache[cache_key] = source
		return source

	var mat_name := str(source.resource_name).strip_edges()
	if mat_name.is_empty():
		mat_name = "surface_%d" % surface_index

	var tres_path := _allocate_gltf_material_path(gltf_path, mat_name)
	if ResourceLoader.exists(tres_path) or FileAccess.file_exists(tres_path):
		var loaded := ResourceLoader.load(tres_path, "", ResourceLoader.CACHE_MODE_REPLACE)
		if loaded is Material and is_instance_valid(loaded):
			_check_shader_convert_version(loaded, tres_path)
			_sync_vertex_color_flag(source, loaded, tres_path)
			_externalize_cache[cache_key] = loaded
			_externalize_claimed_paths[tres_path] = true
			return loaded
		push_warning("Nexus Material: Could not load existing sidecar '%s'." % tres_path)

	var to_save: Material = source.duplicate(true)
	if not is_instance_valid(to_save):
		return null
	if str(to_save.resource_name).is_empty():
		to_save.resource_name = mat_name

	var save_err := ResourceSaver.save(to_save, tres_path)
	if save_err != OK:
		push_warning("Nexus Material: Could not save '%s' (%s)." % [tres_path, error_string(save_err)])
		return null

	var saved := ResourceLoader.load(tres_path, "", ResourceLoader.CACHE_MODE_REPLACE)
	if not (saved is Material) or not is_instance_valid(saved):
		push_warning("Nexus Material: Saved '%s' but reload failed." % tres_path)
		return null

	_check_shader_convert_version(saved, tres_path)
	_externalize_cache[cache_key] = saved
	_externalize_claimed_paths[tres_path] = true

	if Engine.is_editor_hint():
		var fs := EditorInterface.get_resource_filesystem()
		if fs:
			fs.update_file(tres_path)

	return saved

## The sidecar keeps the user's edits, except the vertex color flag, which follows the export.
func _sync_vertex_color_flag(source: Material, sidecar: Material, tres_path: String) -> void:
	if not (source is BaseMaterial3D and sidecar is BaseMaterial3D):
		return
	if sidecar.vertex_color_use_as_albedo == source.vertex_color_use_as_albedo:
		return
	sidecar.vertex_color_use_as_albedo = source.vertex_color_use_as_albedo
	var err := ResourceSaver.save(sidecar, tres_path)
	if err != OK:
		push_warning("Nexus Material: Could not update '%s' (%s)." % [tres_path, error_string(err)])

## Prefer stem_Name.tres; if that path is already claimed by another material this pass,
## append _2, _3, ... Existing on-disk files are the preserve target for that name.
func _allocate_gltf_material_path(gltf_path: String, material_name: String) -> String:
	var base := NexusPaths.gltf_material_tres_path(gltf_path, material_name)
	if not _externalize_claimed_paths.has(base):
		return base

	var stem := base.get_basename()
	var ext := base.get_extension()
	var n := 2
	var candidate := base
	while n <= 9999:
		candidate = "%s_%d.%s" % [stem, n, ext]
		if not _externalize_claimed_paths.has(candidate) and not (
			ResourceLoader.exists(candidate) or FileAccess.file_exists(candidate)
		):
			return candidate
		n += 1
	return candidate

## Warns once per material when shader_convert version in metadata does not match the importer.
func _check_shader_convert_version(material: Material, mat_id: String) -> void:
	if material is not ShaderMaterial:
		return
	if _warned_versions.has(mat_id):
		return
	var version := 1
	if material.has_meta("nexus_shader_convert_version"):
		version = int(material.get_meta("nexus_shader_convert_version"))
	if version != EXPECTED_SHADER_CONVERT_VERSION:
		_warned_versions[mat_id] = true
		push_warning("[Nexus] Material '%s' was generated by shader_convert v%d (importer expects v%d). Re-export from Blender to refresh." % [mat_id, version, EXPECTED_SHADER_CONVERT_VERSION])

## Godot 4.4+ can import vertex colors but fail to bind them to spatial shader COLOR.
## Rebuild surfaces with explicit PackedColorArray when a converted shader reads them.
## Only rebuilds when the arrays change, because a rebuild cannot keep everything:
## surface_get_blend_shape_arrays fails on compressed surfaces, and fixing normals reorders vertices.
func _ensure_mesh_vertex_colors(node: MeshInstance3D) -> void:
	if not is_instance_valid(node.mesh) or node.mesh.get_surface_count() == 0:
		return

	var source_mesh: Mesh = node.mesh
	var surfaces: Array[Array] = []
	var changed := false

	for surface_idx in range(source_mesh.get_surface_count()):
		var arrays = source_mesh.surface_get_arrays(surface_idx)
		var colors = arrays[Mesh.ARRAY_COLOR]
		if colors != null and not colors is PackedColorArray:
			arrays[Mesh.ARRAY_COLOR] = _to_color_array(colors)
			changed = true
		var sanitized := NexusMeshSanitize.sanitize_surface_arrays(
			arrays,
			source_mesh.surface_get_primitive_type(surface_idx),
		)
		if not is_same(sanitized, arrays):
			changed = true
		surfaces.append(sanitized)

	if not changed:
		return
	node.mesh = _rebuild_mesh(source_mesh, surfaces)
	print_verbose(" -> Rebuilt mesh vertex colors for shader COLOR on '%s'." % node.name)

func _to_color_array(colors: Variant) -> PackedColorArray:
	var color_array := PackedColorArray()
	for color in colors:
		if color is Color:
			color_array.push_back(color)
			continue
		if not (color is Array or color is PackedFloat32Array or color is PackedFloat64Array):
			continue
		if color.size() < 3:
			continue
		var alpha := 1.0
		if color.size() > 3:
			alpha = color[3]
		color_array.push_back(Color(color[0], color[1], color[2], alpha))
	return color_array

func _rebuild_mesh(source: Mesh, surfaces: Array[Array]) -> ArrayMesh:
	var mesh := ArrayMesh.new()
	var source_array_mesh := source as ArrayMesh
	if source_array_mesh != null and source_array_mesh.get_blend_shape_count() > 0:
		push_warning("Nexus Material: '%s' lost its blend shapes while its vertex colors were rebuilt." % source.resource_name)

	for surface_idx in range(surfaces.size()):
		mesh.add_surface_from_arrays(
			source.surface_get_primitive_type(surface_idx),
			surfaces[surface_idx],
			[],
			{},
			_surface_flags(source, surface_idx),
		)
		if source_array_mesh != null:
			mesh.surface_set_name(surface_idx, source_array_mesh.surface_get_name(surface_idx))
		mesh.surface_set_material(surface_idx, source.surface_get_material(surface_idx))
	return mesh

## The low bits only say which arrays exist; add_surface_from_arrays derives them again.
func _surface_flags(mesh: Mesh, surface_idx: int) -> int:
	return mesh.surface_get_format(surface_idx) & ~((1 << Mesh.ARRAY_FORMAT_CUSTOM_BASE) - 1)
