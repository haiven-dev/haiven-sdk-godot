# Headless coverage for error guidance, configuration and the loopback receiver.
#
# The client conformance runner proves the guidance each surface hands over;
# this covers what it does not reach: reasons, docs origins per environment,
# the log line, haiven.cfg loading, handoff failure codes and the receiver.
extends SceneTree

const Guidance := preload("res://addons/haiven/haiven_guidance_lookup.gd")
const ErrorGuidance := preload("res://addons/haiven/haiven_error_guidance.gd")
const Config := preload("res://addons/haiven/haiven_config.gd")
const RestError := preload("res://addons/haiven/haiven_rest_error.gd")
const Handoff := preload("res://addons/haiven/haiven_handoff.gd")
const TokenStore := preload("res://addons/haiven/haiven_token_store.gd")
const Receiver := preload("res://addons/haiven/haiven_loopback_receiver.gd")
const SdkErrorCode := preload("res://addons/haiven/haiven_sdk_error_code.gd")

const SANDBOX_DOCS := "https://docs.sbx.haiven.gg"
const STAGING_DOCS := "https://docs.haiven.gg"

var failures: Array[String] = []
var checks := 0
var _exchange_response := {}


func check(what: String, condition: bool) -> void:
	checks += 1
	if not condition:
		failures.append(what)


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	_lookup()
	_config()
	_rest_error()
	await _handoff()
	await _receiver()

	if failures.is_empty():
		print("ok   GDScript error guidance, configuration and loopback receiver")
		print("HAIVEN_TEST_PASS guidance %d" % checks)
		quit(0)
		return
	for failure in failures:
		print("FAIL ", failure)
	quit(1)


func _lookup() -> void:
	var reasoned := Guidance.lookup("rest", "invalid_handoff_request", "redirect_not_allowed")
	check("a reason picks its own mapping", reasoned.id == "sign-in.redirect-not-registered")
	var unreasoned := Guidance.lookup("rest", "invalid_handoff_request", "a_reason_minted_later")
	check("an unknown reason falls back to the code", unreasoned.id == "sign-in.handoff-request-invalid")
	var unknown := Guidance.lookup("ws", "minted_after_this_build")
	check("an unknown code gets the fallback", unknown.id == Guidance.FALLBACK and unknown.action == "report")
	check("guidance is a HaivenErrorGuidance", unknown is ErrorGuidance)
	check("the default docs origin is the default environment's", unknown.docs_url.begins_with(SANDBOX_DOCS + "/"))
	var staging := Guidance.lookup("ws", "invalid_token", "", "staging")
	check("an environment picks its docs origin", staging.docs_url.begins_with(STAGING_DOCS + "/"))
	var unavailable := Guidance.lookup("ws", "invalid_token", "", "production")
	check("an unavailable environment uses the default docs", unavailable.docs_url.begins_with(SANDBOX_DOCS + "/"))
	check("the dictionary form keeps every field", staging.to_dictionary().keys() == ["id", "next_step", "docs_url", "action"])
	check(
		"the log line has the documented shape",
		Guidance.describe("invalid_token", "refused", staging)
		== "haiven[invalid_token]: refused | next: %s | %s" % [staging.next_step, staging.docs_url],
	)
	check("the available environments exclude production", Guidance.available_environments() == PackedStringArray(["sandbox", "staging"]))


