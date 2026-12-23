extends RefCounted
## Drives idle breathing, natural arm rest pose, automatic blink, lip-sync,
## and real-time eye contact (neck + head + both bone-type and expression-type lookAt)
## on any runtime-loaded VRM 1.0 / 0.x instance.

const AvatarSkeletonFollowers := preload("res://scripts/avatar_skeleton_followers.gd")

const BONE_ALIASES := {
	"hips": [&"Hips", &"hips", &"J_Bip_C_Hips"],
	"spine": [&"Spine", &"spine", &"J_Bip_C_Spine"],
	"chest": [&"Chest", &"chest", &"J_Bip_C_Chest"],
	"upperChest": [&"UpperChest", &"upperChest", &"J_Bip_C_UpperChest"],
	"neck": [&"Neck", &"neck", &"J_Bip_C_Neck"],
	"head": [&"Head", &"head", &"J_Bip_C_Head"],
	"leftShoulder": [&"LeftShoulder", &"leftShoulder", &"shoulder.L", &"J_Bip_L_Shoulder"],
	"rightShoulder": [&"RightShoulder", &"rightShoulder", &"shoulder.R", &"J_Bip_R_Shoulder"],
	"leftUpperArm": [&"LeftUpperArm", &"leftUpperArm", &"upper_arm.L", &"J_Bip_L_UpperArm", &"arm_l"],
	"rightUpperArm": [&"RightUpperArm", &"rightUpperArm", &"upper_arm.R", &"J_Bip_R_UpperArm", &"arm_r"],
	"leftLowerArm": [&"LeftLowerArm", &"leftLowerArm", &"lower_arm.L", &"J_Bip_L_LowerArm"],
	"rightLowerArm": [&"RightLowerArm", &"rightLowerArm", &"lower_arm.R", &"J_Bip_R_LowerArm"],
	"leftHand": [&"LeftHand", &"leftHand", &"hand.L", &"J_Bip_L_Hand"],
	"rightHand": [&"RightHand", &"rightHand", &"hand.R", &"J_Bip_R_Hand"],
	"leftEye": [&"LeftEye", &"leftEye", &"Eye_L", &"eye.L", &"J_Adj_L_FaceEye"],
	"rightEye": [&"RightEye", &"rightEye", &"Eye_R", &"eye.R", &"J_Adj_R_FaceEye"],
}

const MAX_HEAD_YAW_RAD := deg_to_rad(24.0)
const MAX_HEAD_PITCH_UP_RAD := deg_to_rad(26.0)
const MAX_HEAD_PITCH_DOWN_RAD := deg_to_rad(14.0)
const MAX_EYE_YAW_RAD := deg_to_rad(14.0)
const MAX_EYE_PITCH_RAD := deg_to_rad(14.0)

var _root: Node3D
var _skeleton: Skeleton3D
var _followers: RefCounted
var _bones := {} # role: String -> int
var _look_at_type := "expression"

# Extracted blend shape recipes per preset name ("aa", "blink", "lookUp", ...)
# Each entry: Array[{ "mesh": MeshInstance3D, "idx": int, "value": float }]
var _presets := {}
var _touched_shapes := {} # key "instance_id:bs_idx" -> { "mesh": MeshInstance3D, "idx": int }

var _time := 0.0
var _blink_wait := 3.2
var _blink_elapsed := -1.0
var _mouth_weight := 0.0
var _speaking := false
var _voiced := false
var _voice_level := 0.0

var _smooth_head_yaw := 0.0
var _smooth_head_pitch := 0.0
var _smooth_eye_yaw := 0.0
var _smooth_eye_pitch := 0.0

var model_height_m := 1.55
var model_face_y_m := 1.44


