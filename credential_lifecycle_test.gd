# What an authenticated transport result means for the credential behind it.
#
# The rules first, as pure functions on HaivenProtocol, then the session
# raising them through `credential_action_required` over a scripted socket: a
# live `auth.failure` of `invalid_token` or `unauthorized` asks for one retry on
# a fresh socket; that fresh handshake's `1008 unauthorized` clears the
# credential, while `1013 auth_unavailable` and a success keep it; and
# `1008 unauthorized` clears only when it closes the first handshake.
extends SceneTree

const Protocol := preload("res://addons/haiven/haiven_protocol.gd")
const Session := preload("res://addons/haiven/haiven_session.gd")

const RETAIN := Protocol.CredentialAction.RETAIN
const CLEAR := Protocol.CredentialAction.CLEAR
const RETRY := Protocol.CredentialAction.RETRY_FRESH_SOCKET

var failures: Array[String] = []
var checks := 0


## The polling surface of a WebSocketPeer, scripted, with the close the server sends.
class ScriptedSocket:
	extends RefCounted

	var ready_state := WebSocketPeer.STATE_OPEN
	var inbox: Array[String] = []
	var sent: Array[Dictionary] = []
	var close_code := 1000
	var close_reason := ""
	var close_calls := 0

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
		close_calls += 1
		ready_state = WebSocketPeer.STATE_CLOSED

	## The server closes the socket with this code and reason.
	func finish(code: int, reason: String) -> void:
		close_code = code
		close_reason = reason
		ready_state = WebSocketPeer.STATE_CLOSED

	func get_close_code() -> int:
		return close_code

	func get_close_reason() -> String:
		return close_reason


func check(what: String, condition: bool) -> void:
	checks += 1
	if not condition:
		failures.append(what)


func _initialize() -> void:
	_rules()
	_retry_then_clear()
	_retry_then_keep()
	_first_handshake_only()
	_report()


func _rules() -> void:
	check("REST 401 clears", Protocol.credential_action_for_http_status(401) == CLEAR)
	check("REST 403 keeps", Protocol.credential_action_for_http_status(403) == RETAIN)
	check("a transport failure keeps", Protocol.credential_action_for_http_status(0) == RETAIN)

	check(
		"first-handshake 1008 unauthorized clears",
		Protocol.credential_action_for_socket_close(true, 1008, "unauthorized") == CLEAR,
	)
	check(
		"live 1008 unauthorized keeps",
		Protocol.credential_action_for_socket_close(false, 1008, "unauthorized") == RETAIN,
	)
	check(
		"first-handshake 1008 credential_revoked clears",
		Protocol.credential_action_for_socket_close(true, 1008, "credential_revoked") == CLEAR,
	)
	check(
		"live 1008 credential_revoked clears",
		Protocol.credential_action_for_socket_close(false, 1008, "credential_revoked") == CLEAR,
	)
	check(
		"1013 auth_unavailable keeps",
		Protocol.credential_action_for_socket_close(true, 1013, "auth_unavailable") == RETAIN,
	)
	check(
		"a transport close keeps",
		Protocol.credential_action_for_socket_close(false, 1006, "") == RETAIN,
	)
	check(
		"another 1008 reason keeps",
		Protocol.credential_action_for_socket_close(true, 1008, "parental_consent_denied") == RETAIN,
	)
	check(
		"a reason means nothing off 1008",
		Protocol.credential_action_for_socket_close(true, 1000, "unauthorized") == RETAIN,
	)

	check(
		"same-socket invalid_token retries on a fresh socket",
		Protocol.credential_action_for_authentication_failure("invalid_token") == RETRY,
	)
	check(
		"same-socket unauthorized retries on a fresh socket",
		Protocol.credential_action_for_authentication_failure("unauthorized") == RETRY,
	)
	check(
		"another auth.failure code keeps",
		Protocol.credential_action_for_authentication_failure("rate_limited") == RETAIN,
	)
	check(
		"an auth.failure without a code keeps",
		Protocol.credential_action_for_authentication_failure("") == RETAIN,
	)


## A session over a scripted socket, recording every credential action it raises.
func _session(socket: ScriptedSocket, actions: Array[int]) -> RefCounted:
	var session := Session.new(socket, func() -> String: return "same-token")
	session.credential_action_required.connect(func(action: int) -> void: actions.append(action))
	return session