func _config() -> void:
	var defaults := Config.new({"integration_id": "game-1"})
	check("a minimal configuration is valid", defaults.is_valid() and defaults.guidance == null)
	check("environment_id aliases integration_id", defaults.environment_id == "game-1" and defaults.integration_id == "game-1")
	check("the environment defaults to sandbox", defaults.environment == "sandbox")
	check("the redirect defaults to the Godot loopback", defaults.redirect_uri == "http://127.0.0.1:47620/haiven/callback")
	check("a valid configuration has no log line", defaults.describe_error() == "")
	var handoff := defaults.handoff_options()
	check("handoff options carry the sign-in URL", handoff["entry_url"] == "https://sbx.haiven.gg/connect/game")
	check("handoff options carry the exchange URL", handoff["exchange_url"] == "https://sbx.haiven.gg/v0/auth/handoff/exchange")
	check("handoff options carry the redirect", handoff["redirect_url"] == defaults.redirect_uri)

	defaults.integration_id = "updated"
	check("legacy property updates both handoff ids", defaults.environment_id == "updated"
		and defaults.handoff_options()["integration_id"] == "updated")
	defaults.environment_id = "new-name"
	check("new property updates legacy id", defaults.integration_id == "new-name")

	var legacy_options := defaults.handoff_options()
	legacy_options["integration_id"] = "override"
	var legacy_handoff := Handoff.new(legacy_options, TokenStore.new(), func(_url: String) -> int: return OK)
	var legacy_start := legacy_handoff.begin_login()
	check("legacy handoff option override begins", legacy_start.get("ok") == true
		and String(legacy_start.get("authorization_url")).contains("integration_id=override"))
	legacy_handoff.free()

	var staging := Config.new({"environment": "staging", "integration_id": "game-1", "app_id": "app-1"})
	check("staging derives its REST root", staging.rest_url == "https://haiven.gg/v0")
	check("staging derives its realtime URL", staging.realtime_url == "wss://haiven.gg/v0/ws")
	var transport: Node = staging.http_transport()
	check("the transport uses the derived REST root", transport.call("url", "/users/me") == "https://haiven.gg/v0/users/me")
	transport.free()

	var trailing := Config.new({"integration_id": "game-1", "api_base_url": "https://mirror.invalid/v0/"})
	check("an override may end in a slash", trailing.is_valid() and trailing.rest_url == "https://mirror.invalid/v0")
	var no_version := Config.new({"integration_id": "game-1", "api_base_url": "https://mirror.invalid/api"})
	check("an override must end in /v0", no_version.error_code == SdkErrorCode.CONFIG_INVALID_BASE_URL)
	var with_query := Config.new({"integration_id": "game-1", "api_base_url": "https://mirror.invalid/v0?x=1"})
	check("an override must have no query", with_query.error_code == SdkErrorCode.CONFIG_INVALID_BASE_URL)
	var upper_localhost := Config.new({"integration_id": "game-1", "redirect_uri": "http://LocalHost:47620/haiven/callback"})
	check("localhost is refused in any case", upper_localhost.error_code == SdkErrorCode.REDIRECT_URI_LOCALHOST)
	var blank := Config.new({"integration_id": "  "})
	check("a blank integration id is missing", blank.error_code == SdkErrorCode.CONFIG_MISSING_INTEGRATION_ID)
	check("a refusal has a log line", blank.describe_error().begins_with("haiven[config_missing_integration_id]: "))
	var refused := Config.new({"integration_id": "game-1", "environment": "staging", "api_base_url": "http://x.invalid/v0"})
	check("a refusal's docs follow its environment", refused.guidance.docs_url.begins_with(STAGING_DOCS + "/"))
	var unconfigured: Node = refused.http_transport()
	check("a refused configuration yields an unconfigured transport", not unconfigured.call("is_configured"))
	unconfigured.free()
	# The request returns before its first await, so call() yields the error.
	var moon := Config.new({"environment": "moon", "integration_id": "game-1"})
	var moon_transport: Node = moon.http_transport()
	var moon_request: Variant = moon_transport.call("request", "GET", "/users/me", null, "application/json")
	check("a refused configuration's transport reports its code", moon_request is RestError and (moon_request as RestError).code == SdkErrorCode.CONFIG_ENVIRONMENT_UNKNOWN)
	check("a refused configuration's transport has its guidance", moon_request is RestError and (moon_request as RestError).guidance.id == "config.environment-unknown")
	moon_transport.free()

	var path := "user://haiven_guidance_test.cfg"
	var file := ConfigFile.new()
	file.set_value("haiven", "environment", "staging")
	file.set_value("haiven", "integration_id", "from-file")
	file.set_value("haiven", "redirect_uri", "http://127.0.0.1:47621/haiven/callback")
	file.set_value("other", "integration_id", "ignored")
	file.save(path)
	var loaded := Config.load_file(path)
	check("haiven.cfg is read from its section", loaded.is_valid() and loaded.integration_id == "from-file")
	check("haiven.cfg sets the environment", loaded.rest_url == "https://haiven.gg/v0")
	check("haiven.cfg sets the redirect", loaded.redirect_uri == "http://127.0.0.1:47621/haiven/callback")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	var parsed := Config.parse_config('[haiven]\nintegration_id="int-1"\nadded_later=true\n[other]\nenvironment="moon"\n')
	check("parse_config reads the canonical keys only", parsed.get("ok") == true and parsed["config"] == {"integration_id": "int-1"})
	var unvalidated := Config.parse_config('[haiven]\nenvironment="sandbox"\n')
	check("parse_config leaves validation to construction", Config.new(unvalidated["config"]).error_code == SdkErrorCode.CONFIG_MISSING_INTEGRATION_ID)
	check("parse_config refuses a non-string value", Config.parse_config("[haiven]\nintegration_id=7\n").get("error") == "config_value_not_string")
	var aliased := Config.new({"environment_id": "from-alias"})
	check("environment_id supplies the integration id", aliased.is_valid() and aliased.integration_id == "from-alias")
	var matched := Config.new({"integration_id": "from-alias", "environment_id": "from-alias"})
	check("matching id keys load", matched.is_valid() and matched.integration_id == "from-alias")
	var disagreed := Config.new({"integration_id": "a", "environment_id": "b"})
	check("disagreeing id keys are refused", disagreed.error_code == SdkErrorCode.CONFIG_MISSING_INTEGRATION_ID and disagreed.error_message == "environment_id and integration_id must match.")
	# Malformed text is not exercised here: ConfigFile logs an engine ERROR for
	# it, which the stage runner counts as a failure.
	var missing := Config.load_file("user://no_such_haiven.cfg")
	check("a missing haiven.cfg is a missing integration id", missing.error_code == SdkErrorCode.CONFIG_MISSING_INTEGRATION_ID)
	check("a missing haiven.cfg is named", missing.error_message.contains("no_such_haiven.cfg"))


