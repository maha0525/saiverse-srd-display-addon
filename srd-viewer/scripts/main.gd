extends Node3D
## SAIVerse Spatial Reality Display (ELF-MN1) Room View Mirror Viewer.
## Godot 4.8 + Direct3D 12 + Sony OpenXR Runtime.
## Stereoscopic off-axis frustum approach adapted from YamaguchiAHI/elf-mn1-godot-sample (MIT).

const RuntimeVrmLoader := preload("res://scripts/runtime_vrm_loader.gd")
const VrmRigController := preload("res://scripts/vrm_rig_controller.gd")
const LiveMirrorClient := preload("res://scripts/live_mirror_client.gd")
const RoomBackground := preload("res://scripts/room_background.gd")
const AcrylicStandCard := preload("res://scripts/acrylic_stand_card.gd")

const TILT := deg_to_rad(25.0)
const PANEL := Vector2(0.06804, 0.13608)
const RUNTIME_TO_METRES := 0.1
const NEAR := 0.01
const FAR := 10.0
const SHEET_LAYER := 20

const STAGE_Z := -0.022
const PEDESTAL_HEIGHT := 0.0028
const DEFAULT_TARGET_HEIGHT_M := 0.112
const MAX_VRM_CACHE := 3
const SETTINGS_PATH := "user://srd_viewer_settings.json"
const RESTART_EXIT_CODE := 42
const XR_LOST_RESTART_SEC := 1.5
const XR_INIT_RETRY_SEC := 3.0

var _along := Vector3(0.0, cos(TILT), -sin(TILT))
var _out := Vector3(0.0, sin(TILT), cos(TILT))
var _middle := _along * PANEL.y * 0.5

var _xr: XRInterface
var _origin: XROrigin3D
var _eye_cameras: Array[Camera3D] = []
var _preview_camera: Camera3D = null
var _eyes: Array[Vector3] = [
	_middle + _out * 0.4 + Vector3.LEFT * 0.032,
	_middle + _out * 0.4 + Vector3.RIGHT * 0.032,
]

var _world_env: WorldEnvironment
var _key_light: DirectionalLight3D
var _stage_pivot: Node3D
var _pedestal: MeshInstance3D
var _avatar_holder: Node3D
var _background: Node3D
var _stand_card: Node3D
var _status_label: Label3D
var _mirror_client: Node

# Persistent user display adjustments
var _zoom_factor := 1.0
var _z_offset := 0.0
var _y_offset := 0.0
var _yaw_rad := 0.0
var _light_preset := 2
var _bg_enabled := true
var _eye_contact_enabled := true
var _settings_dirty := false
var _settings_save_timer := 0.0

# Active persona & VRM LRU cache
# key: "path|version" -> { "node": Node3D, "rig": VrmRigController }
var _vrm_cache := {}
var _vrm_lru: Array[String] = []
var _active_vrm_key := ""
var _active_vrm_node: Node3D = null
var _active_rig: RefCounted = null
var _active_persona_id := ""
var _active_persona_name := ""
var _active_appearance_path := ""
var _speaking := false
var _voiced := false
var _mouth_level := 0.0

# Async VRM loading queue (keeps OpenXR frame pacing completely smooth)
var _vrm_thread: Thread = null
var _loading_vrm_key := ""
var _loading_vrm_path := ""
var _desired_vrm_key := ""
var _pending_vrm_key := ""
var _pending_vrm_path := ""
var _exiting := false

var _logged_tracking := false
var _ws_connected := false
var _has_snapshot := false
var _auto_quit_sec := 0.0
var _elapsed_sec := 0.0
var _supervised := false
var _xr_healthy_once := false
var _xr_invalid_sec := 0.0
var _xr_init_retry_timer := 0.0
var _restart_requested := false


