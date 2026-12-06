@tool
extends EditorPlugin

## Nexus Importer: Custom glTF importer for the Nexus Blender Export Pipeline.

const NexusReimportManagerScript = preload("res://addons/nexus_importer/editor/nexus_reimport_manager.gd")
const NexusWrapperBuilderScript = preload("res://addons/nexus_importer/editor/nexus_wrapper_builder.gd")
const NexusAssetToolsScript = preload("res://addons/nexus_importer/editor/nexus_asset_tools.gd")
const NexusInstanceFixupScript = preload("res://addons/nexus_importer/editor/nexus_instance_fixup.gd")
const NexusBatchLockScript = preload("res://addons/nexus_importer/scripts/nexus_batch_lock.gd")
const NexusCommandLineImportScript = preload("res://addons/nexus_importer/editor/nexus_command_line_import.gd")
const NexusEditorSceneGuardScript = preload(
	"res://addons/nexus_importer/editor/nexus_editor_scene_guard.gd"
)
const NexusImportContextScript = preload("res://addons/nexus_importer/scripts/nexus_import_context.gd")
const NexusSceneCompleteness = preload(
	"res://addons/nexus_importer/scripts/nexus_scene_completeness.gd"
)
const MultiMeshImportOrchestratorScript = preload(
	"res://addons/nexus_importer/editor/multimesh_import_orchestrator.gd"
)
const MaterialProcessorScript = preload("res://addons/nexus_importer/processors/material_processor.gd")

const MENU_ID_IMPORT_MODE = 0
const MENU_ID_REIMPORT_ASSETS = 1
const MENU_ID_ASSET_SANITIZATION = 2
const MENU_ID_MATERIAL_SANITIZATION = 3
const INSTANCE_PASS_COOLDOWN_FRAMES := 2
const BATCH_LOCK_REPORT_MSEC := 5000
const MAX_FIRST_IMPORT_RESCANS := 2
# Idle frames before the editor 3D viewports render again; the waves leave short idle gaps.
const VIEWPORT_RESUME_IDLE_FRAMES := 30
const FOCUSED_SLEEP_SETTING := "low_processor_mode_sleep_usec"
const UNFOCUSED_SLEEP_SETTING := "unfocused_low_processor_mode_sleep_usec"

var _tool_submenu: PopupMenu
var _fs_context_plugin: RefCounted
var _reimport_manager: NexusReimportManager
var _wrapper_builder: NexusWrapperBuilder
var _asset_tools: NexusAssetTools
var _instance_fixup: NexusInstanceFixup
var _multimesh_orchestrator: MultiMeshImportOrchestrator
var _scan_needed: bool = false
var _missed_export_check_pending: bool = false
var _first_import_check_pending: bool = false
var _first_import_rescans: int = 0
var _batch_lock_was_active: bool = false
var _instance_pass_running: bool = false
var _editor_bootstrap_done: bool = false
var _saw_fs_scanning: bool = false
var _dependency_gate_queued: Dictionary = {}
var _composition_scene_queue_pending: bool = false
var _multimesh_scene_queue_pending: bool = false
var _startup_catchup_done: bool = false
var _multimesh_scan_cooldown_frames: int = 0
var _batch_lock_scene_guard_applied: bool = false
var _batch_lock_since_msec: int = -1
var _pipeline_viewport_paused: bool = false
var _sleep_usec_before_pipeline: int = 0
var _focus_before_pipeline: bool = false
var _viewport_idle_frames: int = 0
var _batch_lock_reported: bool = false
var _command_line_import: NexusCommandLineImportScript
var _fs_comp_resolution_reimport_active: bool = false
var _material_convert_busy: bool = false
var _material_index_mtime: int = -2


func _enter_tree():
	var fs = get_editor_interface().get_resource_filesystem()
	# Enabled in a running editor, the first scan is already over and no scan may follow.
	_saw_fs_scanning = not fs.is_scanning()
	if not fs.resources_reimported.is_connected(_on_resources_reimported):
		fs.resources_reimported.connect(_on_resources_reimported)
	if not fs.resources_reimporting.is_connected(_on_resources_reimporting):
		fs.resources_reimporting.connect(_on_resources_reimporting)
	if not fs.filesystem_changed.is_connected(_on_filesystem_changed):
		fs.filesystem_changed.connect(_on_filesystem_changed)

	_reimport_manager = NexusReimportManagerScript.new(self)
	_reimport_manager.prepare_sidecars_for_first_import()
	_wrapper_builder = NexusWrapperBuilderScript.new(self)
	if NexusCommandLineImportScript.requested():
		_command_line_import = NexusCommandLineImportScript.new(self)
	_multimesh_orchestrator = MultiMeshImportOrchestratorScript.new(self)
	_asset_tools = NexusAssetToolsScript.new(_reimport_manager)
	_instance_fixup = NexusInstanceFixupScript.new()
	set_process(true)

	_register_project_settings()

	_tool_submenu = PopupMenu.new()
	_tool_submenu.id_pressed.connect(_on_tool_submenu_id_pressed)
	add_tool_submenu_item("Nexus Importer", _tool_submenu)
	_update_tool_menu_items()
	_fs_context_plugin = preload("res://addons/nexus_importer/fs_context_menu.gd").new()
	if _fs_context_plugin.has_method("set_nexus_plugin"):
		_fs_context_plugin.set_nexus_plugin(self)
	add_context_menu_plugin(EditorContextMenuPlugin.CONTEXT_SLOT_FILESYSTEM, _fs_context_plugin)
	print_rich("[color=green]Nexus Importer %s: Ready.[/color]" % _plugin_version())


func _plugin_version() -> String:
	var cfg := ConfigFile.new()
	if cfg.load(get_script().resource_path.get_base_dir().path_join("plugin.cfg")) != OK:
		return "?"
	return str(cfg.get_value("plugin", "version", "?"))


func _exit_tree():
	set_process(false)
	_set_pipeline_viewport_paused(false)
	NexusImportState.flush()
	if _fs_context_plugin:
		remove_context_menu_plugin(_fs_context_plugin)
		_fs_context_plugin = null
	remove_tool_menu_item("Nexus Importer")
	_tool_submenu = null

	var fs = get_editor_interface().get_resource_filesystem()
	if fs.resources_reimported.is_connected(_on_resources_reimported):
		fs.resources_reimported.disconnect(_on_resources_reimported)
	if fs.resources_reimporting.is_connected(_on_resources_reimporting):
		fs.resources_reimporting.disconnect(_on_resources_reimporting)
	if fs.filesystem_changed.is_connected(_on_filesystem_changed):
		fs.filesystem_changed.disconnect(_on_filesystem_changed)

	_reimport_manager = null
	_wrapper_builder = null
	_asset_tools = null
	_instance_fixup = null