func configure(instance: Node3D) -> void:
	_root = instance
	_bones.clear()
	_presets.clear()
	_touched_shapes.clear()

	var info: Dictionary = instance.get_meta("srd_vrm_info", {})
	_look_at_type = String(info.get("look_at_type", "expression"))
	var json_bones: Dictionary = info.get("human_bones", {})

	_skeleton = _find_primary_skeleton(instance, json_bones)
	var follower_count := 0
	if _skeleton != null:
		for role in BONE_ALIASES:
			var idx := -1
			if json_bones.has(role):
				idx = _skeleton.find_bone(String(json_bones[role]))
			if idx < 0:
				idx = _find_bone_by_aliases(_skeleton, BONE_ALIASES[role])
			if idx >= 0:
				_bones[role] = idx

		_followers = AvatarSkeletonFollowers.new()
		var frep: Dictionary = _followers.configure(instance, _skeleton, BONE_ALIASES)
		follower_count = int(frep.get("follower_skeleton_count", 0))

	_measure_model()
	_extract_blendshape_presets()
	_apply_rest_arms()
	if _followers != null:
		_followers.apply_pose()

	print("[SRD-VIEWER][RIG] configured look_at=", _look_at_type,
		" head=", _bones.has("head"),
		" neck=", _bones.has("neck"),
		" eyes=(", _bones.has("leftEye"), ",", _bones.has("rightEye"), ")",
		" followers=", follower_count,
		" presets=", _presets.keys())


func set_speech_state(speaking: bool, voiced: bool, voice_level: float) -> void:
	_speaking = speaking
	_voiced = voiced
	_voice_level = clampf(voice_level, 0.0, 1.0)


func advance(delta: float, viewer_world_pos: Vector3, eye_contact_enabled: bool) -> void:
	if _root == null or not is_instance_valid(_root):
		return
	_time += delta

	# 1. Breathing + natural arm pose
	_apply_rest_arms()
	_apply_breathing()

	# 2. Eye contact (head/neck + eye lookAt)
	var target_head_yaw := 0.0
	var target_head_pitch := 0.0
	var target_eye_yaw := 0.0
	var target_eye_pitch := 0.0

	if eye_contact_enabled:
		var head_world := _get_head_world_position()
		var to_viewer_world := viewer_world_pos - head_world
		# Convert direction into avatar root's local space (+Z = front, +Y = up, +X = avatar's left)
		var local_dir := (_root.global_transform.basis.inverse() * to_viewer_world).normalized()
		if local_dir.z > 0.15:
			var yaw := atan2(local_dir.x, local_dir.z)
			var horiz := sqrt(local_dir.x * local_dir.x + local_dir.z * local_dir.z)
			var pitch := atan2(local_dir.y, maxf(horiz, 0.001))

			target_head_yaw = clampf(yaw * 0.55, -MAX_HEAD_YAW_RAD, MAX_HEAD_YAW_RAD)
			target_head_pitch = clampf(pitch * 0.62, -MAX_HEAD_PITCH_DOWN_RAD, MAX_HEAD_PITCH_UP_RAD)
			target_eye_yaw = clampf(yaw - target_head_yaw, -MAX_EYE_YAW_RAD, MAX_EYE_YAW_RAD)
			target_eye_pitch = clampf(pitch - target_head_pitch, -MAX_EYE_PITCH_RAD, MAX_EYE_PITCH_RAD)

	var head_alpha := 1.0 - exp(-delta * 6.5)
	var eye_alpha := 1.0 - exp(-delta * 14.0)
	_smooth_head_yaw = lerpf(_smooth_head_yaw, target_head_yaw, head_alpha)
	_smooth_head_pitch = lerpf(_smooth_head_pitch, target_head_pitch, head_alpha)
	_smooth_eye_yaw = lerpf(_smooth_eye_yaw, target_eye_yaw, eye_alpha)
	_smooth_eye_pitch = lerpf(_smooth_eye_pitch, target_eye_pitch, eye_alpha)

	_apply_head_and_neck(_smooth_head_yaw, _smooth_head_pitch)

	var use_bone_eyes := (_look_at_type == "bone") and _bones.has("leftEye") and _bones.has("rightEye")
	if use_bone_eyes:
		_apply_eye_bones(_smooth_eye_yaw, _smooth_eye_pitch)

	if _followers != null:
		_followers.apply_pose()

	# 3. Blink + Mouth + Expression LookAt
	var blink_w := _advance_blink(delta)
	var mouth_w := _advance_mouth(delta)
	_apply_blendshapes(blink_w, mouth_w, 0.0 if use_bone_eyes else _smooth_eye_yaw, 0.0 if use_bone_eyes else _smooth_eye_pitch)