func _ready() -> void:
	print("[SRD-VIEWER] adapter=", RenderingServer.get_video_adapter_name(), " vendor=", RenderingServer.get_video_adapter_vendor())
	_supervised = OS.get_environment("SRD_SUPERVISED").strip_edges() == "1"
	var q_env := OS.get_environment("SRD_AUTO_QUIT_SEC").strip_edges()
	if not q_env.is_empty():
		_auto_quit_sec = float(q_env)
	_load_settings()
	_build_scene()
	_init_xr()
	if _xr_init_retry_timer > 0.0:
		return

	# Optional standalone test override (without requiring WS backend)
	var test_vrm := OS.get_environment("POC_VRM_PATH").strip_edges()
	var test_bg := OS.get_environment("SAIVERSE_TEST_BG_PATH").strip_edges()
	if not test_bg.is_empty():
		_background.set_image_path(test_bg)
	if not test_vrm.is_empty():
		_has_snapshot = true
		_status_label.visible = false
		_request_vrm("standalone|" + test_vrm, test_vrm)
		return

	_mirror_client = LiveMirrorClient.new()
	add_child(_mirror_client)
	_mirror_client.snapshot_received.connect(_on_snapshot_received)
	_mirror_client.mouth_received.connect(_on_mouth_received)
	_mirror_client.connection_changed.connect(_on_connection_changed)


func _exit_tree() -> void:
	_exiting = true
	_save_settings()
	if _vrm_thread != null and _vrm_thread.is_started():
		var prepared = _vrm_thread.wait_to_finish()
		if prepared is Dictionary:
			RuntimeVrmLoader.discard(prepared)
		_vrm_thread = null


func _init_xr() -> void:
	_xr = XRServer.find_interface("OpenXR")
	print("[SRD-VIEWER] OpenXR interface=", _xr, " initialized=", _xr != null and _xr.is_initialized())
	if _xr == null or not _xr.is_initialized():
		_preview_camera = Camera3D.new()
		_preview_camera.projection = Camera3D.PROJECTION_FRUSTUM
		_preview_camera.near = NEAR
		_preview_camera.far = FAR
		add_child(_preview_camera)
		_preview_camera.current = true
		_update_preview_camera()
		if _supervised:
			push_warning("[SRD-VIEWER] OpenXR failed to initialize in supervised mode: scheduling clean restart in %.1fs." % XR_INIT_RETRY_SEC)
			_status_label.text = "OpenXR waiting...\nRetrying shortly"
			_status_label.visible = true
			_xr_init_retry_timer = XR_INIT_RETRY_SEC
		else:
			push_warning("[SRD-VIEWER] OpenXR is not running: showing desktop preview camera.")
		return

	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	get_viewport().use_xr = true
	_origin = XROrigin3D.new()
	# Keep world_scale = 1.0 so Godot does not scale IPD separately from head pose;
	# we convert Sony runtime's 10x coordinates uniformly by RUNTIME_TO_METRES in _update_eyes().
	_origin.world_scale = 1.0
	add_child(_origin)

	var xr_camera := XRCamera3D.new()
	xr_camera.near = NEAR
	xr_camera.far = FAR
	xr_camera.cull_mask = 1 << (SHEET_LAYER - 1)
	_origin.add_child(xr_camera)

	var rt_size := Vector2i(_xr.get_render_target_size())
	print("[SRD-VIEWER] OpenXR ready! render_target_size=", rt_size, " view_count=", _xr.get_view_count())
	if _xr.has_signal("session_loss_pending"):
		_xr.connect("session_loss_pending", Callable(self, "_on_xr_session_lost").bind("session_loss_pending"))
	if _xr.has_signal("session_stopping"):
		_xr.connect("session_stopping", Callable(self, "_on_xr_session_lost").bind("session_stopping"))
	_build_eyes(rt_size)


func _on_xr_session_lost(reason: String) -> void:
	print("[SRD-VIEWER] OpenXR event: ", reason)
	if _supervised and not _restart_requested:
		_request_clean_restart(reason)


func _request_clean_restart(reason: String) -> void:
	if _restart_requested:
		return
	_restart_requested = true
	print("[SRD-VIEWER] Requesting clean restart (exit ", RESTART_EXIT_CODE, "): ", reason)
	_save_settings()
	get_tree().quit(RESTART_EXIT_CODE)


