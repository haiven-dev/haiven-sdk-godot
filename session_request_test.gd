# `HaivenSession.request`: a realtime request awaited the way a generated REST
# method is, over a scripted socket.
#
# Each request runs in a lambda coroutine that records what `request` returned,
# so the test can feed frames and poll between the call and its result.
extends SceneTree

const Session := preload("res://addons/haiven/haiven_session.gd")

var failures: Array[String] = []
var checks := 0


## The polling surface of a WebSocketPeer, scripted.
class ScriptedSocket:
	extends RefCounted

	var ready_state := WebSocketPeer.STATE_OPEN
	var inbox: Array[String] = []
	var sent: Array[Dictionary] = []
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

	func close(code: int = 1000, reason: String = "") -> void:
		finish(code, reason)

	func finish(code: int, reason: String) -> void:
		close_code = code
		close_reason = reason
		ready_state = WebSocketPeer.STATE_CLOSED

	func get_close_code() -> int:
		return close_code

	func get_close_reason() -> String:
		return close_reason

	func serve(frame: Dictionary) -> void:
		inbox.append(JSON.stringify(frame))

	func last(type: String) -> Dictionary:
		for index in range(sent.size() - 1, -1, -1):
			if sent[index].get("type") == type:
				return sent[index]
		return {}


func check(what: String, condition: bool) -> void:
	checks += 1
	if not condition:
		failures.append(what)


func _authenticated(socket: ScriptedSocket) -> RefCounted:
	var counter := [0]
	var next_id := func() -> String:
		counter[0] += 1
		return "rq-%d" % counter[0]
	var session: RefCounted = Session.new(socket, func() -> String: return "token", next_id)
	session.poll()
	socket.serve({"type": "auth.success", "requestId": "", "success": true})
	session.poll()
	return session


## Starts `request` and returns the box its result lands in.
func _start(session: RefCounted, type: String, payload: Variant = null, timeout_ms: int = 0) -> Dictionary:
	var box := {"done": false}
	var run := func() -> void:
		box["value"] = await session.request(type, payload, timeout_ms)
		box["done"] = true
	run.call()
	return box


func _initialize() -> void:
	_resolves_with_payload()
	_waits_for_handshake()
	_refusal()
	_follows_resend_after_expiry()
	_close_settles_waiters()
	_closed_session()
	_timeout()
	_timed_out_written_request_is_never_resent()
	_expired_before_the_handshake_is_never_written()
	_handler_closes_on_the_reply()
	_report()


func _resolves_with_payload() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var listed := _start(session, "notifications.list")
	var sent := socket.last("notifications.list")
	check("the request is sent at once on a usable session", not sent.is_empty())
	check("a request without a payload sends none", not sent.has("payload"))
	check("nothing is returned before the reply", not listed["done"])

	socket.serve({"type": "notifications.list", "requestId": "someone-else", "success": true, "payload": [1]})
	session.poll()
	check("another request's reply does not settle it", not listed["done"])

	socket.serve(
		{"type": "notifications.list", "requestId": sent["requestId"], "success": true, "payload": []}
	)
	session.poll()
	check("the reply settles it", listed["done"])
	check("with the reply's payload", listed.get("value") is Array and (listed["value"] as Array).is_empty())

	var read := _start(session, "notifications.read", {"kind": "chat"})
	var read_sent := socket.last("notifications.read")
	check("the payload is sent", read_sent.get("payload") == {"kind": "chat"})
	socket.serve({"type": "notifications.read", "requestId": read_sent["requestId"], "success": true})
	session.poll()
	check("a reply without a payload returns null", read["done"] and read.get("value") == null)


func _waits_for_handshake() -> void:
	var socket := ScriptedSocket.new()
	var session: RefCounted = Session.new(socket, func() -> String: return "token")

	var pinged := _start(session, "ping")
	check("nothing is written before the socket opens", socket.sent.is_empty())
	session.poll()
	check("auth goes first", socket.sent.size() == 1 and socket.sent[0].get("type") == "auth")
	socket.serve({"type": "auth.success", "requestId": "", "success": true})
	session.poll()
	var ping := socket.last("ping")
	check("the queued request follows the handshake", not ping.is_empty())
	socket.serve({"type": "pong", "requestId": ping["requestId"], "success": true})
	session.poll()
	check("pong settles ping with null", pinged["done"] and pinged.get("value") == null)