func _find_primary_skeleton(instance: Node3D, json_bones: Dictionary) -> Skeleton3D:
	var best: Skeleton3D = null
	var best_score := -1
	for node in instance.find_children("*", "Skeleton3D", true, false):
		var skel := node as Skeleton3D
		if skel == null:
			continue
		var score := 0
		for role in ["hips", "head", "leftUpperArm", "rightUpperArm"]:
			if json_bones.has(role) and skel.find_bone(String(json_bones[role])) >= 0:
				score += 4
			elif _find_bone_by_aliases(skel, BONE_ALIASES[role]) >= 0:
				score += 1
		if score > best_score:
			best_score = score
			best = skel
	return best


func _find_bone_by_aliases(skel: Skeleton3D, aliases: Array) -> int:
	for a in aliases:
		var idx := skel.find_bone(a)
		if idx >= 0:
			return idx
	return -1


func _measure_model() -> void:
	if _skeleton == null or not _bones.has("head"):
		model_height_m = 1.55
		model_face_y_m = 1.44
		return
	var head_idx: int = _bones["head"]
	var local_t := _skeleton.get_bone_global_rest(head_idx)
	var rel := _root.global_transform.affine_inverse() * _skeleton.global_transform
	var head_p := (rel * local_t).origin
	model_face_y_m = head_p.y + 0.08
	model_height_m = maxf(head_p.y + 0.22, 1.0)


func _get_head_world_position() -> Vector3:
	if _skeleton != null and _bones.has("head"):
		var pose := _skeleton.get_bone_global_pose(_bones["head"])
		return _skeleton.to_global(pose.origin + Vector3(0.0, 0.08, 0.0))
	return _root.to_global(Vector3(0.0, model_face_y_m, 0.0))


func _apply_rest_arms() -> void:
	if _skeleton == null:
		return
	if _bones.has("leftUpperArm"):
		_rotate_bone_in_skeleton_space(_bones["leftUpperArm"], Basis(Vector3(0, 0, 1), deg_to_rad(-68.0)))
	if _bones.has("rightUpperArm"):
		_rotate_bone_in_skeleton_space(_bones["rightUpperArm"], Basis(Vector3(0, 0, 1), deg_to_rad(68.0)))


func _apply_breathing() -> void:
	if _skeleton == null:
		return
	var sway := sin(_time * 1.65) * deg_to_rad(0.7)
	if _bones.has("spine"):
		_rotate_bone_in_skeleton_space(_bones["spine"], Basis(Vector3(1, 0, 0), sway))
	if _bones.has("chest"):
		_rotate_bone_in_skeleton_space(_bones["chest"], Basis(Vector3(1, 0, 0), sway * 0.6))


func _apply_head_and_neck(yaw: float, pitch: float) -> void:
	if _skeleton == null:
		return
	# Right-hand rule: +Y yaw rotates +Z toward +X (avatar left); -X pitch lifts +Z upward toward +Y.
	if _bones.has("neck"):
		var neck_rot := Basis(Vector3.UP, yaw * 0.35) * Basis(Vector3.RIGHT, -pitch * 0.35)
		_rotate_bone_in_skeleton_space(_bones["neck"], neck_rot)
	if _bones.has("head"):
		var head_share := 0.65 if _bones.has("neck") else 1.0
		var head_rot := Basis(Vector3.UP, yaw * head_share) * Basis(Vector3.RIGHT, -pitch * head_share)
		_rotate_bone_in_skeleton_space(_bones["head"], head_rot)