func _process(_delta):
	# A reimport batch marks every file in one signal; this writes them once.
	NexusImportState.flush()
	if _reimport_manager == null or _wrapper_builder == null:
		return
	if _command_line_import != null:
		_command_line_import.tick()
	_update_pipeline_viewport_pause()
	if _reimport_manager.is_inside_import_window():
		return

	var fs = get_editor_interface().get_resource_filesystem()
	if not _editor_bootstrap_done:
		if fs.is_scanning():
			_saw_fs_scanning = true
		elif _saw_fs_scanning:
			_editor_bootstrap_done = true
			var primed := _reimport_manager.prime_nexus_import_configs()
			if primed > 0:
				print_rich(
					"[color=yellow]Nexus:[/color] Primed import config for %d glTF asset(s)."
					% primed
				)
			_try_startup_import_catchup()
		else:
			return

	_try_report_import_pipeline_finished()

	var batch_locked := NexusBatchLockScript.is_active()
	if batch_locked:
		# Close one Nexus tab per frame during batch lock to avoid stale
		# edited_scene indices (Godot 4.7+ crash on multi-tab sync close).
		if not _batch_lock_scene_guard_applied:
			var guard_result: Dictionary = (
				NexusEditorSceneGuardScript.close_one_open_nexus_asset_tab_if_any(
					get_editor_interface()
				)
			)
			if int(guard_result.get("remaining", 0)) <= 0:
				_batch_lock_scene_guard_applied = true
		_batch_lock_was_active = true
		_report_long_batch_lock()
		return
	_batch_lock_scene_guard_applied = false
	_batch_lock_since_msec = -1
	_batch_lock_reported = false

	if _batch_lock_was_active:
		_batch_lock_was_active = false
		_missed_export_check_pending = true
		_first_import_check_pending = true
		_flush_batch_deferred_imports(false)
	elif NexusBatchLockScript.has_deferred_paths():
		_flush_batch_deferred_imports(false)
	elif _first_import_check_pending and _editor_knows_exported_files(fs):
		_first_import_check_pending = false
		_flush_batch_deferred_imports(true)
	_request_full_scan_if_export_missed(fs)

	if _reimport_manager.cooldown_remaining > 0:
		_reimport_manager.cooldown_remaining -= 1
		_reimport_manager.tick_deferred_retries()
		return

	if _multimesh_scan_cooldown_frames > 0:
		_multimesh_scan_cooldown_frames -= 1

	if fs.is_scanning():
		_reimport_manager.cooldown_remaining = 3
		return

	_convert_exported_materials_if_index_changed()
	_reimport_manager.tick_deferred_retries()

	if _wrapper_builder.has_pending() or _wrapper_builder.is_busy():
		if _wrapper_builder.tick_scene_creation(_reimport_manager):
			return

	if _reimport_manager.tick_phased_reimport():
		return

	var ticked: bool = _wrapper_builder.tick_scene_creation(_reimport_manager)

	if (
		_wrapper_builder.scan_when_idle
		and not _wrapper_builder.is_busy()
		and not _wrapper_builder.has_pending()
	):
		_wrapper_builder.scan_when_idle = false
		request_composition_inherited_scene_queue()

	if ticked:
		return

	# A scan that ends inside an import makes the editor call reimport_files nested and drop what
	# the scan found.
	if _scan_needed and not _reimport_manager.import_running(fs):
		_scan_needed = false
		fs.scan()
		return

	if _instance_pass_running:
		_schedule_next_instance_pass_fixup()
		return

	# Wave2/3 only when Wave1 queues are empty (avoids empty checks every idle frame).
	if not _reimport_manager.has_pending_paths():
		_try_queue_composition_wave()
		_try_queue_multimesh_wave()
	if not _flush_deferred_mass_import_work_when_idle():
		_try_finalize_mass_import_when_idle()
	_try_start_deferred_instance_pass()
	_try_queue_pending_multimesh_inherited_scenes()
	_try_queue_pending_composition_inherited_scenes()
	_try_report_import_pipeline_finished()


# Godot 4.7 logs light culler errors and non-finite plane warnings when an editor 3D
# viewport renders while scene tabs close or reload, so they stay paused for the whole run.
# A plain editor scan does not count: a viewport paused at startup shows uninitialized memory.
func _update_pipeline_viewport_pause() -> void:
	var pipeline_running := (
		NexusBatchLockScript.is_active()
		or _reimport_manager.is_inside_import_window()
		or _instance_pass_running
		or NexusImportContextScript.is_mass_import_active()
		or _reimport_manager.is_reimport_active()
		or _reimport_manager.is_config_wave_pending()
		or _reimport_manager.has_pending_paths()
		or _wrapper_builder.is_busy()
		or _wrapper_builder.has_pending()
	)
	if pipeline_running:
		_viewport_idle_frames = 0
		_set_pipeline_viewport_paused(true)
		if NexusBatchLockScript.is_active():
			_restore_frame_rate()
		else:
			_keep_focused_frame_rate()
		return
	_viewport_idle_frames += 1
	if _viewport_idle_frames >= VIEWPORT_RESUME_IDLE_FRAMES:
		_set_pipeline_viewport_paused(false)


func _set_pipeline_viewport_paused(paused: bool) -> void:
	if paused == _pipeline_viewport_paused:
		return
	_pipeline_viewport_paused = paused
	if paused:
		_sleep_usec_before_pipeline = OS.low_processor_usage_mode_sleep_usec
		_focus_before_pipeline = _editor_has_focus()
		NexusEditorViewportGuard.push_pause(get_editor_interface())
	else:
		NexusEditorViewportGuard.pop_pause(get_editor_interface())
		_restore_frame_rate()


# An unfocused or minimized editor sleeps about 100 ms per frame, and the scene builders wait for
# frames. Godot sets the unfocused value again on every focus loss, so this runs every frame.
# While Blender exports, the editor has nothing to do and keeps its normal frame rate.
func _keep_focused_frame_rate() -> void:
	var focused_sleep: int = _editor_setting(FOCUSED_SLEEP_SETTING)
	if OS.low_processor_usage_mode_sleep_usec != focused_sleep:
		OS.low_processor_usage_mode_sleep_usec = focused_sleep