func _refusal() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var sent_box := _start(session, "chat.send", {"channelId": "c1", "content": "hi"})
	var sent := socket.last("chat.send")
	socket.serve(
		{"type": "chat.send", "requestId": sent["requestId"], "success": false, "error": "not_channel_member"}
	)
	session.poll()
	var error: Variant = sent_box.get("value")
	check("a refusal returns a RequestError", error is Session.RequestError)
	if error is Session.RequestError:
		check("refused", error.failure == Session.RequestFailure.REFUSED)
		check("with the request type", error.type == "chat.send")
		check("with the request id", error.request_id == sent["requestId"])
		check("with the code", error.code == "not_channel_member")
		check("a known code is recognised", error.is_recognised())
		check("with guidance", error.guidance != null and not error.guidance.next_step.is_empty())
		check("with the frame", error.frame.get("success") == false)

	var later := _start(session, "notifications.list")
	socket.serve(
		{
			"type": "notifications.list",
			"requestId": socket.last("notifications.list")["requestId"],
			"success": false,
			"error": "minted_later",
		}
	)
	session.poll()
	var unknown: Variant = later.get("value")
	check(
		"a code minted later is kept, unrecognised",
		unknown is Session.RequestError and unknown.code == "minted_later" and not unknown.is_recognised(),
	)


func _follows_resend_after_expiry() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var listed := _start(session, "notifications.list")
	var sent := socket.last("notifications.list")
	socket.serve(
		{"type": "auth.expired", "requestId": sent["requestId"], "success": false, "error": "expired_token"}
	)
	session.poll()
	check("a correlated expiry is not the caller's refusal", not listed["done"])
	socket.serve({"type": "auth.success", "requestId": socket.last("auth")["requestId"], "success": true})
	session.poll()
	var resent := socket.sent.filter(func(f: Dictionary) -> bool: return f.get("type") == "notifications.list")
	check("the refused request is resent under its id", resent.size() == 2 and resent[1]["requestId"] == sent["requestId"])
	socket.serve(
		{"type": "notifications.list", "requestId": sent["requestId"], "success": true, "payload": []}
	)
	session.poll()
	check("the resent request's reply settles it", listed["done"] and listed.get("value") is Array)


func _close_settles_waiters() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var first := _start(session, "notifications.list")
	var second := _start(session, "ping")
	socket.finish(1008, "credential_revoked")
	session.poll()
	for box: Dictionary in [first, second]:
		var error: Variant = box.get("value")
		check("a close settles every waiting request", box["done"] and error is Session.RequestError)
		if error is Session.RequestError:
			check("as closed", error.failure == Session.RequestFailure.CLOSED)
			check("with the close guidance", error.guidance != null and error.guidance == session.close_guidance)


func _closed_session() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)
	session.close()
	session.poll()

	var before := socket.sent.size()
	var box := _start(session, "ping")
	check("a closed session returns at once", box["done"])
	check(
		"as closed",
		box.get("value") is Session.RequestError and box["value"].failure == Session.RequestFailure.CLOSED,
	)
	check("and sends nothing", socket.sent.size() == before)


func _timeout() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var slow := _start(session, "notifications.list", null, 1)
	var sent := socket.last("notifications.list")
	OS.delay_msec(5)
	session.poll()
	check(
		"no reply in time returns a timeout",
		slow["done"] and slow.get("value") is Session.RequestError
		and slow["value"].failure == Session.RequestFailure.TIMED_OUT,
	)
	socket.serve(
		{"type": "notifications.list", "requestId": sent["requestId"], "success": true, "payload": []}
	)
	session.poll()
	check("a late reply changes nothing", slow["value"] is Session.RequestError)

	# Timed out while the session was not usable yet: the queued frame is dropped.
	var pending_socket := ScriptedSocket.new()
	var pending_session: RefCounted = Session.new(pending_socket, func() -> String: return "token")
	var dropped := _start(pending_session, "notifications.list", null, 1)
	var kept := _start(pending_session, "ping")
	OS.delay_msec(5)
	pending_session.poll()
	check(
		"a request timed out before the handshake times out",
		dropped["done"] and dropped.get("value") is Session.RequestError
		and dropped["value"].failure == Session.RequestFailure.TIMED_OUT,
	)
	pending_socket.serve({"type": "auth.success", "requestId": "", "success": true})
	pending_session.poll()
	var types := pending_socket.sent.map(func(f: Dictionary) -> String: return f.get("type"))
	check("and its queued frame is never sent", types == ["auth", "ping"])
	pending_socket.serve({"type": "pong", "requestId": pending_socket.last("ping")["requestId"], "success": true})
	pending_session.poll()
	check("while the other queued request still completes", kept["done"] and kept.get("value") == null)

	var patient := _start(session, "ping")
	OS.delay_msec(5)
	session.poll()
	check("without a timeout, a request keeps waiting", not patient["done"])
	session.close()
	session.poll()
	check("until the session closes", patient["done"])


func _count_sent(socket: ScriptedSocket, type: String) -> int:
	return socket.sent.filter(func(f: Dictionary) -> bool: return f.get("type") == type).size()