func _apply_eye_bones(yaw: float, pitch: float) -> void:
	if _skeleton == null:
		return
	var eye_rot := Basis(Vector3.UP, yaw) * Basis(Vector3.RIGHT, -pitch)
	if _bones.has("leftEye"):
		_rotate_bone_in_skeleton_space(_bones["leftEye"], eye_rot)
	if _bones.has("rightEye"):
		_rotate_bone_in_skeleton_space(_bones["rightEye"], eye_rot)


func _rotate_bone_in_skeleton_space(bone_idx: int, world_delta: Basis) -> void:
	var parent_idx := _skeleton.get_bone_parent(bone_idx)
	var parent_basis := Basis.IDENTITY
	if parent_idx >= 0:
		parent_basis = _skeleton.get_bone_global_rest(parent_idx).basis
	var rest_basis := _skeleton.get_bone_rest(bone_idx).basis
	var desired_global := world_delta * (parent_basis * rest_basis)
	var new_local := parent_basis.inverse() * desired_global
	_skeleton.set_bone_pose_rotation(bone_idx, new_local.orthonormalized().get_rotation_quaternion())


func _advance_blink(delta: float) -> float:
	if _blink_elapsed >= 0.0:
		_blink_elapsed += delta
		var dur := 0.14
		if _blink_elapsed >= dur:
			_blink_elapsed = -1.0
			_blink_wait = randf_range(2.6, 6.2)
			return 0.0
		return sin((_blink_elapsed / dur) * PI)
	_blink_wait -= delta
	if _blink_wait <= 0.0:
		_blink_elapsed = 0.0
	return 0.0


func _advance_mouth(delta: float) -> float:
	var target := 0.0
	if _voiced:
		# Boost typical RMS voice level gently into expressive mouth range
		target = clampf(_voice_level * 2.2, 0.0, 0.85)
	elif _speaking:
		var wave := 0.5 + 0.5 * sin(_time * 13.0) * cos(_time * 5.7)
		target = clampf(wave * 0.65, 0.08, 0.72)
	var tau := 0.035 if target > _mouth_weight else 0.075
	_mouth_weight = lerpf(_mouth_weight, target, 1.0 - exp(-delta / tau))
	if _mouth_weight < 0.005 and target == 0.0:
		_mouth_weight = 0.0
	return _mouth_weight