func _restore_frame_rate() -> void:
	var focused := _editor_has_focus()
	if focused == _focus_before_pipeline:
		OS.low_processor_usage_mode_sleep_usec = _sleep_usec_before_pipeline
	elif focused:
		OS.low_processor_usage_mode_sleep_usec = _editor_setting(FOCUSED_SLEEP_SETTING)
	else:
		OS.low_processor_usage_mode_sleep_usec = _editor_setting(UNFOCUSED_SLEEP_SETTING)


func _editor_has_focus() -> bool:
	return get_editor_interface().get_base_control().get_window().has_focus()


# Godot 4.7 moved the sleep settings from interface/editor/ to interface/editor/timers/.
func _editor_setting(setting: String) -> int:
	var settings := get_editor_interface().get_editor_settings()
	for prefix in ["interface/editor/timers/", "interface/editor/"]:
		if settings.has_setting(prefix + setting):
			return int(settings.get_setting(prefix + setting))
	return OS.low_processor_usage_mode_sleep_usec


func _import_system_fully_idle() -> bool:
	if _reimport_manager.is_reimport_active() or _wrapper_builder.is_busy():
		return false
	if _reimport_manager.is_config_wave_pending():
		return false
	if _reimport_manager.has_pending_paths():
		return false
	if _wrapper_builder.has_pending():
		return false
	var fs = get_editor_interface().get_resource_filesystem()
	if fs.is_scanning():
		return false
	if _reimport_manager.cooldown_remaining > 0:
		return false
	return true


func _ensure_composition_dependencies_ready(level_paths: Array[String]) -> bool:
	var queued_any := false
	for level_path in level_paths:
		if level_path.is_empty():
			continue
		var asset_ids := NexusSceneUtils.collect_asset_ids_from_gltf(level_path)
		var dep_gltfs := NexusSceneUtils.resolve_dependency_gltf_paths(asset_ids)
		for dep_gltf in dep_gltfs:
			if NexusSceneUtils.dependency_scene_ready(dep_gltf):
				continue
			if _dependency_gate_queued.has(dep_gltf):
				queued_any = true
				continue
			if _wrapper_builder.is_scene_queued(dep_gltf):
				queued_any = true
				continue
			if NexusPaths.auto_import_enabled() and NexusSceneUtils.should_create_packed_scene(dep_gltf):
				if _wrapper_builder.needs_scene_processing(dep_gltf):
					_dependency_gate_queued[dep_gltf] = true
					_wrapper_builder.queue_scene(dep_gltf)
					queued_any = true
			elif FileAccess.file_exists(dep_gltf):
				if (
					NexusPaths.auto_import_enabled()
					and not _wrapper_builder.needs_scene_processing(dep_gltf)
				):
					var scene_path := NexusSceneUtils.resolve_packed_scene_path(dep_gltf)
					if not scene_path.is_empty() and FileAccess.file_exists(scene_path):
						continue
				_dependency_gate_queued[dep_gltf] = true
				_reimport_manager.queue_paths([dep_gltf])
				queued_any = true
	if queued_any:
		return false
	for level_path in level_paths:
		if not level_path.is_empty() and not NexusSceneUtils.composition_dependencies_ready(level_path):
			return false
	return true


func _try_start_deferred_instance_pass() -> void:
	if _reimport_manager.has_deferred_mass_import_work():
		return
	if not _import_system_fully_idle():
		return
	if not NexusImportContextScript.has_levels_needing_instance_pass():
		return

	var levels := NexusImportContextScript.take_levels_needing_instance_pass()
	if not _ensure_composition_dependencies_ready(levels):
		for level_path in levels:
			if not level_path.is_empty():
				NexusImportContextScript.mark_level_needs_instance_pass(level_path)
		return

	_dependency_gate_queued.clear()
	_instance_pass_running = true
	NexusImportContextScript.start_instance_pass(levels)
	print_rich(
		"[color=cyan]Nexus:[/color] Starting deferred instancing pass for %d composition glTF(s)."
		% levels.size()
	)
	_schedule_next_instance_pass_fixup()


func _try_queue_composition_wave() -> void:
	if _reimport_manager == null:
		return
	if not _reimport_manager.has_deferred_composition_paths():
		return
	if not _import_system_fully_idle():
		return
	if _reimport_manager.has_deferred_mass_import_work():
		return
	_reimport_manager.try_queue_composition_wave()


func _try_queue_multimesh_wave() -> void:
	if _reimport_manager == null:
		return
	if not _reimport_manager.has_deferred_multimesh_paths():
		return
	if not _import_system_fully_idle():
		return
	if _reimport_manager.has_deferred_mass_import_work():
		return
	_reimport_manager.try_queue_multimesh_wave()


func request_multimesh_wave() -> void:
	call_deferred("_try_queue_multimesh_wave")


func defer_multimesh_manifest_reimport(gltf_path: String) -> void:
	if _reimport_manager == null or gltf_path.is_empty():
		return
	_reimport_manager.seed_deferred_multimesh_paths([gltf_path])
	request_multimesh_wave()


func reimport_multimesh_manifest(gltf_path: String) -> void:
	if _reimport_manager == null or gltf_path.is_empty():
		return
	_reimport_manager.queue_multimesh_manifest_reimport(gltf_path)


func _schedule_next_instance_pass_fixup() -> void:
	if not _instance_pass_running:
		return
	if not _import_system_fully_idle():
		return

	var next := NexusImportContextScript.next_instance_pass_target()
	if next.is_empty():
		_finish_instance_pass()
		return

	var preflight := NexusSceneUtils.can_run_instance_pass_for_level(next)
	if not preflight.get("ok", false):
		push_warning(
			"Nexus: Skipping instance pass for %s (%s)."
			% [next.get_file(), str(preflight.get("reason", "preflight failed"))]
		)
		NexusImportContextScript.skip_instance_pass_level(next, str(preflight.get("reason", "")))
		NexusImportContextScript.complete_current_instance_pass()
		call_deferred("_schedule_next_instance_pass_fixup")
		return

	if not NexusSceneUtils.composition_dependencies_ready(next):
		_ensure_composition_dependencies_ready([next])
		return

	print_rich(
		"[color=cyan]Nexus:[/color] Instance pass reimport: %s (%d remaining)"
		% [next.get_file(), NexusImportContextScript.instance_pass_remaining()]
	)
	_run_instance_pass_fixup(next)