# A written request whose wait timed out is not resent by recovery: neither for a
# correlated auth.expired nor for a loss report that names it.
func _timed_out_written_request_is_never_resent() -> void:
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)

	var refused := _start(session, "chat.send", {"channelId": "c1", "content": "hi"}, 1)
	var refused_id: String = socket.last("chat.send")["requestId"]
	OS.delay_msec(5)
	session.poll()
	check("the written request timed out", refused["done"])
	socket.serve(
		{"type": "auth.expired", "requestId": refused_id, "success": false, "error": "expired_token"}
	)
	session.poll()
	socket.serve({"type": "auth.success", "requestId": socket.last("auth")["requestId"], "success": true})
	session.poll()
	check("a correlated expiry does not resend it after the re-auth", _count_sent(socket, "chat.send") == 1)

	var dropped := _start(session, "notifications.list", null, 1)
	var dropped_id: String = socket.last("notifications.list")["requestId"]
	var kept := _start(session, "ping")
	OS.delay_msec(5)
	session.poll()
	check("the second written request timed out", dropped["done"])
	socket.serve(
		{
			"type": "auth.expired.dropped",
			"requestId": "",
			"success": true,
			"payload": {"count": 2, "types": [], "requestIds": [dropped_id], "truncated": true},
		}
	)
	session.poll()
	check("a loss report naming it does not resend it", _count_sent(socket, "notifications.list") == 1)
	check("the request still waiting is resent", _count_sent(socket, "ping") == 2)
	socket.serve({"type": "pong", "requestId": socket.last("ping")["requestId"], "success": true})
	session.poll()
	check("and settles", kept["done"])


# A queued request whose deadline passes is not written by an auth.success that
# arrives in the same poll that times it out, and neither is a recovered one.
func _expired_before_the_handshake_is_never_written() -> void:
	var socket := ScriptedSocket.new()
	var session: RefCounted = Session.new(socket, func() -> String: return "token")
	session.poll()
	var late := _start(session, "chat.send", {"channelId": "c1", "content": "hi"}, 1)
	var kept := _start(session, "ping")
	OS.delay_msec(5)
	socket.serve({"type": "auth.success", "requestId": "", "success": true})
	session.poll()
	check(
		"a request whose deadline passed before the handshake times out",
		late["done"] and late.get("value") is Session.RequestError
		and late["value"].failure == Session.RequestFailure.TIMED_OUT,
	)
	check("and the handshake in the same poll does not write it", _count_sent(socket, "chat.send") == 0)
	check("while the other queued request is written", _count_sent(socket, "ping") == 1)
	socket.serve({"type": "pong", "requestId": socket.last("ping")["requestId"], "success": true})
	session.poll()
	check("and completes", kept["done"] and kept.get("value") == null)

	# Recovery: a loss report read in the same poll as the deadline does not
	# resend the request it times out.
	var listed := _start(session, "notifications.list", null, 1)
	var listed_id: String = socket.last("notifications.list")["requestId"]
	OS.delay_msec(5)
	socket.serve(
		{
			"type": "auth.expired.dropped",
			"requestId": "",
			"success": true,
			"payload": {"count": 1, "types": [], "requestIds": [listed_id], "truncated": false},
		}
	)
	session.poll()
	check("a recovered request past its deadline times out", listed["done"])
	check("without being resent", _count_sent(socket, "notifications.list") == 1)


func _handler_closes_on_the_reply() -> void:
	# A handler that closes the session (and polls the close through) while the
	# reply is being delivered must not turn the answered request into a close.
	var socket := ScriptedSocket.new()
	var session := _authenticated(socket)
	var closer := func(frame: Dictionary) -> void:
		if frame.get("type") == "notifications.list":
			session.close()
			session.poll()
	session.frame_received.connect(closer)
	var listed := _start(session, "notifications.list")
	socket.serve(
		{
			"type": "notifications.list",
			"requestId": socket.last("notifications.list")["requestId"],
			"success": true,
			"payload": [],
		}
	)
	session.poll()
	check("a handler that closes on the reply leaves it answered", listed["done"] and listed.get("value") is Array)
	check("and the session closed", session.state == Session.State.CLOSED)
	# The handler captures the session; disconnect it so the two are freed.
	session.frame_received.disconnect(closer)

	var refusing_socket := ScriptedSocket.new()
	var refusing := _authenticated(refusing_socket)
	var refusing_closer := func(frame: Dictionary) -> void:
		if frame.get("type") == "chat.send":
			refusing.close()
			refusing.poll()
	refusing.reply_received.connect(refusing_closer)
	var sent := _start(refusing, "chat.send", {"channelId": "c1", "content": "hi"})
	refusing_socket.serve(
		{
			"type": "chat.send",
			"requestId": refusing_socket.last("chat.send")["requestId"],
			"success": false,
			"error": "not_channel_member",
		}
	)
	refusing.poll()
	var refusal: Variant = sent.get("value")
	check(
		"a handler that closes on a refusal leaves the refusal",
		refusal is Session.RequestError and refusal.failure == Session.RequestFailure.REFUSED
		and refusal.code == "not_channel_member",
	)
	refusing.reply_received.disconnect(refusing_closer)


func _report() -> void:
	if failures.is_empty():
		print("ok   GDScript session requests")
		print("HAIVEN_TEST_PASS session_request %d" % checks)
		quit(0)
		return
	for failure in failures:
		print("FAIL ", failure)
	quit(1)
