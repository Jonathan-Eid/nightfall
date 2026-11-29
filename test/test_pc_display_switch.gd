extends SceneTree

func _initialize() -> void:
	var script := load("res://src/pc_display_switch.gd") as Script
	if script == null:
		push_error("Display switch client is missing")
		quit(1)
		return
	var client = script.new()
	var token := "0123456789abcdef".repeat(4)
	if not client.configure(PackedStringArray(["--nf-display-switch=" + token])):
		quit(1)
		return
	var passes: bool = client.headers() == PackedStringArray(["Authorization: Bearer " + token]) \
		and client.accepted(HTTPRequest.RESULT_SUCCESS, 202) \
		and not client.accepted(HTTPRequest.RESULT_SUCCESS, 403) \
		and not client.accepted(HTTPRequest.RESULT_TIMEOUT, 202) \
		and not client.configure(PackedStringArray(["--nf-display-switch=invalid"])) \
		and client.headers().is_empty()
	if not passes: push_error("Display switch must be authenticated and only accept HTTP 202")
	quit(0 if passes else 1)