func _run_instance_pass_fixup(gltf_path: String) -> void:
	if _reimport_manager == null:
		return
	NexusImportContextScript.set_mass_import_active(false)
	_reimport_manager.queue_paths([gltf_path])


func _finish_instance_pass() -> void:
	if not _instance_pass_running:
		return
	_instance_pass_running = false
	NexusImportContextScript.cancel_instance_pass()
	NexusImportContextScript.set_mass_import_active(false)
	print_rich("[color=cyan]Nexus:[/color] Deferred instancing pass finished.")
	_queue_post_instance_pass_fixup()


func _try_report_import_pipeline_finished() -> void:
	if not NexusImportContextScript.is_pipeline_completion_pending():
		return
	if _instance_pass_running:
		return
	if NexusImportContextScript.has_levels_needing_instance_pass():
		return
	if not _import_system_fully_idle():
		return
	var scene_blocks := _reimport_manager.has_pipeline_completion_blockers(_wrapper_builder)
	if scene_blocks:
		return
	if _composition_scene_queue_pending or _multimesh_scene_queue_pending:
		return
	if NexusImportContextScript.try_emit_import_finished(true, false):
		print_rich("[color=green]Nexus:[/color] Import finished.")


func _flush_deferred_mass_import_work_when_idle() -> bool:
	if not _import_system_fully_idle() or _reimport_manager.has_pending_paths():
		return false
	if not _reimport_manager.has_deferred_mass_import_work():
		return false
	_reimport_manager.flush_mass_import_post_processing(_wrapper_builder)
	return true


func _try_finalize_mass_import_when_idle() -> void:
	if not NexusImportContextScript.is_mass_import_active():
		return
	if not _import_system_fully_idle():
		return
	if _reimport_manager.has_pending_paths():
		return
	if _reimport_manager.has_deferred_composition_paths():
		_try_queue_composition_wave()
		return
	if _reimport_manager.has_deferred_multimesh_paths():
		_try_queue_multimesh_wave()
		return
	if NexusImportContextScript.has_levels_needing_instance_pass():
		return
	_composition_scene_queue_pending = false
	_multimesh_scene_queue_pending = false
	NexusImportContextScript.set_mass_import_active(false)


func _on_filesystem_changed() -> void:
	_first_import_check_pending = true
	_convert_exported_materials()


func _convert_exported_materials_if_index_changed() -> void:
	var index_path := NexusPaths.material_index_path()
	var mtime := -1
	if FileAccess.file_exists(index_path):
		mtime = FileAccess.get_modified_time(index_path)
	if mtime == _material_index_mtime:
		return
	_convert_exported_materials()


func _convert_exported_materials() -> void:
	# Leaves the index mtime unrecorded, so the conversion runs once the lock is gone.
	if _material_convert_busy or NexusBatchLockScript.is_active():
		return
	var fs := get_editor_interface().get_resource_filesystem()
	if fs.is_scanning():
		return
	_material_convert_busy = true
	var processor := MaterialProcessorScript.new()
	processor.convert_exported_materials()
	_material_convert_busy = false
	if _reimport_manager != null:
		_reimport_manager.queue_coverage_texture_reimport()
	var index_path := NexusPaths.material_index_path()
	if FileAccess.file_exists(index_path):
		_material_index_mtime = FileAccess.get_modified_time(index_path)
	else:
		_material_index_mtime = -1


func _on_resources_reimporting(_resources: PackedStringArray):
	if _reimport_manager == null:
		return
	# Godot reimports textures it detects as used in 3D inside a running import; that nested pair
	# must not touch the outer batch.
	if _reimport_manager.enter_import_window():
		return
	var gltf_paths := _collect_gltf_paths_from_resources(_resources)
	if not gltf_paths.is_empty() and _editor_bootstrap_done and not is_wrapper_builder_busy():
		NexusEditorSceneGuardScript.close_raw_gltf_tabs_before_engine_reload(
			get_editor_interface(), gltf_paths
		)
	if NexusImportContextScript.is_instance_pass_active():
		return
	if NexusImportContextScript.is_composition_resolution_reimport():
		# Keep abort gate in sync: resources_reimported must see resolution mode.
		_fs_comp_resolution_reimport_active = true
		NexusImportContextScript.set_mass_import_active(false)
		_reimport_manager.on_resources_reimporting(_resources)
		return
	if (
		_reimport_manager.is_composition_wave_active()
		or NexusImportContextScript.is_multimesh_wave_active()
	):
		# Mark in-progress for this reimport_files call only. Wave-hold flags
		# must not stay in is_reimport_active() or packed-scene creation stalls.
		_reimport_manager.on_resources_reimporting(_resources)
		return
	if _resources_include_multimesh_manifest(_resources):
		NexusImportContextScript.set_mass_import_active(false)
		_reimport_manager.on_resources_reimporting(_resources)
		return
	if _batch_is_composition_fs_reimport(gltf_paths):
		_fs_comp_resolution_reimport_active = true
		NexusImportContextScript.set_composition_resolution_reimport(true)
		NexusImportContextScript.set_mass_import_active(false)
		_reimport_manager.on_resources_reimporting(_resources)
		return
	NexusImportContextScript.set_mass_import_active(true)
	_reimport_manager.on_resources_reimporting(_resources)


func _batch_is_composition_fs_reimport(gltf_paths: Array) -> bool:
	var batch_set: Dictionary = {}
	var has_composition := false
	for path in gltf_paths:
		if path.is_empty():
			continue
		batch_set[path] = true
		if NexusSceneUtils.is_composition_gltf(path):
			has_composition = true
	if not has_composition:
		return false
	for path in batch_set.keys():
		if not NexusSceneUtils.is_composition_gltf(path):
			continue
		var asset_ids := NexusSceneUtils.collect_composition_dependency_asset_ids(path)
		var dep_paths := NexusSceneUtils.resolve_dependency_gltf_paths(asset_ids)
		for dep in dep_paths:
			if batch_set.has(dep):
				return false
	return true


func _resources_include_multimesh_manifest(resources: PackedStringArray) -> bool:
	for resource in resources:
		if resource.is_empty():
			continue
		var ext := resource.get_extension().to_lower()
		if ext != "gltf" and ext != "glb":
			continue
		if NexusMultiMeshUtils.is_multimesh_manifest(resource):
			return true
	return false


