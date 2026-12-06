class_name NexusGltfExtras
extends RefCounted

## Copies NEXUS extras from the glTF JSON onto imported nodes and materials.

const NEXUS_MATERIAL_ID_KEY := "nexus_material_id"
const NEXUS_USES_VERTEX_COLOR_KEY := "nexus_uses_vertex_color"

const NEXUS_NODE_EXTRA_MERGE_KEYS := [
	"nexus_visibility_range",
	"nexus_bone_attachment",
]

const NEXUS_NODE_METADATA_MERGE_KEYS := [
	"nexus_light",
	"nexus_camera",
	"nexus_asset_id",
	"nexus_placeholder_path",
	"nexus_is_anim_anchor",
	"nexus_is_lod",
	"nexus_nested_collection",
	"nexus_nested_collection_name",
	"nexus_nested_root_type",
	"nexus_nested_collision_layer",
	"nexus_nested_collision_mask",
	"nexus_nested_physics_material_path",
	"nexus_nested_rigid_body_settings",
	"nexus_nested_vehicle_body_settings",
	"nexus_nested_animatable_sync_to_physics",
	"nexus_curve",
	"nexus_collision_dims",
	"nexus_mesh_collision_shape",
	"nexus_resonance_material_path",
	"nexus_metadata",
	"nexus_uv_layers",
	"discard_mesh",
	"visible",
	"cast_shadow",
]


static func inject_nexus_node_extras_from_gltf(root: Node, gltf_path: String) -> void:
	if gltf_path.is_empty() or not NexusUtils.is_gltf_container_path(gltf_path):
		return
	var gltf := NexusUtils.get_gltf_json(gltf_path)
	if gltf.is_empty():
		return
	var nodes = gltf.get("nodes", [])
	var name_to_extras: Dictionary = {}
	var duplicate_names: Dictionary = {}
	for n in nodes:
		if not n is Dictionary:
			continue
		var extras = n.get("extras", {})
		if not extras is Dictionary or extras.is_empty():
			continue
		var nm = n.get("name", "")
		if nm.is_empty():
			continue
		if not (extras.has(NexusSceneUtils.NEXUS_NODE_META) or extras.has("nexus_visibility_range")):
			continue
		if name_to_extras.has(nm) or duplicate_names.has(nm):
			# Name-keyed matching cannot disambiguate; skip rather than inject wrong extras.
			if not duplicate_names.has(nm):
				push_warning(
					"Nexus: duplicate glTF node name '%s' in %s; skipping node extras inject for that name"
					% [nm, gltf_path]
				)
			duplicate_names[nm] = true
			name_to_extras.erase(nm)
			continue
		name_to_extras[nm] = extras
	if name_to_extras.is_empty():
		return
	var stack: Array = [root]
	while not stack.is_empty():
		var nd: Node = stack.pop_back()
		if nd.name in name_to_extras:
			var from_gltf: Dictionary = name_to_extras[nd.name]
			var existing: Dictionary = nd.get_meta("extras", {}) if nd.has_meta("extras") else {}
			if not existing is Dictionary:
				existing = {}
			var merged := existing.duplicate(true)
			if from_gltf.has(NexusSceneUtils.NEXUS_NODE_META):
				var from_node_meta: Dictionary = from_gltf[NexusSceneUtils.NEXUS_NODE_META]
				if from_node_meta is Dictionary:
					if merged.has(NexusSceneUtils.NEXUS_NODE_META) and merged[NexusSceneUtils.NEXUS_NODE_META] is Dictionary:
						merged[NexusSceneUtils.NEXUS_NODE_META] = _merge_nexus_node_metadata(
							merged[NexusSceneUtils.NEXUS_NODE_META], from_node_meta
						)
					elif not merged.has(NexusSceneUtils.NEXUS_NODE_META):
						merged[NexusSceneUtils.NEXUS_NODE_META] = from_node_meta.duplicate(true)
			for key in NEXUS_NODE_EXTRA_MERGE_KEYS:
				if from_gltf.has(key):
					merged[key] = from_gltf[key]
			nd.set_meta("extras", merged)
		for i in range(nd.get_child_count() - 1, -1, -1):
			stack.append(nd.get_child(i))