func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey and event.pressed and not event.echo):
		return
	match event.keycode:
		KEY_ESCAPE:
			get_tree().quit(0)
		KEY_F5:
			_request_clean_restart("manual_F5")
		KEY_1:
			_apply_light_preset(1)
			_mark_settings_dirty()
		KEY_2:
			_apply_light_preset(2)
			_mark_settings_dirty()
		KEY_3:
			_apply_light_preset(3)
			_mark_settings_dirty()
		KEY_B:
			_bg_enabled = not _bg_enabled
			_background.set_enabled(_bg_enabled)
			_mark_settings_dirty()
			print("[SRD-VIEWER] background_enabled=", _bg_enabled)
		KEY_L:
			_eye_contact_enabled = not _eye_contact_enabled
			_mark_settings_dirty()
			print("[SRD-VIEWER] eye_contact_enabled=", _eye_contact_enabled)
		KEY_R:
			_yaw_rad = 0.0
			_zoom_factor = 1.0
			_z_offset = 0.0
			_y_offset = 0.0
			_apply_layout()
			_mark_settings_dirty()
			print("[SRD-VIEWER] layout reset")


func _process(delta: float) -> void:
	_elapsed_sec += delta
	if _auto_quit_sec > 0.0 and _elapsed_sec >= _auto_quit_sec:
		var shot_path := OS.get_environment("SRD_SHOT_PATH").strip_edges()
		if not shot_path.is_empty():
			var img := get_viewport().get_texture().get_image()
			if img != null:
				img.save_png(shot_path)
		get_tree().quit()
		return

	if _xr_init_retry_timer > 0.0 and not _restart_requested:
		_xr_init_retry_timer -= delta
		if _xr_init_retry_timer <= 0.0:
			_request_clean_restart("openxr_init_failed")
			return

	if _stage_pivot != null:
		var layout_changed := false
		if Input.is_key_pressed(KEY_LEFT):
			_yaw_rad -= delta * 1.4
			layout_changed = true
		if Input.is_key_pressed(KEY_RIGHT):
			_yaw_rad += delta * 1.4
			layout_changed = true
		if Input.is_key_pressed(KEY_UP):
			_zoom_factor = clampf(_zoom_factor + delta * 0.7, 0.5, 2.8)
			layout_changed = true
		if Input.is_key_pressed(KEY_DOWN):
			_zoom_factor = clampf(_zoom_factor - delta * 0.7, 0.5, 2.8)
			layout_changed = true
		if Input.is_key_pressed(KEY_W):
			_z_offset = clampf(_z_offset + delta * 0.025, -0.040, 0.024)
			layout_changed = true
		if Input.is_key_pressed(KEY_S):
			_z_offset = clampf(_z_offset - delta * 0.025, -0.040, 0.024)
			layout_changed = true
		if Input.is_key_pressed(KEY_Q):
			_y_offset = clampf(_y_offset + delta * 0.035, -0.05, 0.05)
			layout_changed = true
		if Input.is_key_pressed(KEY_E):
			_y_offset = clampf(_y_offset - delta * 0.035, -0.05, 0.05)
			layout_changed = true
		if layout_changed:
			_apply_layout()
			_mark_settings_dirty()

	if _settings_dirty:
		_settings_save_timer += delta
		if _settings_save_timer >= 0.6:
			_settings_dirty = false
			_settings_save_timer = 0.0
			_save_settings()

	if _origin != null:
		_update_eyes(delta)
	elif _preview_camera != null:
		_update_preview_camera()

	var viewer_world := _get_viewer_world_midpoint()
	if _active_rig != null and _active_vrm_node != null and _active_vrm_node.visible:
		_active_rig.set_speech_state(_speaking, _voiced, _mouth_level)
		_active_rig.advance(delta, viewer_world, _eye_contact_enabled)
	elif _stand_card != null and _stand_card.visible:
		_stand_card.set_speech_state(_speaking or _voiced, _mouth_level)
		_stand_card.advance(delta)