func _collect_gltf_paths_from_resources(resources: PackedStringArray) -> Array:
	var gltf_paths: Array = []
	for resource in resources:
		if resource.is_empty():
			continue
		var ext := resource.get_extension().to_lower()
		if ext == "gltf" or ext == "glb":
			gltf_paths.append(resource)
	return gltf_paths


func _on_resources_reimported(resources: PackedStringArray):
	if _reimport_manager == null:
		return
	var outer_import_running := _reimport_manager.leave_import_window()
	if outer_import_running or _wrapper_builder == null:
		return
	var was_composition_resolution := _fs_comp_resolution_reimport_active
	if _fs_comp_resolution_reimport_active:
		_fs_comp_resolution_reimport_active = false
		NexusImportContextScript.set_composition_resolution_reimport(false)
	for resource in resources:
		if NexusMultiMeshUtils.is_multimesh_manifest(resource):
			NexusMultiMeshUtils.invalidate_multimesh_pipeline_cache(resource)
		elif (
			not was_composition_resolution
			and NexusSceneUtils.is_composition_gltf(resource)
		):
			_wrapper_builder.clear_inherited_abort(resource)
	if not _editor_bootstrap_done:
		_reimport_manager.finish_reimport_signal()
		return
	if _reimport_manager.on_resources_reimported(
		resources,
		_wrapper_builder,
		func(wants_scan: bool): _scan_needed = wants_scan
	):
		_show_nexus_notification("Nexus: Import complete", EditorToaster.SEVERITY_INFO)

	_queue_indexed_dependents_for_reimported(resources)

	if _instance_pass_running and NexusImportContextScript.resources_include_current_instance_pass_target(
		resources
	):
		NexusImportContextScript.complete_current_instance_pass()
		_reimport_manager.cooldown_remaining = INSTANCE_PASS_COOLDOWN_FRAMES
		call_deferred("_schedule_next_instance_pass_fixup")


func _nexus_apply_deferred_config_writes():
	if _reimport_manager == null:
		return
	_reimport_manager.apply_deferred_config_writes()


func _nexus_flush_pending_reimport_queue(just_reimported: Array):
	if _reimport_manager == null:
		return
	_reimport_manager.flush_pending_reimport_queue(just_reimported)


# Untyped: call_deferred cannot convert an untyped Array to Array[Node].
func _nexus_restore_selection(nodes: Array):
	var selection = get_editor_interface().get_selection()
	for node in nodes:
		if is_instance_valid(node) and node.is_inside_tree():
			selection.add_node(node)


# A held-back glTF is released only once the editor has imported every texture of the export.
func _editor_knows_exported_files(fs: EditorFileSystem) -> bool:
	return not fs.is_scanning() and not _scan_needed and not _missed_export_check_pending


func _flush_batch_deferred_imports(include_first_imports: bool) -> void:
	if _reimport_manager == null:
		return
	if not _editor_bootstrap_done:
		return
	var phased: Dictionary = NexusBatchLockScript.take_deferred_phased()
	var textures: Array = phased.get("textures", [])
	var gltfs: Array = phased.get("gltfs", [])
	if include_first_imports:
		_add_first_import_work(textures, gltfs)
	else:
		gltfs = gltfs.filter(func(path): return not NexusFirstImport.waits_for_first_import(path))
	if textures.is_empty() and gltfs.is_empty():
		return
	print_rich(
		"[color=cyan]Nexus:[/color] Batch export finished; reimporting %d deferred resource(s)."
		% (textures.size() + gltfs.size())
	)
	NexusImportContextScript.set_mass_import_active(true)
	_reimport_manager.queue_phased_reimport_from_gltf_paths(textures, gltfs)
	request_composition_inherited_scene_queue()
	request_multimesh_inherited_scene_queue()


# Held-back glTFs join the ordered reimport together with every texture the editor has not imported
# yet: imported before its textures, a glTF logs each of them as failed to load.
func _add_first_import_work(textures: Array, gltfs: Array) -> void:
	var held: Array[String] = []
	var known_textures: Array[String] = []
	var fs := get_editor_interface().get_resource_filesystem()
	_collect_first_import_files(fs.get_filesystem(), held, known_textures)
	var waiting: Array[String] = []
	for gltf_path in held:
		if gltf_path not in gltfs and not _reimport_manager.is_gltf_queued(gltf_path):
			waiting.append(gltf_path)
	if waiting.is_empty():
		return
	if not _material_textures_listed(fs):
		_first_import_check_pending = true
		return
	_first_import_rescans = 0
	for texture_path in known_textures:
		if texture_path not in textures and NexusFirstImport.texture_import_pending(texture_path):
			textures.append(texture_path)
	gltfs.append_array(waiting)


# Only textures in the editor's file list join the texture wave, and a file written in the same
# second as its folder can stay out of that list until a full scan.
func _material_textures_listed(fs: EditorFileSystem) -> bool:
	for texture_path in NexusFirstImport.exported_material_texture_paths():
		if not FileAccess.file_exists(texture_path):
			continue
		if not NexusFirstImport.texture_import_pending(texture_path):
			continue
		var dir := fs.get_filesystem_path(texture_path.get_base_dir())
		if dir != null and dir.find_file_index(texture_path.get_file()) != -1:
			continue
		if _first_import_rescans >= MAX_FIRST_IMPORT_RESCANS:
			push_warning(
				"Nexus: '%s' is still missing from the editor's file list; importing the held glTFs anyway."
				% texture_path
			)
			return true
		_first_import_rescans += 1
		print_rich(
			"[color=cyan]Nexus:[/color] '%s' is missing from the editor's file list; rescanning the project."
			% texture_path.get_file()
		)
		_scan_needed = true
		return false
	return true


func _collect_first_import_files(
	dir: EditorFileSystemDirectory, gltfs: Array[String], textures: Array[String]
) -> void:
	if dir == null:
		return
	for i in dir.get_file_count():
		var path := dir.get_file_path(i)
		if path.get_extension().to_lower() in NexusFirstImport.TEXTURE_EXTENSIONS:
			textures.append(path)
		elif (
			NexusUtils.is_gltf_container_path(path)
			and dir.get_file_type(i) != &"PackedScene"
			and NexusFirstImport.waits_for_first_import(path)
		):
			gltfs.append(path)
	for i in dir.get_subdir_count():
		_collect_first_import_files(dir.get_subdir(i), gltfs, textures)