func _rest_error() -> void:
	var refused := RestError.new(400, '{"code":"invalid_handoff_request","reason":"redirect_not_allowed","message":"no"}')
	check("the reason is read from the envelope", refused.reason == "redirect_not_allowed")
	check("the code is unchanged by the reason", refused.code == "invalid_handoff_request")
	check("the reason picks the guidance", refused.guidance.id == "sign-in.redirect-not-registered")
	var bare := RestError.new(404)
	check("a bodiless failure has no reason", bare.reason == "")
	check("a bodiless failure is guided by its status", bare.guidance.id == "request.resource-not-found")
	check("a bodiless failure logs its status", bare.describe().begins_with("haiven[404]: "))
	var text := RestError.new(502, "Bad Gateway")
	check("a text body is guided by its status", text.guidance.id == "server.unavailable")
	var offline := RestError.new(0)
	check("no response is network.unreachable", offline.guidance.id == "network.unreachable")
	check("no response logs transport_unreachable", offline.describe().begins_with("haiven[transport_unreachable]: "))
	var minted := RestError.new(409, {"code": "minted_after_this_build"})
	check("an unknown REST code keeps its value", minted.code == "minted_after_this_build")
	check("an unknown REST code gets the fallback", minted.guidance.id == Guidance.FALLBACK)
	minted.set_environment("staging")
	check("set_environment moves the docs origin", minted.guidance.docs_url.begins_with(STAGING_DOCS + "/"))


