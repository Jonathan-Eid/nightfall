extends RefCounted
## Opt-in developer bridge. Other builds don't expose the control.
const LOOPBACK_URL := "http://127.0.0.1:47952/choose-display"
const ARGUMENT := "--nf-display-switch="
var _token := ""

func configure(arguments: PackedStringArray) -> bool:
	_token = ""
	for arg in arguments:
		if not arg.begins_with(ARGUMENT): continue
		var value := arg.trim_prefix(ARGUMENT)
		if value.length() != 64 or not value.is_valid_hex_number(): return false
		_token = value
		return true
	return false

func headers() -> PackedStringArray:
	return PackedStringArray() if _token.is_empty() else PackedStringArray(["Authorization: Bearer " + _token])

func accepted(result: int, status: int) -> bool:
	return result == HTTPRequest.RESULT_SUCCESS and status == 202

func choose_display(owner: Node) -> bool:
	if _token.is_empty() or not is_instance_valid(owner): return false
	var request := HTTPRequest.new()
	request.timeout = 3.0
	request.body_size_limit = 1024
	request.max_redirects = 0
	owner.add_child(request)
	if request.request(LOOPBACK_URL, headers(), HTTPClient.METHOD_POST) != OK:
		request.queue_free()
		return false
	var result: Array = await request.request_completed
	request.queue_free()
	return accepted(result[0], result[1])
