# Runner #4 of the client corpus: HaivenSession against a scripted server.
#
# gaming-client/v0 (conformance/gaming-client/v0) scripts exactly the frames a server sends.
# This drives the addon's session through a scripted socket that answers the
# same polling calls a WebSocketPeer does, and asserts what the session wrote
# and what it handed to its caller -- the scenarios the TypeScript, C# and C++
# runners execute against their own session cores. What the session asks of the
# credential owner, through credential_action_required, is what the runner
# reports to expectCredential. The suite is read from HAIVEN_CLIENT_SUITE because
# the project is copied out of the repository.
#
# A `rest` step hands a scripted HTTP response to the HTTP transport's own
# response handling and keeps the HaivenRestError it settles with. A `configure`
# step constructs a HaivenConfig from a game's configuration. An
# `expect_guidance` step reads the guidance on the latest error the addon
# handed over for a surface and code: that HaivenRestError, a delivered error
# frame, the session's close, or the refused configuration.
extends SceneTree

const Session := preload("res://addons/haiven/haiven_session.gd")
const Protocol := preload("res://addons/haiven/haiven_protocol.gd")
const HttpTransport := preload("res://addons/haiven/haiven_http_transport.gd")
const RestError := preload("res://addons/haiven/haiven_rest_error.gd")
const Config := preload("res://addons/haiven/haiven_config.gd")
const Table := preload("res://addons/haiven/haiven_guidance.gd")
const ErrorCode := preload("res://addons/haiven/haiven_error_code.gd")
const WsErrorCode := preload("res://addons/haiven/haiven_ws_error_code.gd")

## The names this runner answers to in a scenario's `waivers`.
const RUNNER := "godot-headless"
const PROFILE := "gaming/godot"

## The credentials a scenario names: the one its first socket starts with, and
## the one a new handoff returns.
const CREDENTIALS := {
	"original": "scripted-token",
	"handedOff": "handed-off-token",
}


## The transport a scenario drives: the polling surface of a WebSocketPeer.
class ScriptedSocket:
	extends RefCounted

	var ready_state := WebSocketPeer.STATE_CONNECTING
	var sent: Array[Dictionary] = []
	var inbox: Array[String] = []
	var close_code := 1000
	var close_reason := ""

	func poll() -> void:
		pass

	func get_ready_state() -> int:
		return ready_state

	func get_available_packet_count() -> int:
		return inbox.size()

	func get_packet() -> PackedByteArray:
		return inbox.pop_front().to_utf8_buffer()

	func send_text(text: String) -> int:
		sent.append(JSON.parse_string(text))
		return OK

	func close(_code: int = 1000, _reason: String = "") -> void:
		ready_state = WebSocketPeer.STATE_CLOSED

	func get_close_code() -> int:
		return close_code

	func get_close_reason() -> String:
		return close_reason


const STATES := {
	Session.State.PENDING: "pending",
	Session.State.AUTHENTICATED: "authenticated",
	Session.State.EXPIRED: "expired",
	Session.State.CLOSED: "closed",
}


func _initialize() -> void:
	var path := OS.get_environment("HAIVEN_CLIENT_SUITE")
	var suite: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(suite) != TYPE_DICTIONARY:
		print("FAIL could not read the client suite at %s" % path)
		quit(1)
		return

	var claimed := [RUNNER, PROFILE, String(suite.get("lifecycle", ""))]
	var failures: Array[String] = []
	var ran := 0
	for scenario in suite.get("scenarios", []):
		var waivers: Dictionary = scenario.get("waivers", {})
		var waived := false
		for name in claimed:
			if waivers.has(name):
				print("waived %s: %s" % [scenario.get("id"), waivers[name]])
				waived = true
		if waived:
			continue
		ran += 1
		var failure := _run(scenario)
		if failure != "":
			failures.append("%s: %s" % [scenario.get("id"), failure])

	if ran == 0:
		failures.append("the suite has no scenario this runner can run")
	for failure in failures:
		print("FAIL " + failure)
	if failures.is_empty():
		print("ok   GDScript client conformance (gaming-client/v0), %d scenarios" % ran)
		print("HAIVEN_TEST_PASS client %d" % ran)
		quit(0)
	else:
		quit(1)


## Replaces every {"ref": alias} with the request id bound to that alias.
func _resolve(value: Variant, bound: Dictionary) -> Variant:
	if typeof(value) == TYPE_DICTIONARY:
		if value.size() == 1 and value.has("ref"):
			return bound[value["ref"]]
		var copy := {}
		for key in value:
			copy[key] = _resolve(value[key], bound)
		return copy
	if typeof(value) == TYPE_ARRAY:
		var items := []
		for item in value:
			items.append(_resolve(item, bound))
		return items
	return value