func _build_scene() -> void:
	_world_env = WorldEnvironment.new()
	_world_env.environment = Environment.new()
	_world_env.environment.background_mode = Environment.BG_COLOR
	_world_env.environment.background_color = Color(0.05, 0.07, 0.12)
	_world_env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_world_env.environment.ambient_light_color = Color(0.45, 0.48, 0.56)
	add_child(_world_env)

	_key_light = DirectionalLight3D.new()
	_key_light.rotation_degrees = Vector3(-28.0, 26.0, 0.0)
	_key_light.light_color = Color(1.0, 0.99, 0.98)
	add_child(_key_light)
	_apply_light_preset(_light_preset)

	_background = RoomBackground.new()
	add_child(_background)
	_background.set_enabled(_bg_enabled)

	_stage_pivot = Node3D.new()
	_stage_pivot.position = Vector3(0.0, 0.0, STAGE_Z)
	add_child(_stage_pivot)

	# Grounded pedestal: always sits flat on the y = 0 floor, never floats or clips.
	var base_mesh := CylinderMesh.new()
	base_mesh.top_radius = 0.024
	base_mesh.bottom_radius = 0.026
	base_mesh.height = PEDESTAL_HEIGHT
	_pedestal = MeshInstance3D.new()
	_pedestal.mesh = base_mesh
	_pedestal.position = Vector3(0.0, PEDESTAL_HEIGHT * 0.5, 0.0)
	var base_mat := StandardMaterial3D.new()
	base_mat.albedo_color = Color(0.18, 0.23, 0.34, 1.0)
	base_mat.roughness = 0.35
	base_mat.metallic = 0.18
	_pedestal.material_override = base_mat
	_stage_pivot.add_child(_pedestal)

	# Personas (both VRM and acrylic standee) always stand squarely on top of the pedestal.
	_avatar_holder = Node3D.new()
	_avatar_holder.position = Vector3(0.0, PEDESTAL_HEIGHT, 0.0)
	_stage_pivot.add_child(_avatar_holder)

	_stand_card = AcrylicStandCard.new()
	_stand_card.visible = false
	_avatar_holder.add_child(_stand_card)

	_status_label = Label3D.new()
	var jp_font := SystemFont.new()
	jp_font.font_names = PackedStringArray(["Yu Gothic UI", "Meiryo", "Noto Sans CJK JP", "Segoe UI", "sans-serif"])
	_status_label.font = jp_font
	_status_label.text = "SAIVerse\nWaiting for Room View..."
	_status_label.pixel_size = 0.00013
	_status_label.font_size = 20
	_status_label.modulate = Color(0.82, 0.88, 0.98, 0.9)
	_status_label.position = Vector3(0.0, 0.062, 0.0)
	_stage_pivot.add_child(_status_label)

	_apply_layout()


func _on_connection_changed(connected: bool) -> void:
	_ws_connected = connected
	if not _has_snapshot:
		_status_label.text = "SAIVerse\nConnected — open a room" if connected else "SAIVerse\nConnecting..."
		_status_label.visible = true


static func _as_str(val: Variant, fallback: String = "") -> String:
	if val == null:
		return fallback
	var s := str(val)
	return fallback if s.is_empty() else s


func _on_snapshot_received(data: Dictionary) -> void:
	_has_snapshot = true
	var bg_path := _as_str(data.get("building_image_path"))
	_background.set_image_path(bg_path)

	_active_persona_id = _as_str(data.get("persona_id"))
	_active_persona_name = _as_str(data.get("persona_name"))
	_active_appearance_path = _as_str(data.get("appearance_image_path"))
	_speaking = bool(data.get("speaking", false))
	_voiced = bool(data.get("voiced", false))
	_mouth_level = float(data.get("mouth_level", 0.0))

	var vrm_path := _as_str(data.get("avatar_vrm_path"))
	var vrm_ver := _as_str(data.get("avatar_vrm_version"))

	if _active_persona_id.is_empty():
		_hide_all_personas()
		_status_label.text = _as_str(data.get("building_name"), "SAIVerse")
		_status_label.visible = true
		return

	_status_label.visible = false
	if not vrm_path.is_empty() and FileAccess.file_exists(vrm_path):
		var key := vrm_path + "|" + vrm_ver
		_request_vrm(key, vrm_path)
	else:
		_show_stand_card(_active_persona_name, _active_appearance_path)


