extends Node3D
## Grounded diorama stage environment:
## 1. A real horizontal 3D floor at y = 0 with subtle contact shadow under the pedestal
##    and automatic tone harmonization from the room interior image.
## 2. A vertical back wall standing cleanly on y = 0 behind the avatar, displaying the
##    upper/wall portion of the Building's interior image with natural stereo parallax.

const STAGE_Z := -0.022
const WALL_Z := -0.105
const FLOOR_Y := 0.0

const DEFAULT_FLOOR_TINT := Color(0.11, 0.13, 0.18)

var _floor_node: MeshInstance3D
var _floor_mat: ShaderMaterial
var _wall_node: MeshInstance3D
var _wall_mat: ShaderMaterial
var _has_texture := false
var _current_path := ""
var _enabled := true
var _floor_tint := DEFAULT_FLOOR_TINT


func _ready() -> void:
	_build_floor()
	_build_wall()


func _build_floor() -> void:
	_floor_node = MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(0.42, 0.34)
	_floor_node.mesh = plane
	_floor_node.position = Vector3(0.0, FLOOR_Y, -0.02)
	_floor_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded, fog_disabled;
uniform vec3 floor_color : source_color = vec3(0.11, 0.13, 0.18);
uniform vec3 edge_color : source_color = vec3(0.05, 0.07, 0.12);
uniform vec2 pedestal_xz = vec2(0.0, -0.022);
uniform float pedestal_radius = 0.025;
varying vec3 world_pos;
void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}
void fragment() {
	// Subtle matte floor grain/plank feel so 3D depth parallax is immediately readable
	float plank = sin(world_pos.x * 260.0) * 0.5 + 0.5;
	float cross_line = smoothstep(0.96, 1.0, abs(sin(world_pos.z * 90.0)));
	vec3 base = floor_color * (0.94 + 0.06 * plank) * (1.0 - 0.12 * cross_line);

	// Soft contact shadow directly beneath the pedestal for physical grounding
	float d_ped = length(world_pos.xz - pedestal_xz);
	float ao = smoothstep(pedestal_radius * 0.72, pedestal_radius * 1.55, d_ped);
	base *= mix(0.32, 1.0, ao);

	// Subtle distance falloff toward outer edges (keeps wall seam and foreground crisp)
	float edge_x = smoothstep(0.11, 0.20, abs(world_pos.x));
	float edge_front = smoothstep(0.06, 0.14, world_pos.z);
	float fade = clamp(max(edge_x, edge_front), 0.0, 1.0);
	ALBEDO = mix(base, edge_color, fade);
}
"""
	_floor_mat = ShaderMaterial.new()
	_floor_mat.shader = shader
	_floor_mat.set_shader_parameter("pedestal_xz", Vector2(0.0, STAGE_Z))
	_floor_node.material_override = _floor_mat
	add_child(_floor_node)


func _build_wall() -> void:
	_wall_node = MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(0.32, 0.24)
	_wall_node.mesh = quad
	_wall_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

	# Upright vertical wall resting right on y = 0.
	# Crops out the painted 2D floor strip at the bottom of typical room images (UV.y > 0.76)
	# so the wall meets the real 3D floor seamlessly with zero conflicting 2D floor lines.
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded, cull_disabled, fog_disabled;
uniform sampler2D bg_tex : source_color, filter_linear;
uniform vec3 seam_color : source_color = vec3(0.08, 0.09, 0.13);
uniform float brightness = 0.80;
uniform float crop_bottom_uv = 0.71;
void fragment() {
	vec2 uv = vec2(UV.x, UV.y * crop_bottom_uv);
	vec3 tex = texture(bg_tex, uv).rgb * brightness;
	// Tiny baseboard/contact darkening right where vertical wall meets y = 0 floor
	float corner_ao = smoothstep(1.0, 0.92, UV.y);
	ALBEDO = mix(seam_color, tex, 0.45 + 0.55 * corner_ao);
}
"""
	_wall_mat = ShaderMaterial.new()
	_wall_mat.shader = shader
	_wall_node.material_override = _wall_mat
	_wall_node.position = Vector3(0.0, FLOOR_Y + quad.size.y * 0.5, WALL_Z)
	_wall_node.visible = false
	add_child(_wall_node)