## The corpus name of a credential action.
func _action_name(action: int) -> String:
	match action:
		Protocol.CredentialAction.CLEAR:
			return "clear"
		Protocol.CredentialAction.RETRY_FRESH_SOCKET:
			return "retryFreshSocket"
	return "retain"


## Runs one scenario; returns the failure, or an empty string.
func _run(scenario: Dictionary) -> String:
	# The credential the next handshake offers; a new handoff replaces it.
	var token := [CREDENTIALS["original"]]
	var counter := [0]
	var delivered: Array[Dictionary] = []
	# The guidance the sessions handed over with each error frame, newest last:
	# [code, guidance].
	var errors: Array = []
	# The latest REST error and refused configuration, for expect_guidance.
	var latest := {"rest": null, "config": null}
	# What the sessions asked of the credential owner, in order.
	var asked: Array[String] = []
	var answered := 0
	var connect_session := func() -> Array:
		var next_socket := ScriptedSocket.new()
		var next_session := Session.new(
			next_socket,
			func() -> String: return token[0],
			func() -> String:
				counter[0] += 1
				return "rq-%d" % counter[0]
		)
		next_session.frame_received.connect(func(frame: Dictionary) -> void: delivered.append(frame))
		next_session.error_received.connect(
			func(code: String, guidance: RefCounted, _frame: Dictionary) -> void: errors.append([code, guidance])
		)
		next_session.credential_action_required.connect(
			func(action: int) -> void: asked.append(_action_name(action))
		)
		return [next_socket, next_session]
	var connected: Array = connect_session.call()
	var socket: ScriptedSocket = connected[0]
	var session: Session = connected[1]
	var bound := {}
	var read := 0
	var seen := 0
	var steps: Array = scenario.get("steps", [])

	for index in steps.size():
		var step: Dictionary = steps[index]
		var verb: String = step.get("do", "")
		var at := "step %d (%s)" % [index + 1, verb]
		match verb:
			"open":
				socket.ready_state = WebSocketPeer.STATE_OPEN
				session.poll()
			"call":
				session.send(step.get("type"), step.get("payload"))
			"serve":
				socket.inbox.append(JSON.stringify(_resolve(step.get("frame"), bound)))
				session.poll()
			"expectSent":
				if read >= socket.sent.size():
					return "%s: expected a %s and nothing was written" % [at, step.get("type")]
				var frame: Dictionary = socket.sent[read]
				read += 1
				if frame.get("type") != step.get("type"):
					return "%s: wrote %s" % [at, frame.get("type")]
				var request_id: String = frame.get("requestId", "")
				if step.has("bind"):
					bound[step["bind"]] = request_id
				if step.has("same") and bound.get(step["same"]) != request_id:
					return "%s: wrote %s, not %s" % [at, request_id, step["same"]]
				if step.has("credential"):
					if not CREDENTIALS.has(step["credential"]):
						return "%s: unknown credential %s" % [at, step["credential"]]
					if str(frame.get("payload")) != CREDENTIALS[step["credential"]]:
						return "%s: did not offer the %s credential" % [at, step["credential"]]
			"expectQuiet":
				if read < socket.sent.size():
					return "%s: also wrote a %s" % [at, socket.sent[read].get("type")]
			"expectState":
				var state: String = STATES[session.state]
				if state != step.get("state"):
					return "%s: is %s" % [at, state]
			"expectDelivered":
				var found := seen
				while found < delivered.size() and delivered[found].get("type") != step.get("type"):
					found += 1
				if found == delivered.size():
					return "%s: no %s was handed to the caller" % [at, step.get("type")]
				var frame: Dictionary = delivered[found]
				seen = found + 1
				if step.has("error") and frame.get("error") != step["error"]:
					return "%s: error %s" % [at, frame.get("error")]
			"close":
				socket.close_code = int(step.get("code"))
				socket.close_reason = str(step.get("reason", ""))
				socket.ready_state = WebSocketPeer.STATE_CLOSED
				session.poll()
			"reconnect":
				match step.get("credential"):
					"kept":
						pass
					"handedOff":
						token[0] = CREDENTIALS["handedOff"]
					_:
						return "%s: unknown credential %s" % [at, step.get("credential")]
				session.close()
				connected = connect_session.call()
				socket = connected[0]
				session = connected[1]
				read = 0
			"expectCredential":
				var expected: String = step.get("action", "")
				if expected == "retain":
					if answered < asked.size():
						return "%s: asked to %s" % [at, asked[answered]]
				else:
					if answered >= asked.size():
						return "%s: asked nothing" % at
					var action := asked[answered]
					answered += 1
					if action != expected:
						return "%s: asked to %s" % [at, action]
			"rest":
				var answered_with := _rest(int(step.get("status")), step.get("code"), step.get("reason"))
				if answered_with == null:
					if int(step.get("status")) >= 400:
						return "%s: a %d did not fail the request" % [at, int(step.get("status"))]
				else:
					if answered_with.status_code != int(step.get("status")):
						return "%s: failed with another status" % at
					latest["rest"] = answered_with
			"configure":
				var config := Config.new(step.get("config", {}))
				if step.has("error"):
					if config.is_valid():
						return "%s: construction did not fail" % at
					if config.error_code != step["error"]:
						return "%s: failed with %s" % [at, config.error_code]
					latest["config"] = config
				elif not config.is_valid():
					return "%s: construction failed with %s" % [at, config.error_code]
				elif step.has("urls"):
					var derived := {
						"rest": config.rest_url,
						"realtime": config.realtime_url,
						"sign_in": config.sign_in_url,
						"exchange": config.exchange_url,
					}
					if derived != step["urls"]:
						return "%s: derived %s" % [at, derived]
			"expect_guidance":
				var code := str(step.get("code"))
				var guidance: RefCounted = null
				# Whether the code reports itself recognised, on the surfaces whose
				# codes are open values; null where the surface does not say.
				var recognised: Variant = null
				match step.get("surface"):
					"rest":
						var rest: RestError = latest["rest"]
						if rest == null or rest.code != code:
							return "%s: no REST error with that code" % at
						guidance = rest.guidance
						recognised = ErrorCode.is_recognised(rest.code)
					"http-status":
						var rest: RestError = latest["rest"]
						if rest == null or rest.code != "" or str(rest.status_code) != code:
							return "%s: no REST error without a body for that status" % at
						guidance = rest.guidance
					"ws":
						for index_back in range(errors.size() - 1, -1, -1):
							if errors[index_back][0] == code:
								guidance = errors[index_back][1]
								break
						if guidance == null:
							return "%s: no frame with that error was handed to the caller" % at
						recognised = WsErrorCode.is_recognised(code)
					"ws-close":
						if "%d:%s" % [socket.close_code, socket.close_reason] != code or session.state != Session.State.CLOSED:
							return "%s: the session did not close so" % at
						guidance = session.close_guidance
					"sdk":
						var config: Config = latest["config"]
						if config == null or config.error_code != code:
							return "%s: no SDK error with that code" % at
						guidance = config.guidance
					_:
						return "%s: unknown surface %s" % [at, step.get("surface")]
				if step.has("recognised"):
					if recognised == null:
						return "%s: a %s code reports no recognition" % [at, step.get("surface")]
					if recognised != bool(step["recognised"]):
						return "%s: recognised is %s" % [at, recognised]
				var problem := _check_guidance(guidance, step)
				if problem != "":
					return "%s: %s" % [at, problem]
			_:
				return "%s: unknown step" % at
	return ""