func _on_mouth_received(data: Dictionary) -> void:
	var pid := _as_str(data.get("persona_id"))
	if not _active_persona_id.is_empty() and pid != _active_persona_id:
		return
	_speaking = bool(data.get("speaking", false))
	_voiced = bool(data.get("voiced", false))
	_mouth_level = clampf(float(data.get("level", 0.0)), 0.0, 1.0)


func _hide_all_personas() -> void:
	_desired_vrm_key = ""
	_pending_vrm_key = ""
	_pending_vrm_path = ""
	for k in _vrm_cache:
		var node: Node3D = _vrm_cache[k]["node"]
		if is_instance_valid(node):
			node.visible = false
	_active_vrm_key = ""
	_active_vrm_node = null
	_active_rig = null
	_stand_card.visible = false


func _show_stand_card(display_name: String, image_path: String, clear_desired: bool = true) -> void:
	if clear_desired:
		_desired_vrm_key = ""
		_pending_vrm_key = ""
		_pending_vrm_path = ""
	for k in _vrm_cache:
		var node: Node3D = _vrm_cache[k]["node"]
		if is_instance_valid(node):
			node.visible = false
	_active_vrm_key = ""
	_active_vrm_node = null
	_active_rig = null
	_stand_card.set_persona(display_name, image_path)
	_stand_card.visible = true
	_apply_layout()


func _request_vrm(key: String, path: String) -> void:
	_desired_vrm_key = key
	if key == _active_vrm_key and _active_vrm_node != null:
		_pending_vrm_key = ""
		_pending_vrm_path = ""
		_active_vrm_node.visible = true
		_stand_card.visible = false
		return

	if _vrm_cache.has(key):
		_pending_vrm_key = ""
		_pending_vrm_path = ""
		_activate_cached_vrm(key)
		return

	# Show standee card briefly while first-time VRM loads on worker thread
	if not _active_appearance_path.is_empty() or not _active_persona_name.is_empty():
		_show_stand_card(_active_persona_name, _active_appearance_path, false)

	if _vrm_thread != null and _vrm_thread.is_started():
		# Queue latest requested VRM; current thread will finish first
		_pending_vrm_key = key
		_pending_vrm_path = path
		return

	_start_vrm_thread(key, path)


func _start_vrm_thread(key: String, path: String) -> void:
	_loading_vrm_key = key
	_loading_vrm_path = path
	_pending_vrm_key = ""
	_pending_vrm_path = ""
	print("[SRD-VIEWER] Loading VRM on background thread: ", path)
	var worker := Thread.new()
	var err := worker.start(func() -> Dictionary:
		var prepared := RuntimeVrmLoader.prepare(path)
		call_deferred("_on_vrm_prepared", key, prepared)
		return prepared
	)
	if err != OK:
		push_error("[SRD-VIEWER] Failed to start VRM loader thread: err=" + str(err))
		_loading_vrm_key = ""
		_loading_vrm_path = ""
		if key == _desired_vrm_key:
			_show_stand_card(_active_persona_name, _active_appearance_path, false)
		return
	_vrm_thread = worker