func _extract_blendshape_presets() -> void:
	var wanted := ["aa", "blink", "blinkLeft", "blinkRight", "lookUp", "lookDown", "lookLeft", "lookRight"]
	var anim_players := _root.find_children("*", "AnimationPlayer", true, false)
	for ap_node in anim_players:
		var ap := ap_node as AnimationPlayer
		if ap == null:
			continue
		var anim_root := ap.get_node_or_null(ap.root_node)
		if anim_root == null:
			anim_root = _root
		for preset_name in wanted:
			var anim: Animation = null
			if ap.has_animation(preset_name):
				anim = ap.get_animation(preset_name)
			elif ap.has_animation(preset_name.to_lower()):
				anim = ap.get_animation(preset_name.to_lower())
			if anim == null:
				continue
			var entries: Array = []
			for t_idx in anim.get_track_count():
				if anim.track_get_type(t_idx) != Animation.TYPE_BLEND_SHAPE:
					continue
				var track_path := anim.track_get_path(t_idx)
				var node_path := NodePath(track_path.get_concatenated_names())
				var bs_name := String(track_path.get_concatenated_subnames())
				var mesh_node := anim_root.get_node_or_null(node_path) as MeshInstance3D
				if mesh_node == null:
					mesh_node = _root.get_node_or_null(node_path) as MeshInstance3D
				if mesh_node == null or mesh_node.mesh == null:
					continue
				var bs_idx := mesh_node.find_blend_shape_by_name(bs_name)
				if bs_idx < 0:
					continue
				var val := 1.0
				if anim.track_get_key_count(t_idx) > 0:
					val = float(anim.track_get_key_value(t_idx, anim.track_get_key_count(t_idx) - 1))
				if absf(val) < 0.001:
					continue
				entries.append({"mesh": mesh_node, "idx": bs_idx, "value": val})
				var key := "%d:%d" % [mesh_node.get_instance_id(), bs_idx]
				_touched_shapes[key] = {"mesh": mesh_node, "idx": bs_idx}
			if not entries.is_empty():
				_presets[preset_name] = entries

	# Fallback for VRM files whose AnimationPlayer presets have no morphTargetBinds:
	# match common standard blend shape names directly on face meshes.
	var fallback_names := {
		"aa": ["aa", "a", "fcl_mth_a", "vrc.v_aa", "mouth_a", "あ"],
		"blink": ["blink", "fcl_eye_close", "eye_close", "まばたき", "ウィンク両目"],
		"lookUp": ["lookup", "look_up", "eye_up"],
		"lookDown": ["lookdown", "look_down", "eye_down"],
		"lookLeft": ["lookleft", "look_left", "eye_left"],
		"lookRight": ["lookright", "look_right", "eye_right"],
	}
	var meshes := _root.find_children("*", "MeshInstance3D", true, false)
	for preset_name in fallback_names:
		if _presets.has(preset_name):
			continue
		var candidates: Array = fallback_names[preset_name]
		var entries: Array = []
		for m_node in meshes:
			var mesh_inst := m_node as MeshInstance3D
			if mesh_inst == null:
				continue
			var arr_mesh := mesh_inst.mesh as ArrayMesh
			if arr_mesh == null:
				continue
			var cnt := arr_mesh.get_blend_shape_count()
			for idx in cnt:
				var bs_name: String = String(arr_mesh.get_blend_shape_name(idx)).to_lower()
				if bs_name in candidates:
					entries.append({"mesh": mesh_inst, "idx": idx, "value": 1.0})
					var key := "%d:%d" % [mesh_inst.get_instance_id(), idx]
					_touched_shapes[key] = {"mesh": mesh_inst, "idx": idx}
					break
		if not entries.is_empty():
			_presets[preset_name] = entries


func _apply_blendshapes(blink_w: float, mouth_w: float, eye_yaw: float, eye_pitch: float) -> void:
	if _touched_shapes.is_empty():
		return
	var accum := {} # "id:idx" -> float
	for key in _touched_shapes:
		accum[key] = 0.0

	_accumulate_preset(accum, "blink", blink_w)
	if not _presets.has("blink"):
		_accumulate_preset(accum, "blinkLeft", blink_w)
		_accumulate_preset(accum, "blinkRight", blink_w)

	_accumulate_preset(accum, "aa", mouth_w)

	var eye_scale := deg_to_rad(12.0)
	if eye_yaw > 0.0:
		_accumulate_preset(accum, "lookLeft", clampf(eye_yaw / eye_scale, 0.0, 1.0))
	elif eye_yaw < 0.0:
		_accumulate_preset(accum, "lookRight", clampf(-eye_yaw / eye_scale, 0.0, 1.0))

	if eye_pitch > 0.0:
		_accumulate_preset(accum, "lookUp", clampf(eye_pitch / eye_scale, 0.0, 1.0))
	elif eye_pitch < 0.0:
		_accumulate_preset(accum, "lookDown", clampf(-eye_pitch / eye_scale, 0.0, 1.0))

	for key in _touched_shapes:
		var entry: Dictionary = _touched_shapes[key]
		var mesh_node: MeshInstance3D = entry["mesh"]
		if is_instance_valid(mesh_node):
			mesh_node.set_blend_shape_value(entry["idx"], clampf(accum[key], 0.0, 1.0))


func _accumulate_preset(accum: Dictionary, preset_name: String, weight: float) -> void:
	if weight <= 0.001 or not _presets.has(preset_name):
		return
	for item in _presets[preset_name]:
		var mesh_node: MeshInstance3D = item["mesh"]
		if not is_instance_valid(mesh_node):
			continue
		var key := "%d:%d" % [mesh_node.get_instance_id(), item["idx"]]
		accum[key] = accum.get(key, 0.0) + float(item["value"]) * weight