## Authenticates, lapses, and has the re-auth refused with `code`.
func _refused_live(code: String, actions: Array[int]) -> Array:
	var socket := ScriptedSocket.new()
	var session := _session(socket, actions)
	socket.inbox.append('{"type":"auth.success","requestId":"","success":true}')
	socket.inbox.append('{"type":"auth.expired","requestId":"","success":false}')
	socket.inbox.append('{"type":"auth.failure","requestId":"","success":false,"error":"%s"}' % code)
	session.poll()
	return [socket, session]


func _retry_then_clear() -> void:
	var actions: Array[int] = []
	var refused := _refused_live("invalid_token", actions)
	var socket: ScriptedSocket = refused[0]
	var session: RefCounted = refused[1]
	check("live invalid_token asks for one fresh-socket retry", actions == [RETRY])
	check("the refusing socket stays expired", session.state == Session.State.EXPIRED)

	# The owner closes the refusing socket. Its own close asks for nothing.
	session.close()
	session.poll()
	check("the refusing socket is closed by its owner", socket.close_calls == 1)
	check("closing the refusing socket asks for nothing more", actions == [RETRY])

	# The same credential, once more, as the first frame of a new socket.
	var fresh_actions: Array[int] = []
	var fresh_socket := ScriptedSocket.new()
	var fresh := _session(fresh_socket, fresh_actions)
	fresh.poll()
	check(
		"the fresh socket offers the credential as its first frame",
		fresh_socket.sent.size() == 1 and fresh_socket.sent[0].get("type") == Protocol.AUTH,
	)
	fresh_socket.finish(1008, "unauthorized")
	fresh.poll()
	check("the fresh handshake's 1008 unauthorized clears", fresh_actions == [CLEAR])


func _retry_then_keep() -> void:
	var actions: Array[int] = []
	_refused_live("unauthorized", actions)
	check("live unauthorized asks for one fresh-socket retry", actions == [RETRY])

	var unavailable_actions: Array[int] = []
	var unavailable_socket := ScriptedSocket.new()
	var unavailable := _session(unavailable_socket, unavailable_actions)
	unavailable.poll()
	unavailable_socket.finish(1013, "auth_unavailable")
	unavailable.poll()
	check("the fresh handshake's 1013 keeps the credential", unavailable_actions.is_empty())

	var accepted_actions: Array[int] = []
	var accepted_socket := ScriptedSocket.new()
	var accepted := _session(accepted_socket, accepted_actions)
	accepted_socket.inbox.append('{"type":"auth.success","requestId":"","success":true}')
	accepted.poll()
	check("a fresh handshake that succeeds keeps the credential", accepted_actions.is_empty())

	var other_actions: Array[int] = []
	_refused_live("invalid_payload", other_actions)
	check("another live auth.failure code asks for nothing", other_actions.is_empty())


func _first_handshake_only() -> void:
	var live_actions: Array[int] = []
	var live_socket := ScriptedSocket.new()
	var live := _session(live_socket, live_actions)
	live_socket.inbox.append('{"type":"auth.success","requestId":"","success":true}')
	live.poll()
	live_socket.finish(1008, "unauthorized")
	live.poll()
	check("1008 unauthorized past the first handshake keeps", live_actions.is_empty())

	var revoked_actions: Array[int] = []
	var revoked_socket := ScriptedSocket.new()
	var revoked := _session(revoked_socket, revoked_actions)
	revoked_socket.inbox.append('{"type":"auth.success","requestId":"","success":true}')
	revoked.poll()
	revoked_socket.finish(1008, "credential_revoked")
	revoked.poll()
	check("live 1008 credential_revoked clears", revoked_actions == [CLEAR])

	var dropped_actions: Array[int] = []
	var dropped_socket := ScriptedSocket.new()
	var dropped := _session(dropped_socket, dropped_actions)
	dropped_socket.inbox.append('{"type":"auth.success","requestId":"","success":true}')
	dropped.poll()
	dropped_socket.finish(1006, "")
	dropped.poll()
	check("a dropped connection asks for nothing", dropped_actions.is_empty())


func _report() -> void:
	if failures.is_empty():
		print("ok   GDScript credential lifecycle")
		print("HAIVEN_TEST_PASS credential_lifecycle %d" % checks)
		quit(0)
		return
	for failure in failures:
		print("FAIL ", failure)
	quit(1)