# The editor's source rescan skips a folder whose mtime, in whole seconds, did not change, so a
# file written in the same second as its folder can stay unknown. Only a full scan finds it.
func _request_full_scan_if_export_missed(fs: EditorFileSystem) -> void:
	if not _missed_export_check_pending or fs.is_scanning():
		return
	_missed_export_check_pending = false
	for gltf_path in _reimport_manager.indexed_gltf_paths_on_disk():
		var dir := fs.get_filesystem_path(gltf_path.get_base_dir())
		if dir != null and dir.find_file_index(gltf_path.get_file()) != -1:
			continue
		print_rich(
			"[color=cyan]Nexus:[/color] '%s' is missing from the editor's file list; rescanning the project."
			% gltf_path.get_file()
		)
		_scan_needed = true
		return


func _queue_post_instance_pass_fixup() -> void:
	if _reimport_manager == null or _wrapper_builder == null:
		return
	var paths := NexusImportContextScript.take_instance_pass_completed_paths()
	var queued := _reimport_manager.queue_wrapper_fixup_for_paths(paths, _wrapper_builder)
	var composition_queued := _reimport_manager.queue_composition_inherited_scenes_from_index(
		_wrapper_builder
	)
	if queued > 0:
		print_rich(
			"[color=cyan]Nexus:[/color] Queued %d wrapper/inherited scene(s) after instance pass."
			% queued
		)
	if composition_queued > 0:
		print_rich(
			"[color=cyan]Nexus:[/color] Queued %d composition inherited scene(s) after instance pass."
			% composition_queued
		)


func request_composition_inherited_scene_queue() -> void:
	_composition_scene_queue_pending = true


func request_multimesh_inherited_scene_queue() -> void:
	_multimesh_scene_queue_pending = true


func ensure_multimesh_gltf_cache_ready_async(gltf_path: String) -> bool:
	if _reimport_manager == null or gltf_path.is_empty():
		return false
	if not NexusMultiMeshUtils.is_multimesh_manifest(gltf_path):
		return false

	const MAX_ATTEMPTS := NexusImportContextScript.MAX_MULTIMESH_REIMPORT_RETRIES
	for attempt in range(MAX_ATTEMPTS):
		if NexusMultiMeshUtils.multimesh_manifest_import_complete(gltf_path):
			return true

		var sources_ready := NexusMultiMeshUtils.multimesh_sources_ready(gltf_path)
		if not sources_ready.get("ok", false):
			await _reimport_multimesh_source_dependencies(gltf_path)

		if (
			not _reimport_manager.was_recently_reimported(gltf_path)
			and NexusImportConfig.nexus_import_config_needs_fix(gltf_path)
		):
			_reimport_manager.fix_import_config_if_needed(gltf_path, true)
		await _reimport_gltf_and_wait(gltf_path)
		await _wait_for_import_idle()
		NexusMultiMeshUtils.invalidate_multimesh_pipeline_cache(gltf_path)
		ResourceLoader.load(gltf_path, "", ResourceLoader.CACHE_MODE_REPLACE)

	if NexusMultiMeshUtils.multimesh_manifest_import_complete(gltf_path):
		return true

	var stage_info := NexusMultiMeshUtils.multimesh_pipeline_stage(gltf_path)
	push_error(
		"Nexus MultiMesh: Import cache not ready for '%s' after %d attempts (stage=%s: %s)."
		% [
			gltf_path.get_file(),
			MAX_ATTEMPTS,
			str(stage_info.get("stage", "?")),
			str(stage_info.get("reason", "")),
		]
	)
	return false


func handle_multimesh_inherited_failure(gltf_path: String, reason: String) -> void:
	if _multimesh_orchestrator == null or _reimport_manager == null:
		return
	_multimesh_orchestrator.handle_inherited_failure(gltf_path, _reimport_manager, reason)


func on_multimesh_wave_batch_finished(
	resources: PackedStringArray, wrapper_builder: NexusWrapperBuilder
) -> void:
	if _multimesh_orchestrator == null or _reimport_manager == null:
		return
	var queued := _multimesh_orchestrator.on_manifest_reimport_done(
		resources, _reimport_manager, wrapper_builder
	)
	if queued > 0:
		print_rich(
			"[color=cyan]Nexus:[/color] Queued %d MultiMesh inherited scene(s) after manifest wave."
			% queued
		)


func _wait_for_import_idle() -> void:
	const MAX_WAIT_FRAMES := 1800
	var wait := 0
	var fs = get_editor_interface().get_resource_filesystem()
	while wait < MAX_WAIT_FRAMES:
		await get_tree().process_frame
		if (
			not _reimport_manager.is_reimport_active()
			and not _reimport_manager.has_pending_paths()
			and not fs.is_scanning()
			and _reimport_manager.cooldown_remaining <= 0
		):
			break
		wait += 1


func ensure_nexus_gltf_imported_async(gltf_path: String) -> bool:
	if _reimport_manager == null or gltf_path.is_empty():
		return false

	if not NexusMultiMeshUtils.is_multimesh_manifest(gltf_path):
		if _reimport_manager.was_recently_reimported(gltf_path):
			if _recent_reimport_allows_skip(gltf_path):
				return ResourceLoader.exists(gltf_path)
		var needs_reimport := NexusSceneUtils.gltf_needs_reimport(gltf_path)
		if NexusImportConfig.nexus_import_config_needs_fix(gltf_path):
			if _reimport_manager.fix_import_config_if_needed(gltf_path, true):
				needs_reimport = true
		if not needs_reimport:
			return true
		var composition_resolution := NexusSceneUtils.is_composition_gltf(gltf_path)
		if composition_resolution:
			NexusImportContextScript.set_composition_resolution_reimport(true)
			NexusImportContextScript.set_mass_import_active(false)
		await _reimport_gltf_and_wait(gltf_path)
		if composition_resolution:
			NexusImportContextScript.set_composition_resolution_reimport(false)
		return ResourceLoader.exists(gltf_path)

	return await ensure_multimesh_gltf_cache_ready_async(gltf_path)