func _handoff() -> void:
	var tokens := TokenStore.new()
	var unknown := Handoff.new({"environment": "moon", "integration_id": "game-1"}, tokens)
	root.add_child(unknown)
	var refused: Dictionary = unknown.begin_login()
	check("a refused configuration keeps its error", refused.get("error") == SdkErrorCode.CONFIG_ENVIRONMENT_UNKNOWN)
	check("a refused configuration carries its code", refused.get("error_code") == SdkErrorCode.CONFIG_ENVIRONMENT_UNKNOWN)
	check("a refused configuration carries guidance", (refused.get("guidance") as ErrorGuidance).id == "config.environment-unknown")
	unknown.queue_free()

	# A refused HaivenConfig's handoff_options() keep the refusal's own code.
	var refusals := [
		[{"environment": "moon", "integration_id": "game-1"}, SdkErrorCode.CONFIG_ENVIRONMENT_UNKNOWN, "config.environment-unknown"],
		[{"environment": "sandbox"}, SdkErrorCode.CONFIG_MISSING_INTEGRATION_ID, "config.integration-id-missing"],
		[{"environment": "production", "integration_id": "game-1"}, SdkErrorCode.ENVIRONMENT_NOT_AVAILABLE, "config.environment-not-available"],
	]
	for refusal: Array in refusals:
		var options := Config.new(refusal[0]).handoff_options()
		var from_options := Handoff.new(options, tokens)
		var result: Dictionary = from_options.begin_login()
		check("handoff_options() keeps %s" % refusal[1], result.get("error_code") == refusal[1])
		check("handoff_options() keeps the %s guidance" % refusal[1], (result.get("guidance") as ErrorGuidance).id == refusal[2])
		from_options.free()

	var opened: Array[String] = []
	var handoff := Handoff.new(
		{"environment": "sandbox", "integration_id": "game-1"},
		tokens,
		func(url: String) -> int:
			opened.append(url)
			return OK,
		func(_url: String, _headers: PackedStringArray, _body: String) -> Dictionary: return _exchange_response,
	)
	root.add_child(handoff)
	var start: Dictionary = handoff.begin_login()
	check("a preset configuration begins a login", start.get("ok") == true)
	check("the preset opens the environment's sign-in page", String(start.get("authorization_url")).begins_with("https://sbx.haiven.gg/connect/game?"))
	check("the preset sends the default redirect", String(start.get("authorization_url")).contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A47620%2Fhaiven%2Fcallback"))

	var callback := "http://127.0.0.1:47620/haiven/callback?code=one-use&state=%s"
	var missing_state: Dictionary = await handoff.complete("http://127.0.0.1:47620/haiven/callback?code=one-use")
	check("a missing state keeps its error", missing_state.get("error") == "missing_state")
	check("a missing state is state_mismatch", missing_state.get("error_code") == SdkErrorCode.STATE_MISMATCH)
	var cancelled: Dictionary = await handoff.complete(
		"http://127.0.0.1:47620/haiven/callback?error=access_denied&state=%s" % start["state"]
	)
	check("a declined sign-in is login_cancelled", cancelled.get("error_code") == SdkErrorCode.LOGIN_CANCELLED)
	check("a declined sign-in has the cancelled guidance", (cancelled.get("guidance") as ErrorGuidance).id == "sign-in.cancelled")
	var elsewhere: Dictionary = await handoff.complete("http://127.0.0.1:1/other?code=x&state=y")
	check("a callback elsewhere is state_mismatch", elsewhere.get("error_code") == SdkErrorCode.STATE_MISMATCH)

	start = handoff.begin_login()
	_exchange_response = {
		"status": 400,
		"body": '{"code":"invalid_handoff_code","message":"no"}',
	}
	var exchange_refused: Dictionary = await handoff.complete(callback % start["state"])
	check("a refused exchange keeps its error", exchange_refused.get("error") == "exchange_http_400")
	check("a refused exchange carries the server code", exchange_refused.get("error_code") == "invalid_handoff_code")
	check("a refused exchange has the code's guidance", (exchange_refused.get("guidance") as ErrorGuidance).id == "sign-in.handoff-code-invalid")

	start = handoff.begin_login()
	_exchange_response = {"status": 503, "body": ""}
	var unavailable: Dictionary = await handoff.complete(callback % start["state"])
	check("a bodiless refusal has no code", unavailable.get("error_code") == "")
	check("a bodiless refusal is guided by its status", (unavailable.get("guidance") as ErrorGuidance).id == "server.unavailable")

	start = handoff.begin_login()
	_exchange_response = {"status": 200, "body": '{"access_token":"a","token_type":"Bearer","expires_in":60,"refresh_token":"r"}'}
	var refresh: Dictionary = await handoff.complete(callback % start["state"])
	check("a refresh credential is invalid_credential", refresh.get("error_code") == SdkErrorCode.INVALID_CREDENTIAL)
	check("guidance never carries the credential", not (refresh.get("guidance") as ErrorGuidance).next_step.contains("one-use"))

	var internal: Dictionary = handoff.restart_login("not-a-reason")
	check("an internal fault has no code", internal.get("error_code") == "")
	check("an internal fault gets the fallback", (internal.get("guidance") as ErrorGuidance).id == Guidance.FALLBACK)
	handoff.queue_free()


func _receiver() -> void:
	var localhost := Receiver.new("http://localhost:47620/haiven/callback")
	var refused: Dictionary = localhost.start()
	check("a localhost redirect is refused", refused.get("error_code") == SdkErrorCode.REDIRECT_URI_LOCALHOST)
	localhost.free()
	var portless := Receiver.new("http://127.0.0.1/haiven/callback")
	check("a redirect without a port is refused", portless.start().get("ok") == false)
	portless.free()

	var port := _free_port()
	var receiver := Receiver.new("http://127.0.0.1:%d/haiven/callback" % port)
	root.add_child(receiver)
	var received: Array[String] = []
	receiver.callback_received.connect(func(url: String) -> void: received.append(url))
	check("the receiver binds the redirect's port", receiver.start().get("ok") == true and receiver.is_listening())

	var blocker := Receiver.new("http://127.0.0.1:%d/haiven/callback" % port)
	var in_use: Dictionary = blocker.start()
	check("a port in use is redirect_port_in_use", in_use.get("error_code") == SdkErrorCode.REDIRECT_PORT_IN_USE)
	check("a port in use has its guidance", (in_use.get("guidance") as ErrorGuidance).id == "sign-in.redirect-port-in-use")
	blocker.free()

	var probe := await _http_get(receiver, port, "/favicon.ico")
	check("another path gets a 404", probe.begins_with("HTTP/1.1 404 "))
	check("another path does not end the wait", received.is_empty() and receiver.is_listening())
	var page := await _http_get(receiver, port, "/haiven/callback?code=one-use&state=abc")
	check("the callback path gets the completed page", page.begins_with("HTTP/1.1 200 ") and page.contains("Sign-in finished"))
	check("the page echoes nothing from the request", not page.contains("one-use"))
	check(
		"the full callback URL is handed over",
		received == ["http://127.0.0.1:%d/haiven/callback?code=one-use&state=abc" % port],
	)
	check("the receiver stops after the callback", not receiver.is_listening())
	receiver.queue_free()


func _free_port() -> int:
	var server := TCPServer.new()
	server.listen(0, "127.0.0.1")
	var port := server.get_local_port()
	server.stop()
	return port


# Sends one GET to the receiver and returns the whole response.
func _http_get(receiver: Node, port: int, target: String) -> String:
	var client := StreamPeerTCP.new()
	client.connect_to_host("127.0.0.1", port)
	var sent := false
	var response := PackedByteArray()
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		client.poll()
		var status := client.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED and not sent:
			client.put_data(("GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n" % target).to_ascii_buffer())
			sent = true
		receiver.call("poll")
		if status == StreamPeerTCP.STATUS_CONNECTED and client.get_available_bytes() > 0:
			response.append_array(client.get_data(client.get_available_bytes())[1])
		if sent and status != StreamPeerTCP.STATUS_CONNECTED and status != StreamPeerTCP.STATUS_CONNECTING:
			break
		await process_frame
	client.disconnect_from_host()
	return response.get_string_from_ascii()
