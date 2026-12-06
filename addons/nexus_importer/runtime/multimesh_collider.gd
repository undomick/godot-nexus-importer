extends MultiMeshInstance3D

## When enabled, shows red wireframe collision shapes at runtime for debugging.
@export var debug_mode: bool = false

## Collision shapes from the source scene (assigned by MultiMesh processor).
@export var collision_shapes: Array[Shape3D] = []

## Local transforms for each collision shape (assigned by MultiMesh processor).
@export var shape_transforms: Array[Transform3D] = []

## Physics layers from the MultiMesh collection metadata (assigned by processor).
@export var collision_layer: int = 1
@export var collision_mask: int = 1

var _body_rids: Array[RID] = []


func _ready() -> void:
	set_notify_transform(true)
	# NOTIFICATION_ENTER_WORLD runs before _ready, so the bodies already tell whether the setup is valid.
	if debug_mode and not _body_rids.is_empty():
		_create_debug_meshes()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_WORLD:
			if _can_build():
				_create_bodies()
		NOTIFICATION_EXIT_WORLD:
			_free_bodies()
		NOTIFICATION_TRANSFORM_CHANGED:
			_update_body_transforms()


func _can_build() -> bool:
	if collision_shapes.is_empty():
		push_warning("Nexus Collider: No collision shapes found.")
		return false
	if not multimesh:
		push_warning("Nexus Collider: No MultiMesh resource assigned.")
		return false
	return true


func _shape_transform(s_index: int) -> Transform3D:
	if s_index < shape_transforms.size():
		return shape_transforms[s_index]
	return Transform3D.IDENTITY


func _create_bodies() -> void:
	var ps = PhysicsServer3D
	var space = get_world_3d().space
	for i in range(multimesh.instance_count):
		var body_rid = ps.body_create()
		ps.body_set_mode(body_rid, PhysicsServer3D.BODY_MODE_STATIC)
		ps.body_set_space(body_rid, space)
		for s_index in range(collision_shapes.size()):
			ps.body_add_shape(body_rid, collision_shapes[s_index].get_rid(), _shape_transform(s_index))
		ps.body_set_collision_layer(body_rid, collision_layer)
		ps.body_set_collision_mask(body_rid, collision_mask)
		_body_rids.append(body_rid)
	_update_body_transforms()

	if debug_mode:
		print("Nexus Collider: Created %d physics bodies." % _body_rids.size())


func _update_body_transforms() -> void:
	var base_transform = global_transform
	for i in range(_body_rids.size()):
		var final_transform = base_transform * multimesh.get_instance_transform(i)
		PhysicsServer3D.body_set_state(_body_rids[i], PhysicsServer3D.BODY_STATE_TRANSFORM, final_transform)


func _free_bodies() -> void:
	for rid in _body_rids:
		PhysicsServer3D.free_rid(rid)
	_body_rids.clear()


# Children move and leave the tree with this node, so they are built once with local transforms.
func _create_debug_meshes() -> void:
	for i in range(multimesh.instance_count):
		var inst_transform = multimesh.get_instance_transform(i)
		for s_index in range(collision_shapes.size()):
			_create_visual_debug_shape(collision_shapes[s_index], inst_transform * _shape_transform(s_index))


func _create_visual_debug_shape(shape: Shape3D, local_transform: Transform3D) -> void:
	var debug_mesh = shape.get_debug_mesh()
	if not debug_mesh:
		return

	var mesh_instance = MeshInstance3D.new()
	mesh_instance.mesh = debug_mesh
	mesh_instance.transform = local_transform

	var mat = StandardMaterial3D.new()
	mat.albedo_color = Color(1, 0, 0)
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mesh_instance.material_override = mat

	add_child(mesh_instance)
