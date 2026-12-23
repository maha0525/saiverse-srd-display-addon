extends RefCounted
## Runtime VRM 1.0 / 0.x loader for ELF-MN1 viewer.
## Extracts humanoid bone names and lookAt type directly from VRM JSON so the
## rig controller works accurately with do_retarget=false (avoiding runtime skin twist).

const EXTENSIONS := [
	preload("res://addons/vrm/importer/v1/vrmc/vrmc_node_constraint.gd"),
	preload("res://addons/vrm/importer/v1/vrmc/vrmc_spring_bone.gd"),
	preload("res://addons/vrm/importer/v1/vrmc/vrmc_materials_mtoon.gd"),
	preload("res://addons/vrm/importer/v1/vrmc/vrmc_materials_hdr_emissive_multiplier.gd"),
	preload("res://addons/vrm/importer/v1/vrmc/vrmc_vrm.gd"),
	preload("res://addons/vrm/importer/v0/vrm_extension.gd"),
]


static func load_instance(path: String) -> Node3D:
	return finish(prepare(path))


## Safe to run on a worker thread (touches no SceneTree nodes).
static func prepare(path: String) -> Dictionary:
	if path.get_extension().to_lower() != "vrm":
		return {}
	if not FileAccess.file_exists(path):
		return {}

	var document := GLTFDocument.new()
	var extensions: Array[GLTFDocumentExtension] = []
	for extension in EXTENSIONS:
		var instance: GLTFDocumentExtension = extension.new()
		extensions.append(instance)
		document.register_gltf_document_extension(instance, true)

	var state := GLTFState.new()
	state.handle_binary_image = GLTFState.HANDLE_BINARY_EMBED_AS_UNCOMPRESSED
	var options := {
		"vrm/head_hiding_method": 0,
		"vrm/remove_end_bones": true,
		"vrm/v1_rotate_180": false,
		"vrm/first_person_layers": 2,
		"vrm/third_person_layers": 4,
	}
	for key in options:
		state.set_additional_data(key, options[key])
		state.set_meta(key.replace("/", "_"), true)
	state.set_meta("vrm_bone_rename", 0)
	state.set_meta("vrm_skeleton_name", "Skeleton3D")

	var error := document.append_from_file(path, state, 8)
	var vrm_info := _extract_vrm_info(state.json) if error == OK else {}
	return {
		"document": document,
		"state": state,
		"extensions": extensions,
		"path": path,
		"error": error,
		"vrm_info": vrm_info,
	}


## Must be called on the main thread when discarding an unused prepared dict (e.g. during exit).
static func discard(prepared: Dictionary) -> void:
	if prepared.is_empty():
		return
	var document: GLTFDocument = prepared.get("document")
	var extensions: Array = prepared.get("extensions", [])
	if document != null:
		for extension in extensions:
			document.unregister_gltf_document_extension(extension)


## Must be called on the main thread.
static func finish(prepared: Dictionary) -> Node3D:
	if prepared.is_empty():
		return null
	var document: GLTFDocument = prepared.document
	var error: int = prepared.error
	var generated: Node3D = document.generate_scene(prepared.state) if error == OK else null
	var extensions: Array = prepared.extensions
	var path: String = prepared.path
	for extension in extensions:
		document.unregister_gltf_document_extension(extension)
	if generated != null:
		generated.set_meta("srd_vrm_info", prepared.get("vrm_info", {}))
	print("[SRD-VIEWER][VRM] " + JSON.stringify({
		"event": "runtime_import",
		"path": path,
		"error": error,
		"loaded": generated != null,
	}))
	return generated


static func _extract_vrm_info(gltf_json: Dictionary) -> Dictionary:
	var info := {
		"spec": "unknown",
		"look_at_type": "expression",
		"human_bones": {},
	}
	var extensions: Dictionary = gltf_json.get("extensions", {})
	var nodes: Array = gltf_json.get("nodes", [])

	if extensions.has("VRMC_vrm"):
		var v1: Dictionary = extensions["VRMC_vrm"]
		info["spec"] = "1.0"
		var look_at: Dictionary = v1.get("lookAt", {})
		info["look_at_type"] = String(look_at.get("type", "expression"))
		var hb: Dictionary = v1.get("humanoid", {}).get("humanBones", {})
		var bone_names := {}
		for role in hb:
			var node_idx := int(hb[role].get("node", -1))
			if node_idx >= 0 and node_idx < nodes.size():
				var node_name := String(nodes[node_idx].get("name", ""))
				if not node_name.is_empty():
					bone_names[String(role)] = node_name
		info["human_bones"] = bone_names
	elif extensions.has("VRM"):
		var v0: Dictionary = extensions["VRM"]
		info["spec"] = "0.x"
		var fp: Dictionary = v0.get("firstPerson", {})
		var lt := String(fp.get("lookAtTypeName", "Bone"))
		info["look_at_type"] = "bone" if lt.to_lower() == "bone" else "expression"
		var bone_names := {}
		for entry in v0.get("humanoid", {}).get("humanBones", []):
			var role := String(entry.get("bone", ""))
			var node_idx := int(entry.get("node", -1))
			if not role.is_empty() and node_idx >= 0 and node_idx < nodes.size():
				var node_name := String(nodes[node_idx].get("name", ""))
				if not node_name.is_empty():
					bone_names[role] = node_name
		info["human_bones"] = bone_names

	return info
