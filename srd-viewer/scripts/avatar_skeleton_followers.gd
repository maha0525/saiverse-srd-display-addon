extends RefCounted

# A VRM can contain separate body, clothing and hair armatures. Retarget the
# body pose delta in skeleton space, retaining each armature's own rest shape.
var _source: Skeleton3D
var _followers: Array[Dictionary] = []
const BLENDER_LIMB_NAMES := {
	"LeftShoulder": "shoulder.L", "RightShoulder": "shoulder.R",
	"leftShoulder": "shoulder.L", "rightShoulder": "shoulder.R",
	"LeftUpperArm": "upper_arm.L", "RightUpperArm": "upper_arm.R",
	"leftUpperArm": "upper_arm.L", "rightUpperArm": "upper_arm.R",
	"LeftLowerArm": "lower_arm.L", "RightLowerArm": "lower_arm.R",
	"leftLowerArm": "lower_arm.L", "rightLowerArm": "lower_arm.R",
	"LeftHand": "hand.L", "RightHand": "hand.R",
	"leftHand": "hand.L", "rightHand": "hand.R",
	"LeftThumbMetacarpal": "Thumb Proximal.L", "RightThumbMetacarpal": "Thumb Proximal.R",
	"LeftUpperLeg": "upper_leg.L", "RightUpperLeg": "upper_leg.R",
	"LeftLowerLeg": "lower_leg.L", "RightLowerLeg": "lower_leg.R",
	"LeftFoot": "foot.L", "RightFoot": "foot.R",
	"LeftToes": "toes.L", "RightToes": "toes.R",
}

func configure(root: Node, source: Skeleton3D, aliases: Dictionary) -> Dictionary:
	_source = source
	_followers.clear()
	var suffix := RegEx.new()
	suffix.compile("_[0-9]+$")
	var reports := []
	for node in root.find_children("*", "Skeleton3D", true, false):
		var target := node as Skeleton3D
		if target == source:
			continue
		var pairs := {}
		var roles := {}
		var rejected := []
		var target_to_source := source.global_transform.affine_inverse() * target.global_transform
		for role in aliases:
			var target_aliases: Array = aliases[role].duplicate()
			if BLENDER_LIMB_NAMES.has(role):
				target_aliases.append(StringName(BLENDER_LIMB_NAMES[role]))
			var source_index := -1
			for alias in aliases[role]:
				source_index = source.find_bone(alias)
				if source_index >= 0:
					break
			if source_index < 0:
				continue
			var candidates: Array[int] = []
			for index in target.get_bone_count():
				var name := String(target.get_bone_name(index))
				var base := StringName(suffix.sub(name, ""))
				if StringName(name) in target_aliases or base in target_aliases:
					var rest := target_to_source * target.get_bone_global_rest(index)
					if rest.origin.distance_to(source.get_bone_global_rest(source_index).origin) <= maxf(0.1, source.motion_scale * 0.15):
						candidates.append(index)
			if candidates.size() == 1:
				pairs[candidates[0]] = source_index
				roles[candidates[0]] = String(role)
			elif candidates.size() > 1:
				rejected.append(String(role))
		# Do not mistake an unrelated accessory skeleton for a duplicate humanoid.
		if not ("Hips" in roles.values() or "hips" in roles.values()) or pairs.size() < 3:
			continue
		var order := PackedInt32Array()
		var pending := target.get_parentless_bones()
		var cursor := 0
		while cursor < pending.size():
			var index := pending[cursor]
			cursor += 1
			if pairs.has(index):
				order.append(index)
			for child in target.get_bone_children(index):
				pending.append(child)
		var bases := {}
		var offsets := {}
		for index in order:
			bases[index] = target.get_bone_pose(index)
			offsets[index] = source.get_bone_global_rest(pairs[index]).affine_inverse() * target_to_source * target.get_bone_global_rest(index)
		_followers.append({"skeleton": target, "pairs": pairs, "order": order, "bases": bases, "offsets": offsets, "source_to_target": target_to_source.affine_inverse()})
		reports.append({"path": String(root.get_path_to(target)), "mapped_bones": pairs.size(), "ambiguous_roles": rejected})
	return {"follower_skeleton_count": _followers.size(), "follower_skeletons": reports}

func apply_pose() -> void:
	for follower in _followers:
		var target: Skeleton3D = follower.skeleton
		if not is_instance_valid(target):
			continue
		for index in follower.order:
			var source_index: int = follower.pairs[index]
			var desired: Transform3D = follower.source_to_target * _source.get_bone_global_pose(source_index) * follower.offsets[index]
			var parent := target.get_bone_parent(index)
			var parent_pose := Transform3D.IDENTITY if parent < 0 else target.get_bone_global_pose(parent)
			target.set_bone_pose(index, parent_pose.affine_inverse() * desired)

func restore_base_pose() -> void:
	for follower in _followers:
		var target: Skeleton3D = follower.skeleton
		if not is_instance_valid(target):
			continue
		for index in follower.order:
			target.set_bone_pose(index, follower.bases[index])
