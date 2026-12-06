@tool
extends RefCounted

## Saves mesh sidecars to .res and attaches ResonanceStaticGeometry / ResonanceDynamicGeometry.

# Mesh -> sidecar path of the scene being imported, so a shared mesh is saved once.
var _mesh_paths: Dictionary = {}


func begin_scene() -> void:
	_mesh_paths.clear()


func process(node: Node, node_meta: Dictionary, scene_meta: Dictionary, root: Node, stats: Dictionary) -> bool:
	var shape_type = node_meta.get("nexus_mesh_collision_shape", "")
	if shape_type not in ["RESONANCE_STATIC", "RESONANCE_DYNAMIC"]:
		return false

	if not node is MeshInstance3D or not node.mesh:
		return false

	var parent = node.get_parent()
	if not parent:
		return false

	var discard_mesh = node_meta.get("discard_mesh", false) or node_meta.get("nexus_discard_mesh", false)
	# Without the extension no resonance node replaces the mesh, so it has to stay visible.
	discard_mesh = discard_mesh and NexusSceneUtils.resonance_extension_active()
	var raw_material_path := str(node_meta.get("nexus_resonance_material_path", ""))
	var material_path := NexusUtils.validate_index_path(raw_material_path)
	if not raw_material_path.is_empty() and material_path.is_empty():
		push_warning(
			"Nexus Resonance: Rejected unsafe material path '%s' on '%s'."
			% [raw_material_path, node.name]
		)
	var gltf_path: String = root.get_meta("_nexus_gltf_path", "")
	if gltf_path.is_empty():
		push_warning("Nexus Resonance: No _nexus_gltf_path on root - cannot save mesh sidecar.")
		return false

	var mesh_ref = node.mesh
	var node_name_for_resonance: String = node.name
	var gltf_dir = gltf_path.get_base_dir()
	var gltf_basename = gltf_path.get_file().get_basename()
	var short_name: String = node.name
	if node.name.begins_with(gltf_basename + "_"):
		short_name = node.name.substr((gltf_basename + "_").length())
	var base_file = gltf_basename + "_" + NexusUtils.sanitize_node_name(short_name)

	var mesh_path: String = _mesh_paths.get(mesh_ref, "")
	if mesh_path.is_empty():
		mesh_path = _unused_mesh_path(gltf_dir, base_file)
		var save_err = ResourceSaver.save(mesh_ref, mesh_path)
		if save_err != OK:
			push_error("Nexus Resonance: Failed to save mesh sidecar '%s': %s" % [mesh_path, error_string(save_err)])
			return false
		_mesh_paths[mesh_ref] = mesh_path

	var transform_rel = NexusTransformSanitize.transform_relative_to(root, node)
	var transform_str = var_to_str(transform_rel)

	if discard_mesh:
		NexusSceneUtils.move_children(node, parent, root)
		parent.remove_child(node)
		node.free()

	var nodes_array: Array = root.get_meta("nexus_resonance_nodes", [])
	nodes_array.append({
		"mesh_path": mesh_path,
		"transform_str": transform_str,
		"node_name": node_name_for_resonance,
		"material_path": material_path,
		"type": shape_type,
		"discard_mesh": discard_mesh
	})
	root.set_meta("nexus_resonance_nodes", nodes_array)
	if stats.has("resonance"):
		stats.resonance += 1
	return discard_mesh


func _unused_mesh_path(gltf_dir: String, base_file: String) -> String:
	var paths_used := _mesh_paths.values()
	var mesh_path := NexusUtils.ensure_res_path(gltf_dir.path_join(base_file + ".res"))
	var suffix := 1
	while mesh_path in paths_used:
		suffix += 1
		mesh_path = NexusUtils.ensure_res_path(gltf_dir.path_join("%s_%d.res" % [base_file, suffix]))
	return mesh_path