func _recent_reimport_allows_skip(gltf_path: String) -> bool:
	if not NexusSceneUtils.should_create_packed_scene(gltf_path):
		return true
	var scene_style := NexusSceneUtils.preferred_scene_style_for_gltf(gltf_path)
	if scene_style == NexusPaths.SCENE_STYLE_DISABLED:
		return true
	var tscn_path := NexusPaths.scene_path_for(gltf_path, scene_style)
	if not FileAccess.file_exists(tscn_path):
		# Wrapper not built yet; glTF import itself is fresh enough.
		return true
	return NexusSceneCompleteness.scene_is_complete(gltf_path, tscn_path)


func request_composition_instance_resolution_reimport(gltf_path: String) -> void:
	if _reimport_manager == null or gltf_path.is_empty():
		return
	if not NexusSceneUtils.is_composition_gltf(gltf_path):
		return
	# Never call reimport_files here - Godot forbids nesting inside an active reimport.
	# Clear resolution flags only from resources_reimported (or fallback below).
	NexusImportContextScript.set_composition_resolution_reimport(true)
	_fs_comp_resolution_reimport_active = true
	NexusImportContextScript.set_mass_import_active(false)
	_reimport_manager.queue_paths([gltf_path])
	await _wait_for_import_idle()
	# Safety: if the reimport signal never ran, do not leave resolution sticky.
	if _fs_comp_resolution_reimport_active:
		_fs_comp_resolution_reimport_active = false
		NexusImportContextScript.set_composition_resolution_reimport(false)


func _reimport_gltf_and_wait(gltf_path: String) -> void:
	if _reimport_manager == null:
		return
	if NexusMultiMeshUtils.is_multimesh_manifest(gltf_path):
		_reimport_manager.queue_multimesh_manifest_reimport(gltf_path)
	else:
		_reimport_manager.queue_paths([gltf_path])
	await _wait_for_import_idle()


func _reimport_multimesh_source_dependencies(manifest_gltf_path: String) -> void:
	var asset_ids := NexusMultiMeshUtils.collect_multimesh_manifest_source_asset_ids(manifest_gltf_path)
	var dep_gltfs := NexusSceneUtils.resolve_dependency_gltf_paths(asset_ids)
	if dep_gltfs.is_empty():
		return
	if _reimport_manager == null:
		return
	_reimport_manager.queue_paths(dep_gltfs)
	await _wait_for_import_idle()


func _queue_indexed_dependents_for_reimported(resources: PackedStringArray) -> void:
	if _reimport_manager == null:
		return
	if NexusBatchLockScript.is_active():
		return
	var gltf_paths := _collect_gltf_paths_from_resources(resources)
	if gltf_paths.is_empty():
		return
	var added := _reimport_manager.queue_indexed_dependents_for_changed(
		gltf_paths, _wrapper_builder
	)
	if added > 0:
		request_composition_wave()
		request_multimesh_inherited_scene_queue()


func request_composition_wave() -> void:
	call_deferred("_try_queue_composition_wave")


func notify_scene_file_written() -> void:
	pass


func _try_queue_pending_multimesh_inherited_scenes() -> void:
	if not _multimesh_scene_queue_pending:
		return
	if NexusImportContextScript.is_multimesh_post_import_active():
		return
	if _multimesh_scan_cooldown_frames > 0:
		return
	if _reimport_manager == null or _wrapper_builder == null:
		return
	# The wave check parses every deferred manifest: keep it behind the cheap idle check.
	if not _import_system_fully_idle():
		return
	if _reimport_manager.deferred_multimesh_wave_blocks_inherited_queue():
		return
	var queued := 0
	if _multimesh_orchestrator != null:
		queued = _multimesh_orchestrator.advance_pending_from_index(
			_wrapper_builder, _reimport_manager
		)
	_multimesh_scan_cooldown_frames = 60
	_multimesh_scene_queue_pending = false
	if _wrapper_builder.has_pending() or _wrapper_builder.is_busy():
		return
	if queued > 0:
		print_rich(
			"[color=cyan]Nexus:[/color] Queued %d MultiMesh inherited scene(s) after reimport."
			% queued
		)


func _try_queue_pending_composition_inherited_scenes() -> void:
	if not _composition_scene_queue_pending:
		return
	if _reimport_manager == null or _wrapper_builder == null:
		return
	if not _import_system_fully_idle():
		return
	if _reimport_manager.deferred_composition_wave_blocks_inherited_queue():
		return
	if _reimport_manager.deferred_multimesh_wave_blocks_inherited_queue():
		return
	var queued := _reimport_manager.queue_composition_inherited_scenes_from_index(_wrapper_builder)
	_composition_scene_queue_pending = false
	if queued > 0:
		print_rich(
			"[color=cyan]Nexus:[/color] Queued %d composition inherited scene(s) after reimport."
			% queued
		)


func _apply_stale_catchup(reason: String) -> void:
	var stale := _reimport_manager.collect_startup_stale_paths()
	var gltf_paths: Array = stale.get("gltf_paths", [])
	if gltf_paths.is_empty():
		return
	print_rich(
		"[color=cyan]Nexus:[/color] %s catch-up: reimporting %d stale indexed glTF(s)."
		% [reason, gltf_paths.size()]
	)
	_reimport_manager.apply_stale_catchup(stale, _wrapper_builder, false)
	if reason != "Startup":
		request_multimesh_inherited_scene_queue()
		request_composition_inherited_scene_queue()


func _clear_stale_import_session_flags() -> void:
	_composition_scene_queue_pending = false
	_multimesh_scene_queue_pending = false
	if _reimport_manager == null:
		return
	if (
		_reimport_manager.has_pending_paths()
		or _reimport_manager.has_deferred_mass_import_work()
		or _reimport_manager.has_deferred_composition_paths()
		or _reimport_manager.has_deferred_multimesh_paths()
	):
		return
	if _wrapper_builder != null and (_wrapper_builder.has_pending() or _wrapper_builder.is_busy()):
		return
	if NexusImportContextScript.is_mass_import_active():
		NexusImportContextScript.set_mass_import_active(false)


func _try_startup_import_catchup() -> void:
	if _startup_catchup_done:
		return
	_startup_catchup_done = true
	if not NexusPaths.auto_import_enabled():
		return
	if _reimport_manager == null or _wrapper_builder == null:
		return
	if NexusBatchLockScript.is_active():
		return
	_clear_stale_import_session_flags()
	var stale := _reimport_manager.collect_startup_stale_paths()
	var gltf_paths: Array = stale.get("gltf_paths", [])
	if gltf_paths.is_empty():
		return
	_apply_stale_catchup("Startup")


