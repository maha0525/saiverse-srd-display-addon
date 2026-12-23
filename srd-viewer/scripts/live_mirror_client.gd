extends Node
## Local WebSocket client for SAIVerse Room View live mirror (/api/room-view/live?role=viewer).

signal snapshot_received(data: Dictionary)
signal mouth_received(data: Dictionary)
signal connection_changed(connected: bool)

const DEFAULT_WS_URL := "ws://127.0.0.1:8000/api/room-view/live?role=viewer"
const RECONNECT_INTERVAL_SEC := 2.0
const PING_INTERVAL_SEC := 15.0

var ws_url := DEFAULT_WS_URL
var _peer := WebSocketPeer.new()
var _connected := false
var _connecting := false
var _reconnect_timer := 0.0
var _ping_timer := 0.0


func _ready() -> void:
	var env_url := OS.get_environment("SAIVERSE_WS_URL").strip_edges()
	if not env_url.is_empty():
		ws_url = env_url
	_start_connect()


func _process(delta: float) -> void:
	var state := _peer.get_ready_state()
	if state == WebSocketPeer.STATE_CLOSED:
		if _connected:
			_connected = false
			connection_changed.emit(false)
			print("[SRD-VIEWER][WS] Disconnected from ", ws_url)
		_connecting = false
		_reconnect_timer += delta
		if _reconnect_timer >= RECONNECT_INTERVAL_SEC:
			_reconnect_timer = 0.0
			_start_connect()
		return

	_peer.poll()
	state = _peer.get_ready_state()

	if state == WebSocketPeer.STATE_OPEN:
		if not _connected:
			_connected = true
			_connecting = false
			_ping_timer = 0.0
			connection_changed.emit(true)
			print("[SRD-VIEWER][WS] Connected to ", ws_url)
		_ping_timer += delta
		if _ping_timer >= PING_INTERVAL_SEC:
			_ping_timer = 0.0
			_peer.send_text("ping")
		while _peer.get_available_packet_count() > 0:
			var raw := _peer.get_packet().get_string_from_utf8()
			_handle_message(raw)


func _start_connect() -> void:
	if _connecting:
		return
	_peer = WebSocketPeer.new()
	var err := _peer.connect_to_url(ws_url)
	if err != OK:
		_connecting = false
		return
	_connecting = true


func _handle_message(raw: String) -> void:
	var parsed = JSON.parse_string(raw)
	if not (parsed is Dictionary):
		return
	var msg: Dictionary = parsed
	var msg_type := String(msg.get("type", ""))
	match msg_type:
		"snapshot":
			snapshot_received.emit(msg)
		"mouth":
			mouth_received.emit(msg)
		"error":
			push_warning("[SRD-VIEWER][WS] Server refused connection: " + String(msg.get("code", "")))


func _exit_tree() -> void:
	if _peer.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_peer.close(1000, "viewer_closed")
		_peer.poll()
