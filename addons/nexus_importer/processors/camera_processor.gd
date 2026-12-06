@tool
extends RefCounted

const MIN_NEAR := 0.01
const MAX_FAR := 100000.0
const MAX_FAR_NEAR_RATIO := 100000.0
const GODOT_SENSOR_HEIGHT_MM := 24.0
const DEFAULT_ASPECT_RATIO := 16.0 / 9.0
const BLENDER_SENSOR_HEIGHT_MM := 24.0


func process(node: Node, node_meta: Dictionary) -> bool:
	if not node is Camera3D:
		return false
	if not node_meta.has("nexus_camera"):
		return false

	var cam_data = node_meta["nexus_camera"]

	node.keep_aspect = cam_data.get("keep_aspect", 0) as Camera3D.KeepAspect
	node.near = maxf(float(cam_data.get("clip_start", 0.1)), MIN_NEAR)
	node.far = maxf(float(cam_data.get("clip_end", 100.0)), node.near + MIN_NEAR)
	if node.far / node.near > MAX_FAR_NEAR_RATIO:
		node.far = node.near * MAX_FAR_NEAR_RATIO
	node.far = minf(node.far, MAX_FAR)

	if cam_data.get("camera_type", "PERSPECTIVE") == "ORTHOGRAPHIC":
		_apply_orthographic(node, cam_data)
	else:
		_apply_perspective_physical(node, cam_data)

	return true

func _apply_orthographic(node: Camera3D, data: Dictionary) -> void:
	node.projection = Camera3D.PROJECTION_ORTHOGONAL
	node.size = data.get("ortho_size", 10.0)
	node.attributes = null
	
	print_verbose("Nexus Camera: Updated '%s' (Orthographic, Size: %.2f)" % [node.name, node.size])

func _apply_perspective_physical(node: Camera3D, data: Dictionary) -> void:
	node.projection = Camera3D.PROJECTION_PERSPECTIVE

	var attrs = node.attributes as CameraAttributesPhysical
	if not attrs:
		attrs = CameraAttributesPhysical.new()

	attrs.frustum_focal_length = _godot_focal_length(data)
	attrs.frustum_near = node.near
	attrs.frustum_far = node.far
	# Assigning the attributes overwrites near, far and fov with the frustum values.
	node.attributes = attrs

	if data.get("dof_enabled", false):
		attrs.frustum_focus_distance = data.get("focus_distance", 10.0)
		attrs.exposure_aperture = data.get("f_stop", 2.8)
	else:
		attrs.exposure_aperture = 16.0
	
	print_verbose("Nexus Camera: Updated '%s' (Perspective, Lens: %.1fmm)" % [node.name, attrs.frustum_focal_length])


# CameraAttributesPhysical assumes a 24 mm tall sensor and keeps the height fixed, so the
# Blender lens is scaled to give the same vertical field of view at the exported aspect.
func _godot_focal_length(data: Dictionary) -> float:
	var focal_length := float(data.get("focal_length", 50.0))
	return focal_length * GODOT_SENSOR_HEIGHT_MM / _vertical_sensor_mm(data)


func _vertical_sensor_mm(data: Dictionary) -> float:
	var sensor_width := float(data.get("sensor_width", 36.0))
	var aspect := float(data.get("aspect_ratio", DEFAULT_ASPECT_RATIO))
	match data.get("sensor_fit", "AUTO"):
		"VERTICAL":
			return float(data.get("sensor_height", BLENDER_SENSOR_HEIGHT_MM))
		"HORIZONTAL":
			return sensor_width / aspect
	# AUTO fits the sensor width to the longer side of the frame.
	return sensor_width / maxf(aspect, 1.0)
