# Headless coverage that the generated contract surface ships in the addon.
# The generator writes addons/haiven/haiven_contracts.gd directly,
# because the addon is copied into a game project whole.
extends SceneTree

const Contracts := preload("res://addons/haiven/haiven_contracts.gd")

var failures: Array[String] = []
var checks := 0


func check(what: String, condition: bool) -> void:
	checks += 1
	if not condition:
		failures.append(what)


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	check("contract ids are published", Contracts.V0.WS_SERVER_REPLY_ID == "https://schemas.haiven.gg/ws-server-reply/v0.json")

	var event: Variant = Contracts.decode_contract(JSON.parse_string('{"type":"chat.message","requestId":""}'), ["type"])
	check("a payload decodes to its Dictionary", event is Dictionary)
	check("and an absent success stays absent", event is Dictionary and not event.has("success"))

	var encoded := Contracts.encode_contract({"type": "ping", "requestId": "rq-1"})
	check("encoding round-trips", JSON.parse_string(encoded) == {"type": "ping", "requestId": "rq-1"})

	# The three chat emoji. A reaction's emoji is the shared Emoji: a standard
	# emoji's id and imageUrl are required and null, and a custom emoji sets both.
	# A customEmoji entry is always a custom emoji with both set
	# (and the contract requires it), so only its values are checked.
	var emoji_fields := PackedStringArray(["id", "name", "imageUrl"])
	var standard := '{"id":null,"name":"unicorn","imageUrl":null}'
	var custom := '{"id":"e-1","name":"legend","imageUrl":"https://cdn.example/e.png"}'
	var custom_list := '[%s,{"id":"e-2","name":"gg","imageUrl":"https://cdn.example/gg.png"}]' % custom
	var message: Variant = Contracts.decode_contract(
		JSON.parse_string('{"id":"m3","channelId":"c1","customEmoji":%s}' % custom_list), ["id", "channelId"]
	)
	var submission: Variant = Contracts.decode_contract(
		JSON.parse_string('{"message":{"id":"m4","channelId":"c1","customEmoji":%s},"moderationState":"allowed"}' % custom_list),
		["message", "moderationState"]
	)
	var reaction: Variant = Contracts.decode_contract(
		JSON.parse_string('{"channelId":"c1","messageId":"m3","emoji":%s,"user":{"id":"u1","displayName":"U"},"added":true}' % standard),
		["channelId", "messageId", "emoji", "user", "added"]
	)
	check("the chat payloads with emoji decode", message is Dictionary and submission is Dictionary and reaction is Dictionary)
	if message is Dictionary and submission is Dictionary and reaction is Dictionary:
		var lists: Array = [message["customEmoji"], submission["message"]["customEmoji"]]
		for list: Array in lists:
			var first: Variant = Contracts.decode_contract(list[0], emoji_fields)
			var second: Variant = Contracts.decode_contract(list[1], emoji_fields)
			check("custom emoji in a list keep their ids and image URLs",
				first is Dictionary and first["id"] == "e-1" and first["imageUrl"] == "https://cdn.example/e.png"
				and second is Dictionary and second["id"] == "e-2")
		var reaction_emoji: Variant = Contracts.decode_contract(reaction["emoji"], emoji_fields)
		check("a reaction's standard emoji keeps its null id and imageUrl",
			reaction_emoji is Dictionary and reaction_emoji["id"] == null and reaction_emoji["imageUrl"] == null)
		check("a standard emoji encodes its nulls", JSON.parse_string(Contracts.encode_contract(reaction_emoji)) == JSON.parse_string(standard))
		var custom_reaction: Variant = Contracts.decode_contract(JSON.parse_string(custom), emoji_fields)
		check("a custom reaction emoji keeps its id and imageUrl",
			custom_reaction is Dictionary and custom_reaction["id"] == "e-1" and custom_reaction["imageUrl"] == "https://cdn.example/e.png")

	if failures.is_empty():
		print("ok   GDScript generated contracts")
		print("HAIVEN_TEST_PASS contracts %d" % checks)
		quit(0)
		return
	for failure in failures:
		print("FAIL ", failure)
	quit(1)