func _on_vrm_prepared(key: String, prepared: Dictionary) -> void:
	if _exiting:
		RuntimeVrmLoader.discard(prepared)
		return
	if _vrm_thread != null and _vrm_thread.is_started():
		_vrm_thread.wait_to_finish()
	_vrm_thread = null
	_loading_vrm_key = ""
	_loading_vrm_path = ""

	var instance := RuntimeVrmLoader.finish(prepared)
	if instance != null:
		var wrapper := Node3D.new()
		_avatar_holder.add_child(wrapper)
		wrapper.add_child(instance)
		var rig := VrmRigController.new()
		rig.configure(instance)
		wrapper.visible = false
		_vrm_cache[key] = {"node": wrapper, "rig": rig}
		_touch_lru(key)
		_evict_lru_if_needed()

		# Activate ONLY if this VRM is still the latest desired persona target
		if key == _desired_vrm_key:
			_activate_cached_vrm(key)
	else:
		push_error("[SRD-VIEWER] Failed to load VRM, falling back to acrylic card.")
		if key == _desired_vrm_key:
			_show_stand_card(_active_persona_name, _active_appearance_path, false)

	if not _pending_vrm_key.is_empty():
		var next_key := _pending_vrm_key
		var next_path := _pending_vrm_path
		_pending_vrm_key = ""
		_pending_vrm_path = ""
		if next_key == _desired_vrm_key:
			if _vrm_cache.has(next_key):
				_activate_cached_vrm(next_key)
			else:
				_start_vrm_thread(next_key, next_path)


func _activate_cached_vrm(key: String) -> void:
	for k in _vrm_cache:
		var n: Node3D = _vrm_cache[k]["node"]
		if is_instance_valid(n):
			n.visible = (k == key)
	_stand_card.visible = false
	_status_label.visible = false
	_active_vrm_key = key
	_active_vrm_node = _vrm_cache[key]["node"]
	_active_rig = _vrm_cache[key]["rig"]
	_touch_lru(key)
	_apply_layout()


func _touch_lru(key: String) -> void:
	_vrm_lru.erase(key)
	_vrm_lru.append(key)


func _evict_lru_if_needed() -> void:
	while _vrm_lru.size() > MAX_VRM_CACHE:
		var victim_idx := -1
		for i in _vrm_lru.size():
			if _vrm_lru[i] != _active_vrm_key:
				victim_idx = i
				break
		if victim_idx < 0:
			break
		var oldest: String = _vrm_lru[victim_idx]
		_vrm_lru.remove_at(victim_idx)
		if _vrm_cache.has(oldest):
			var node: Node3D = _vrm_cache[oldest]["node"]
			if is_instance_valid(node):
				node.queue_free()
			_vrm_cache.erase(oldest)


func _apply_light_preset(preset: int) -> void:
	_light_preset = clampi(preset, 1, 3)
	if _world_env == null or _key_light == null:
		return
	match _light_preset:
		1:
			_key_light.light_energy = 0.65
			_world_env.environment.ambient_light_energy = 0.10
		2:
			_key_light.light_energy = 0.82
			_world_env.environment.ambient_light_energy = 0.18
		3:
			_key_light.light_energy = 1.00
			_world_env.environment.ambient_light_energy = 0.30


func _apply_layout() -> void:
	if _stage_pivot == null:
		return
	# World stays grounded: floor at y = 0, pedestal on floor, persona on pedestal.
	# Only yaw turns the persona on the pedestal; zoom/pan/depth move the stereo camera rig.
	_stage_pivot.position = Vector3(0.0, 0.0, STAGE_Z)
	_avatar_holder.rotation = Vector3(0.0, _yaw_rad, 0.0)

	if _active_vrm_node != null and _active_rig != null:
		var base_scale := DEFAULT_TARGET_HEIGHT_M / maxf(_active_rig.model_height_m, 0.5)
		_active_vrm_node.scale = Vector3.ONE * base_scale
		_active_vrm_node.position = Vector3.ZERO

	if _stand_card != null:
		_stand_card.scale = Vector3.ONE


