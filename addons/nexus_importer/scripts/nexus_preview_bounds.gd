class_name NexusPreviewBounds
extends RefCounted

## Workaround for a Godot 4.7 regression: gives mesh-less imported scenes a size for the
## editor's import thumbnail. Remove it, or cap engine_needs_probe(), once Godot fixes it.

const PROBE_NAME := "_NexusPreviewBounds"
const FIRST_AFFECTED_VERSION := 0x040700


## The thumbnail camera is sized from MeshInstance3D nodes only. Its size 0 without one makes the
## light culler flood the log from Godot 4.7 on; 4.5 and 4.6 stay silent.
static func engine_needs_probe() -> bool:
	return Engine.get_version_info().hex >= FIRST_AFFECTED_VERSION


## The probe has no owner, so the saved scene does not contain it.
static func add_probe_if_meshless(scene: Node) -> void:
	if not engine_needs_probe() or _has_mesh(scene):
		return
	var probe := MeshInstance3D.new()
	probe.name = PROBE_NAME
	probe.mesh = BoxMesh.new()
	probe.visible = false
	scene.add_child(probe)


static func _has_mesh(node: Node) -> bool:
	var mesh_instance := node as MeshInstance3D
	if mesh_instance != null and mesh_instance.mesh != null:
		return true
	for child in node.get_children():
		if _has_mesh(child):
			return true
	return false