## Mirrors inject_nexus_node_extras_from_gltf for materials. Godot does not
## reliably surface glTF material `extras` (notably for embedded .glb) as
## Material metadata, so material_processor's index lookup would silently skip
## the surface. Restore nexus_material_id by matching the glTF material `name`,
## which Godot keeps on the imported Material as resource_name.
static func inject_nexus_material_extras_from_gltf(root: Node, gltf_path: String) -> void:
	var materials := _read_gltf_materials(gltf_path)
	if materials.is_empty():
		return
	var name_to_id: Dictionary = {}
	for m in materials:
		if not m is Dictionary:
			continue
		var extras = m.get("extras", {})
		if not extras is Dictionary or not extras.has(NEXUS_MATERIAL_ID_KEY):
			continue
		var mname := str(m.get("name", "")).strip_edges()
		if mname.is_empty():
			continue
		name_to_id[mname] = str(extras[NEXUS_MATERIAL_ID_KEY])
	if name_to_id.is_empty():
		return
	var visited: Dictionary = {}
	var stack: Array = [root]
	while not stack.is_empty():
		var nd: Node = stack.pop_back()
		if nd is MeshInstance3D and is_instance_valid(nd.mesh):
			for i in range(nd.mesh.get_surface_count()):
				var mat: Material = nd.mesh.surface_get_material(i)
				if not is_instance_valid(mat):
					continue
				var iid := mat.get_instance_id()
				if visited.has(iid):
					continue
				visited[iid] = true
				var existing = mat.get_meta("extras", {}) if mat.has_meta("extras") else {}
				if existing is Dictionary and existing.has(NEXUS_MATERIAL_ID_KEY):
					continue
				var mat_name := str(mat.resource_name).strip_edges()
				if not name_to_id.has(mat_name):
					continue
				var merged: Dictionary = existing.duplicate(true) if existing is Dictionary else {}
				merged[NEXUS_MATERIAL_ID_KEY] = name_to_id[mat_name]
				mat.set_meta("extras", merged)
		for i in range(nd.get_child_count() - 1, -1, -1):
			stack.append(nd.get_child(i))


## Godot up to 4.6 turns vertex_color_use_as_albedo on for materials of meshes with COLOR_0, 4.7 does not.
## Set it from the export metadata instead, on the materials this import created.
static func apply_vertex_color_flags_from_gltf(
	root: Node, gltf_path: String, skip_node_ids: Dictionary = {}
) -> void:
	var flagged_names: Dictionary = {}
	for m in _read_gltf_materials(gltf_path):
		if not m is Dictionary:
			continue
		var extras = m.get("extras", {})
		var mat_name := str(m.get("name", "")).strip_edges()
		if not mat_name.is_empty() and extras is Dictionary and extras.get(NEXUS_USES_VERTEX_COLOR_KEY) == true:
			flagged_names[mat_name] = true
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var nd: Node = stack.pop_back()
		if skip_node_ids.has(nd.get_instance_id()):
			continue
		if nd is MeshInstance3D and is_instance_valid(nd.mesh):
			for i in range(nd.mesh.get_surface_count()):
				var mat := nd.mesh.surface_get_material(i) as BaseMaterial3D
				if mat == null or not mat.resource_path.is_empty():
					continue
				mat.vertex_color_use_as_albedo = flagged_names.has(str(mat.resource_name).strip_edges())
		stack.append_array(nd.get_children())


static func _read_gltf_materials(gltf_path: String) -> Array:
	if gltf_path.is_empty() or not NexusUtils.is_gltf_container_path(gltf_path):
		return []
	var gltf := NexusUtils.get_gltf_json(gltf_path)
	if gltf.is_empty():
		return []
	var materials = gltf.get("materials", [])
	return materials if materials is Array else []


static func _merge_nexus_node_metadata(existing: Dictionary, from_gltf: Dictionary) -> Dictionary:
	var merged := existing.duplicate(true)
	for key in NEXUS_NODE_METADATA_MERGE_KEYS:
		if from_gltf.has(key) and not merged.has(key):
			merged[key] = from_gltf[key]
	return merged
