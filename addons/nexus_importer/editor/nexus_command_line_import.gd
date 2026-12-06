extends RefCounted

## Lets `godot --headless --editor --path <project> -- --nexus-import` import the project and quit.

const IMPORT_ARG := "--nexus-import"
const TIMEOUT_ARG_PREFIX := "--nexus-import-timeout="
const DEFAULT_TIMEOUT_SEC := 1800
# The pipeline queues follow-up work a few frames after it looks idle; wait that out.
const IDLE_STABLE_MSEC := 3000

var _plugin: EditorPlugin
var _started_msec := Time.get_ticks_msec()
var _idle_since_msec := -1
var _timeout_msec := DEFAULT_TIMEOUT_SEC * 1000
var _finished := false


static func requested() -> bool:
	return IMPORT_ARG in OS.get_cmdline_user_args()


func _init(plugin: EditorPlugin) -> void:
	_plugin = plugin
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with(TIMEOUT_ARG_PREFIX):
			_timeout_msec = int(arg.trim_prefix(TIMEOUT_ARG_PREFIX)) * 1000
	print("Nexus: Command-line import started.")


func tick() -> void:
	if _finished:
		return
	var now := Time.get_ticks_msec()
	var busy: PackedStringArray = _plugin.pipeline_busy_reasons()
	if not busy.is_empty():
		_idle_since_msec = -1
		if now - _started_msec > _timeout_msec:
			push_error("Nexus: Command-line import timed out; still busy: %s." % ", ".join(busy))
			_quit(1)
		return
	if _idle_since_msec < 0:
		_idle_since_msec = now
	if now - _idle_since_msec < IDLE_STABLE_MSEC:
		return
	print("Nexus: Command-line import finished after %ds." % ((now - _started_msec) / 1000))
	_quit(0)


func _quit(exit_code: int) -> void:
	_finished = true
	NexusImportState.flush()
	_plugin.get_tree().quit(exit_code)