func _get_camera_window_center() -> Vector3:
	# Align the virtual stereo window with the real physical 25-deg tilted glass of ELF-MN1
	# (centered at _middle: bottom at y=0, z=0; top sloped back to z=-5.75cm).
	# Standing upright at STAGE_Z=-2.2cm naturally places the upper body & face out in front
	# of the tilted glass, right inside the physical black showcase frame!
	var focus_y := PEDESTAL_HEIGHT + DEFAULT_TARGET_HEIGHT_M * 0.86
	if _active_vrm_node != null and _active_rig != null:
		var base_scale := DEFAULT_TARGET_HEIGHT_M / maxf(_active_rig.model_height_m, 0.5)
		focus_y = PEDESTAL_HEIGHT + _active_rig.model_face_y_m * base_scale
	elif _stand_card != null and _stand_card.visible:
		focus_y = PEDESTAL_HEIGHT + 0.068

	var t := clampf((_zoom_factor - 1.0) / 0.9, 0.0, 1.0)
	var zoomed_center := Vector3(0.0, focus_y - 0.008, STAGE_Z - 0.008)
	var base := _middle.lerp(zoomed_center, t)
	# W pulls the scene forward toward the front of the metal frame (stronger pop-out);
	# S pushes it deeper behind the glass. Floor height stays grounded on y = 0.
	return base + Vector3(0.0, -_y_offset, -_z_offset)


func _get_viewer_world_midpoint() -> Vector3:
	var win_center := _get_camera_window_center()
	var rel_mid := ((_eyes[0] + _eyes[1]) * 0.5) - _middle
	return win_center + rel_mid / maxf(_zoom_factor, 0.25)


func _update_preview_camera() -> void:
	var win_center := _get_camera_window_center()
	var zf := maxf(_zoom_factor, 0.25)
	var rel_eye := _out * 0.42
	var cam_from_win := rel_eye / zf
	var away := maxf(cam_from_win.dot(_out), 0.02)
	var v_panel_y := PANEL.y / zf
	_preview_camera.global_transform = Transform3D(Basis(Vector3.RIGHT, _along, _out), win_center + cam_from_win)
	_preview_camera.size = v_panel_y * NEAR / away
	_preview_camera.frustum_offset = Vector2(-cam_from_win.x, -cam_from_win.dot(_along)) * NEAR / away


func _mark_settings_dirty() -> void:
	_settings_dirty = true
	_settings_save_timer = 0.0


func _load_settings() -> void:
	if not FileAccess.file_exists(SETTINGS_PATH):
		return
	var f := FileAccess.open(SETTINGS_PATH, FileAccess.READ)
	if f == null:
		return
	var parsed = JSON.parse_string(f.get_as_text())
	if not (parsed is Dictionary):
		return
	var d: Dictionary = parsed
	_zoom_factor = clampf(float(d.get("zoom_factor", 1.0)), 0.5, 2.8)
	_z_offset = clampf(float(d.get("z_offset", 0.0)), -0.040, 0.024)
	_y_offset = clampf(float(d.get("y_offset", 0.0)), -0.05, 0.05)
	_yaw_rad = float(d.get("yaw_rad", 0.0))
	_light_preset = clampi(int(d.get("light_preset", 2)), 1, 3)
	_bg_enabled = bool(d.get("bg_enabled", true))
	_eye_contact_enabled = bool(d.get("eye_contact_enabled", true))


func _save_settings() -> void:
	var f := FileAccess.open(SETTINGS_PATH, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify({
		"zoom_factor": _zoom_factor,
		"z_offset": _z_offset,
		"y_offset": _y_offset,
		"yaw_rad": _yaw_rad,
		"light_preset": _light_preset,
		"bg_enabled": _bg_enabled,
		"eye_contact_enabled": _eye_contact_enabled,
	}, "  "))