## Settles a scripted response through the HTTP transport's own response
## handling: the error envelope `{code, message}` (with `reason` when given) when
## a code is given, no body otherwise. Returns the HaivenRestError, or null for a
## success.
func _rest(status: int, code: Variant, reason: Variant = null) -> RestError:
	var transport := HttpTransport.new("https://scripted.invalid/v0")
	var state := HttpTransport.RequestState.new()
	var settled := [null]
	state.settled.connect(func(value: Variant) -> void: settled[0] = value)
	var refusal := {"code": code, "message": "scripted"}
	if reason != null:
		refusal["reason"] = reason
	var body := "" if code == null else JSON.stringify(refusal)
	transport._on_request_completed(
		HTTPRequest.RESULT_SUCCESS,
		status,
		PackedStringArray(["Content-Type: application/json"] if code != null else []),
		body.to_utf8_buffer(),
		state,
	)
	transport.free()
	return settled[0] if settled[0] is RestError else null


## Why [param guidance] does not satisfy an expect_guidance step, or "".
func _check_guidance(guidance: RefCounted, step: Dictionary) -> String:
	if guidance == null:
		return "the error carries no guidance"
	var id: String = guidance.get("id")
	if id != step.get("id"):
		return "guidance id %s" % id
	if step.has("action") and guidance.get("action") != step["action"]:
		return "guidance action %s" % guidance.get("action")
	var next_step: String = guidance.get("next_step")
	var docs_url: String = guidance.get("docs_url")
	if next_step.strip_edges().is_empty():
		return "empty next step"
	if not docs_url.begins_with("https://") or docs_url.length() <= "https://".length():
		return "docs URL %s is not absolute https" % docs_url
	if not Table.RECORDS.has(id):
		return "guidance %s is not in the registry" % id
	if not docs_url.ends_with(String(Table.RECORDS[id]["docs"])):
		return "docs URL does not end in %s" % Table.RECORDS[id]["docs"]
	for credential: String in CREDENTIALS.values():
		if next_step.contains(credential) or docs_url.contains(credential):
			return "guidance carries a credential"
	return ""
