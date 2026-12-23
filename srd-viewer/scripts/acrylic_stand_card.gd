extends Node3D
## Stereoscopic acrylic-standee style card for personas without a VRM avatar.
## Shows the persona's appearance image (or icon) inside a thin translucent acrylic frame.

const MAX_HEIGHT_M := 0.098
const MAX_WIDTH_M := 0.050
const ACRYLIC_MARGIN_M := 0.0024
const ACRYLIC_DEPTH_M := 0.0032

var _frame_mesh: MeshInstance3D
var _front_mesh: MeshInstance3D
var _back_mesh: MeshInstance3D
var _front_mat: StandardMaterial3D
var _frame_mat: StandardMaterial3D
var _label_3d: Label3D
var _current_path := ""
var _base_y := 0.0
var _time := 0.0
var _speaking := false
var _mouth_level := 0.0


func _ready() -> void:
	_frame_mesh = MeshInstance3D.new()
	_frame_mesh.mesh = BoxMesh.new()
	_frame_mat = StandardMaterial3D.new()
	_frame_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_frame_mat.albedo_color = Color(0.76, 0.88, 1.0, 0.24)
	_frame_mat.roughness = 0.08
	_frame_mat.metallic = 0.05
	_frame_mat.rim_enabled = true
	_frame_mat.rim = 0.45
	_frame_mat.render_priority = 0
	_frame_mesh.material_override = _frame_mat
	add_child(_frame_mesh)

	_front_mat = StandardMaterial3D.new()
	_front_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_front_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_front_mat.albedo_color = Color(1.0, 1.0, 1.0, 1.0)
	_front_mat.render_priority = 1

	_front_mesh = MeshInstance3D.new()
	_front_mesh.mesh = QuadMesh.new()
	_front_mesh.material_override = _front_mat
	add_child(_front_mesh)

	_back_mesh = MeshInstance3D.new()
	_back_mesh.mesh = QuadMesh.new()
	_back_mesh.material_override = _front_mat
	_back_mesh.rotation.y = PI
	add_child(_back_mesh)

	_label_3d = Label3D.new()
	var jp_font := SystemFont.new()
	jp_font.font_names = PackedStringArray(["Yu Gothic UI", "Meiryo", "Noto Sans CJK JP", "Segoe UI", "sans-serif"])
	_label_3d.font = jp_font
	_label_3d.pixel_size = 0.00017
	_label_3d.font_size = 26
	_label_3d.billboard = BaseMaterial3D.BILLBOARD_DISABLED
	_label_3d.modulate = Color(0.96, 0.98, 1.0, 0.98)
	_label_3d.outline_size = 8
	_label_3d.outline_modulate = Color(0.04, 0.07, 0.14, 0.92)
	_label_3d.render_priority = 3
	_label_3d.outline_render_priority = 2
	add_child(_label_3d)

	_apply_card_size(0.052, 0.082)


func set_persona(display_name: String, image_path: String) -> void:
	_label_3d.text = display_name
	var clean := image_path.strip_edges()
	if clean == _current_path:
		return
	_current_path = clean
	if clean.is_empty() or not FileAccess.file_exists(clean):
		_front_mat.albedo_texture = null
		_front_mat.albedo_color = Color(0.20, 0.26, 0.38, 0.92)
		_apply_card_size(0.048, 0.072)
		return

	var img := Image.new()
	var err := img.load(clean)
	if err != OK or img.is_empty():
		_front_mat.albedo_texture = null
		_front_mat.albedo_color = Color(0.20, 0.26, 0.38, 0.92)
		_apply_card_size(0.048, 0.072)
		return

	var tex := ImageTexture.create_from_image(img)
	_front_mat.albedo_texture = tex
	_front_mat.albedo_color = Color(1.0, 1.0, 1.0, 1.0)

	var aspect := float(img.get_width()) / maxf(float(img.get_height()), 1.0)
	var h := MAX_HEIGHT_M
	var w := h * aspect
	if w > MAX_WIDTH_M:
		w = MAX_WIDTH_M
		h = w / maxf(aspect, 0.2)
	_apply_card_size(w, h)


func set_speech_state(speaking: bool, mouth_level: float) -> void:
	_speaking = speaking
	_mouth_level = clampf(mouth_level, 0.0, 1.0)


func advance(delta: float) -> void:
	_time += delta
	# Gentle idle float + subtle lively bounce while speaking
	var bounce := 0.0
	if _speaking:
		var pulse := _mouth_level if _mouth_level > 0.02 else absf(sin(_time * 9.0)) * 0.45
		bounce = pulse * 0.0022
		_frame_mat.albedo_color = Color(0.65, 0.90, 1.0, 0.30 + pulse * 0.16)
	else:
		_frame_mat.albedo_color = Color(0.76, 0.88, 1.0, 0.24)
	position.y = _base_y + sin(_time * 1.6) * 0.0005 + bounce


func _apply_card_size(w: float, h: float) -> void:
	var half_h := h * 0.5 + ACRYLIC_MARGIN_M
	var box := _frame_mesh.mesh as BoxMesh
	box.size = Vector3(w + ACRYLIC_MARGIN_M * 2.0, h + ACRYLIC_MARGIN_M * 2.0, ACRYLIC_DEPTH_M)
	_frame_mesh.position = Vector3(0.0, half_h, 0.0)

	var fq := _front_mesh.mesh as QuadMesh
	fq.size = Vector2(w, h)
	_front_mesh.position = Vector3(0.0, half_h, ACRYLIC_DEPTH_M * 0.5 + 0.0002)

	var bq := _back_mesh.mesh as QuadMesh
	bq.size = Vector2(w, h)
	_back_mesh.position = Vector3(0.0, half_h, -(ACRYLIC_DEPTH_M * 0.5 + 0.0002))

	_label_3d.position = Vector3(0.0, 0.007, ACRYLIC_DEPTH_M * 0.5 + 0.001)
	_base_y = 0.001
	position.y = _base_y