func _report_long_batch_lock() -> void:
	var now := Time.get_ticks_msec()
	if _batch_lock_since_msec < 0:
		_batch_lock_since_msec = now
	if _batch_lock_reported or now - _batch_lock_since_msec < BATCH_LOCK_REPORT_MSEC:
		return
	_batch_lock_reported = true
	var message := "Importer waits for the Blender batch export to finish."
	print_rich("[color=cyan]Nexus:[/color] %s" % message)
	_show_nexus_notification("Nexus: " + message, EditorToaster.SEVERITY_INFO)


func _show_nexus_notification(message: String, severity: int = 0) -> void:
	if not get_editor_interface().has_method("get_editor_toaster"):
		return
	var toaster = get_editor_interface().get_editor_toaster()
	if toaster and toaster.has_method("push_toast"):
		toaster.push_toast(message, severity)


## Names of the import work still open; empty once the editor finished every Nexus queue.
func pipeline_busy_reasons() -> PackedStringArray:
	var busy: PackedStringArray = []
	if _reimport_manager == null or _wrapper_builder == null:
		busy.append("plugin_not_ready")
		return busy
	var checks := {
		"bootstrap_pending": not _editor_bootstrap_done,
		"fs_scanning": get_editor_interface().get_resource_filesystem().is_scanning(),
		"import_system_busy": not _import_system_fully_idle(),
		"instance_pass_running": _instance_pass_running,
		"composition_queue_pending": _composition_scene_queue_pending,
		"multimesh_queue_pending": _multimesh_scene_queue_pending,
		"scan_needed": _scan_needed,
		"mass_import_active": NexusImportContextScript.is_mass_import_active(),
		"pipeline_completion_pending": NexusImportContextScript.is_pipeline_completion_pending(),
		"levels_needing_instance_pass": NexusImportContextScript.has_levels_needing_instance_pass(),
		"batch_lock_active": NexusBatchLockScript.is_active(),
		"batch_deferred_paths": NexusBatchLockScript.has_deferred_paths(),
		"wrapper_pending": _wrapper_builder.has_pending(),
		"wrapper_busy": _wrapper_builder.is_busy(),
		"reimport_pending_paths": _reimport_manager.has_pending_paths(),
		"reimport_active": _reimport_manager.is_reimport_active(),
	}
	for reason in checks:
		if checks[reason]:
			busy.append(reason)
	return busy


func is_wrapper_builder_busy() -> bool:
	return _wrapper_builder != null and _wrapper_builder.is_busy()


func queue_scene_creation(gltf_path: String, scene_type: String) -> void:
	if gltf_path.is_empty() or scene_type.is_empty():
		return
	if scene_type != NexusPaths.SCENE_STYLE_WRAPPER and scene_type != NexusPaths.SCENE_STYLE_INHERITED:
		return
	if not FileAccess.file_exists(gltf_path):
		push_warning("Nexus: glTF/GLB not found: %s" % gltf_path)
		return
	_wrapper_builder.queue_scene(gltf_path, scene_type)


func queue_scene_creation_for_folder(folder_path: String, scene_type: String) -> int:
	return _wrapper_builder.queue_scenes_in_folder(folder_path, scene_type)


func _register_project_settings() -> void:
	var needs_save := false
	if not ProjectSettings.has_setting(NexusPaths.SETTING_AUTO_IMPORT):
		ProjectSettings.set_setting(NexusPaths.SETTING_AUTO_IMPORT, true)
		ProjectSettings.set_initial_value(NexusPaths.SETTING_AUTO_IMPORT, true)
		needs_save = true
	if not ProjectSettings.has_setting(NexusPaths.SETTING_ASSET_INDEX):
		ProjectSettings.set_setting(NexusPaths.SETTING_ASSET_INDEX, "res://asset_index.json")
		ProjectSettings.set_initial_value(NexusPaths.SETTING_ASSET_INDEX, "res://asset_index.json")
		needs_save = true
	if not ProjectSettings.has_setting(NexusPaths.SETTING_MATERIAL_INDEX):
		ProjectSettings.set_setting(NexusPaths.SETTING_MATERIAL_INDEX, "res://material_index.json")
		ProjectSettings.set_initial_value(NexusPaths.SETTING_MATERIAL_INDEX, "res://material_index.json")
		needs_save = true
	if needs_save:
		ProjectSettings.save()


func _on_tool_submenu_id_pressed(id: int) -> void:
	match id:
		MENU_ID_IMPORT_MODE:
			_toggle_import_mode()
		MENU_ID_REIMPORT_ASSETS:
			_asset_tools.reimport_from_index()
			request_composition_inherited_scene_queue()
		MENU_ID_ASSET_SANITIZATION:
			_asset_tools.sanitize_orphaned_assets()
		MENU_ID_MATERIAL_SANITIZATION:
			_asset_tools.sanitize_orphaned_materials()


func _toggle_import_mode():
	var current = NexusPaths.auto_import_enabled()
	ProjectSettings.set_setting(NexusPaths.SETTING_AUTO_IMPORT, not current)
	ProjectSettings.save()
	_update_tool_menu_items()


func _update_tool_menu_items() -> void:
	if not _tool_submenu:
		return
	_tool_submenu.clear()
	var is_auto = NexusPaths.auto_import_enabled()
	_tool_submenu.add_item("Import Mode (Auto)" if is_auto else "Import Mode (Manual)", MENU_ID_IMPORT_MODE)
	_tool_submenu.set_item_tooltip(
		-1,
		"Toggle automatic post-processing. When Auto: config updates and scene creation run on import. When Manual: run tools explicitly."
	)
	_tool_submenu.add_separator()
	_tool_submenu.add_item("Reimport Assets", MENU_ID_REIMPORT_ASSETS)
	_tool_submenu.set_item_tooltip(
		-1,
		"Read asset_index.json and reimport all glTF/GLB files that exist at their expected paths. Skips missing assets with a warning."
	)
	_tool_submenu.add_item("Asset Sanitization", MENU_ID_ASSET_SANITIZATION)
	_tool_submenu.set_item_tooltip(
		-1,
		"Remove asset_index.json entries whose glTF/GLB files no longer exist. Cleans orphaned index entries."
	)
	_tool_submenu.add_item("Material Sanitization", MENU_ID_MATERIAL_SANITIZATION)
	_tool_submenu.set_item_tooltip(
		-1,
		"Remove material_index.json entries whose .tres files no longer exist. Cleans orphaned index entries."
	)