func set_enabled(enabled: bool) -> void:
	_enabled = enabled
	_wall_node.visible = _enabled and _has_texture
	_floor_mat.set_shader_parameter("floor_color", _floor_tint if (_enabled and _has_texture) else DEFAULT_FLOOR_TINT)


func is_enabled() -> bool:
	return _enabled


func set_image_path(path: String) -> void:
	var clean := path.strip_edges()
	if clean == _current_path:
		return
	_current_path = clean
	if clean.is_empty() or not FileAccess.file_exists(clean):
		_has_texture = false
		_floor_tint = DEFAULT_FLOOR_TINT
		_wall_mat.set_shader_parameter("bg_tex", null)
		_wall_node.visible = false
		_floor_mat.set_shader_parameter("floor_color", DEFAULT_FLOOR_TINT)
		return

	var img := Image.new()
	var err := img.load(clean)
	if err != OK or img.is_empty():
		push_warning("[SRD-VIEWER][BG] Failed to load room image: " + clean)
		_has_texture = false
		_floor_tint = DEFAULT_FLOOR_TINT
		_wall_mat.set_shader_parameter("bg_tex", null)
		_wall_node.visible = false
		_floor_mat.set_shader_parameter("floor_color", DEFAULT_FLOOR_TINT)
		return

	var tex := ImageTexture.create_from_image(img)
	_wall_mat.set_shader_parameter("bg_tex", tex)
	_has_texture = true

	# Sample the lower band of the room image to harmonize the 3D floor tone gently.
	_floor_tint = _sample_floor_tint(img)
	_floor_mat.set_shader_parameter("floor_color", _floor_tint if _enabled else DEFAULT_FLOOR_TINT)
	_wall_mat.set_shader_parameter("seam_color", _floor_tint * 0.72)

	# Size the upright wall generously so ±25 deg viewing angles never reveal side/top edges,
	# preserving the cropped wall aspect ratio (crop_bottom_uv = 0.71).
	var cropped_aspect := float(img.get_width()) / maxf(float(img.get_height()) * 0.71, 1.0)
	var min_w := 0.28
	var min_h := 0.24
	var h := min_h
	var w := h * cropped_aspect
	if w < min_w:
		w = min_w
		h = w / maxf(cropped_aspect, 0.25)
	var quad := _wall_node.mesh as QuadMesh
	quad.size = Vector2(w, h)
	_wall_node.position = Vector3(0.0, FLOOR_Y + h * 0.5, WALL_Z)
	_wall_node.visible = _enabled


func _sample_floor_tint(img: Image) -> Color:
	var iw := img.get_width()
	var ih := img.get_height()
	if iw <= 0 or ih <= 0:
		return Color(0.11, 0.13, 0.18)
	var acc := Color(0.0, 0.0, 0.0, 1.0)
	var cnt := 0
	var y_start := int(float(ih) * 0.76)
	var y_end := int(float(ih) * 0.94)
	for sy in range(y_start, max(y_end, y_start + 1), max(1, (y_end - y_start) / 4)):
		for sx in range(int(iw * 0.2), int(iw * 0.8), max(1, iw / 8)):
			var c := img.get_pixel(clampi(sx, 0, iw - 1), clampi(sy, 0, ih - 1))
			acc.r += c.r
			acc.g += c.g
			acc.b += c.b
			cnt += 1
	if cnt <= 0:
		return Color(0.11, 0.13, 0.18)
	# Keep floor grounded and moderately dark so bright avatars/pedestals stand out cleanly
	var avg := Color(acc.r / cnt, acc.g / cnt, acc.b / cnt)
	return Color(
		clampf(avg.r * 0.55 + 0.04, 0.06, 0.26),
		clampf(avg.g * 0.55 + 0.04, 0.06, 0.26),
		clampf(avg.b * 0.55 + 0.05, 0.07, 0.28)
	)