func _build_eyes(size: Vector2i) -> void:
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded, cull_disabled, depth_test_disabled, skip_vertex_transform, fog_disabled;
uniform sampler2D left_eye : source_color, filter_linear;
uniform sampler2D right_eye : source_color, filter_linear;
void vertex() {
	POSITION = vec4(VERTEX.xy, 0.5, 1.0);
}
void fragment() {
	vec2 uv = vec2(UV.x, 1.0 - UV.y);
	ALBEDO = VIEW_INDEX == 0 ? texture(left_eye, uv).rgb : texture(right_eye, uv).rgb;
}
"""
	var material := ShaderMaterial.new()
	material.shader = shader
	for i in 2:
		var picture := SubViewport.new()
		picture.size = size
		picture.msaa_3d = Viewport.MSAA_4X
		picture.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		add_child(picture)
		var camera := Camera3D.new()
		camera.projection = Camera3D.PROJECTION_FRUSTUM
		camera.near = NEAR
		camera.far = FAR
		camera.cull_mask = 0xFFFFF & ~(1 << (SHEET_LAYER - 1))
		picture.add_child(camera)
		camera.current = true
		_eye_cameras.append(camera)
		material.set_shader_parameter("left_eye" if i == 0 else "right_eye", picture.get_texture())

	var sheet := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(2.0, 2.0)
	sheet.mesh = quad
	sheet.material_override = material
	sheet.layers = 1 << (SHEET_LAYER - 1)
	sheet.custom_aabb = AABB(Vector3.ONE * -1e5, Vector3.ONE * 2e5)
	sheet.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(sheet)


func _update_eyes(delta: float) -> void:
	var xr := XRServer.primary_interface
	if xr == null:
		xr = _xr
	var projections_valid := _xr_projections_valid(xr)
	if projections_valid:
		_xr_healthy_once = true
		_xr_invalid_sec = 0.0
	elif _xr_healthy_once and _supervised and not _restart_requested:
		_xr_invalid_sec += delta
		if _xr_invalid_sec >= XR_LOST_RESTART_SEC:
			_request_clean_restart("invalid_openxr_projection")
			return
	if projections_valid and _runtime_sees_a_viewer(xr):
		var left: Vector3 = xr.get_transform_for_view(0, _origin.global_transform).origin * RUNTIME_TO_METRES
		var right: Vector3 = xr.get_transform_for_view(1, _origin.global_transform).origin * RUNTIME_TO_METRES
		var from_panel := (left + right) * 0.5 - _middle
		var dot_out := from_panel.dot(_out)
		var dist := from_panel.length()
		var ipd := left.distance_to(right)
		if dot_out > 0.08 and dist > 0.15 and dist < 1.8 and ipd > 0.02 and ipd < 0.12:
			_eyes[0] = left
			_eyes[1] = right
			if not _logged_tracking:
				_logged_tracking = true
				print("[SRD-VIEWER] Viewer eye tracking ACTIVE! ipd_mm=", snappedf(ipd * 1000.0, 0.1), " dist_cm=", snappedf(dist * 100.0, 0.1))
	var win_center := _get_camera_window_center()
	var zf := maxf(_zoom_factor, 0.25)
	var v_panel_y := PANEL.y / zf
	for i in 2:
		var rel_eye := _eyes[i] - _middle
		var cam_from_win := rel_eye / zf
		var away := maxf(cam_from_win.dot(_out), 0.02)
		var camera := _eye_cameras[i]
		camera.global_transform = Transform3D(Basis(Vector3.RIGHT, _along, _out), win_center + cam_from_win)
		camera.size = v_panel_y * NEAR / away
		camera.frustum_offset = Vector2(-cam_from_win.x, -cam_from_win.dot(_along)) * NEAR / away


func _xr_projections_valid(xr: XRInterface) -> bool:
	if xr == null or xr.get_view_count() < 2:
		return false
	for view in 2:
		var p: Projection = xr.get_projection_for_view(view, 1.0, NEAR, FAR)
		if not (is_finite(p.x.x) and is_finite(p.y.y) and p.x.x > 0.01 and p.y.y > 0.01):
			return false
	return true


func _runtime_sees_a_viewer(xr: XRInterface) -> bool:
	if xr == null or xr.get_view_count() < 2:
		return false
	var head := XRServer.get_tracker(&"head") as XRPositionalTracker
	if head != null:
		var pose := head.get_pose(&"default")
		if pose == null or not pose.has_tracking_data:
			return false
	return true
