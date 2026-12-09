extends Node2D

signal leave_requested

var rng := RandomNumberGenerator.new()

var match_id = null

enum State {
	VOID,
	STARTING,
	PLAYING,
	GAME_OVER
}

var state := State.VOID

var zoom := 1

var physics_space := RID()

const EXTRACTOR_RESPAWN_SECONDS := 90.0
const MAP_MARGIN := 132.0

var meta_strike = null

var computer_team_path := NodePath()
var computer_deepgram = null
var computer_decider = null
var computer_timer = null

var player_team_path := NodePath()
var player_deepgram = null
var player_muted := false
var player_microphone = null
var player_tts_player = null
var player_tts_playback: AudioStreamGeneratorPlayback

func get_local_human_team():
	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		if team.peer_id == multiplayer.get_unique_id() and team.type == "human":
			return team
	return null

func _ready() -> void:
	rng.randomize()

	if multiplayer.is_server():
		physics_space = PhysicsServer2D.space_create()
		PhysicsServer2D.space_set_active(physics_space, true)
		get_tree().node_added.connect(_on_node_added)

func _exit_tree() -> void:
	get_window().content_scale_factor = 1

	if physics_space.is_valid():
		PhysicsServer2D.free_rid(physics_space)

func _on_node_added(node: Node) -> void:
	if not node is CollisionObject2D or not is_ancestor_of(node):
		return

	if node is Area2D:
		PhysicsServer2D.area_set_space(node.get_rid(), physics_space)
	else:
		PhysicsServer2D.body_set_space(node.get_rid(), physics_space)

func _process(delta: float) -> void:
	if state == State.STARTING:
		var teams = NodeUtils.get_nodes_in_group_for_node(self, "Team")
		if len(teams) == 2:
			$UI.connect_signals(teams)
			state = State.PLAYING
			if multiplayer.is_server():
				spawn_initial_extractors()
				start_computer_ai()
				reconnect_meta_strike()
			start_player_voice()

	if Input.is_action_just_pressed("leave"):
		emit_signal("leave_requested")

	if state == State.PLAYING:
		var speed = 1000.0
		var dir = Input.get_vector("move_left", "move_right", "move_up", "move_down")
		$Camera2D.global_position += dir * speed * delta / zoom

		var half_size = get_viewport().get_visible_rect().size * 0.5
		var x = clampf($Camera2D.global_position.x, $Camera2D.limit_left + half_size.x, $Camera2D.limit_right - half_size.x)
		var y = clampf($Camera2D.global_position.y, $Camera2D.limit_top + half_size.y, $Camera2D.limit_bottom - half_size.y)
		$Camera2D.global_position = Vector2(x, y)

	if state == State.PLAYING and Input.is_action_just_pressed("zoom"):
		if zoom == 1:
			zoom = 2
		else:
			zoom = 1
		get_window().content_scale_factor = zoom

	if state == State.PLAYING and Input.is_action_just_pressed("mute") and player_deepgram:
		player_muted = !player_muted
		player_deepgram.muted = player_muted
		$UI.set_muted(player_muted)

	if state == State.PLAYING and Input.is_action_just_pressed("reconnect"):
		if player_deepgram:
			reconnect_player_deepgram()

		if multiplayer.is_server():
			reconnect_meta_strike()
			if computer_deepgram:
				reconnect_computer_deepgram()
		else:
			request_reconnect_meta_strike.rpc_id(1)

	if state == State.PLAYING and multiplayer.is_server():
		respawn_missing_extractors()

	var liters := 0
	for water in NodeUtils.get_nodes_in_group_for_node(self, "Water"):
		liters += water.liters

	if state == State.PLAYING and multiplayer.is_server() and liters == 0:
		var most_clicks := -1
		var winner_team_paths := []

		for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
			if team.clicks > most_clicks:
				most_clicks = team.clicks
				winner_team_paths = [team.get_path()]
			elif team.clicks == most_clicks:
				winner_team_paths.append(team.get_path())

		for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
			if team.peer_id == 1:
				continue
			announce_game_over.rpc_id(team.peer_id, winner_team_paths)

		announce_game_over(winner_team_paths)
 
	if state == State.GAME_OVER and multiplayer.is_server():
		# yes, this blows everything up all the time, if state is GAME_OVER, this is on purpose
		blow_everything_up()

@rpc("authority", "reliable")
func announce_start_game(random_seed, proto_teams):
	state = State.STARTING
	print("announce_start_game for peer id: ", multiplayer.get_unique_id())
	$Map.init(random_seed)
	$CellLabels.init($Map/Walls)
	$CellLabels.spawn_cell_labels()

	var map_origin = $Map.get_map_origin()
	var map_size = $Map.get_map_size()
	$Camera2D.limit_left = int(map_origin.x - MAP_MARGIN)
	$Camera2D.limit_top = int(map_origin.y - MAP_MARGIN)
	$Camera2D.limit_right = int(map_origin.x + map_size.x + MAP_MARGIN)
	$Camera2D.limit_bottom = int(map_origin.y + map_size.y + MAP_MARGIN)

	if multiplayer.is_server():
		assert(len(proto_teams) == 2)

		var non_inverted_team = load("res://scenes/team.tscn").instantiate()
		non_inverted_team.init(proto_teams[0]["peer_id"], proto_teams[0]["type"], false)
		$Replicated.add_child(non_inverted_team, true)
		var inverted_team = load("res://scenes/team.tscn").instantiate()
		inverted_team.init(proto_teams[1]["peer_id"], proto_teams[1]["type"], true)
		$Replicated.add_child(inverted_team, true)

		$Landmarks.init(random_seed, $Map, $Replicated)

@rpc("authority", "reliable")
func announce_game_over(winner_team_paths):
	print("announce_game_over")
	state = State.GAME_OVER
	var local_team = get_local_human_team()
	var won = local_team != null and winner_team_paths.has(local_team.get_path())
	$UI.show_game_over(won)

func spawn_extractor(team_path, pos):
	var extractor = load("res://scenes/extractor.tscn").instantiate()
	extractor.init(team_path, pos)
	$Replicated.add_child(extractor, true)

func spawn_initial_extractors():
	assert(multiplayer.is_server())
	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		var cell_label = "A1"
		if team.inverted:
			cell_label = "D4"

		for i in 4:
			spawn_extractor(team.get_path(), $CellLabels.cell_label_to_pos(cell_label))

func respawn_missing_extractors():
	assert(multiplayer.is_server())
	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		var extractor_number = 0
		for extractor in NodeUtils.get_nodes_in_group_for_node(self, "Extractor"):
			if extractor.team_path == team.get_path():
				extractor_number += 1
		for timer in NodeUtils.get_nodes_in_group_for_node(self, "ExtractorRespawnTimer"):
			if timer.get_meta("team_path") == team.get_path():
				extractor_number += 1

		for i in 4 - extractor_number:
			var timer = Timer.new()
			timer.one_shot = true
			timer.wait_time = EXTRACTOR_RESPAWN_SECONDS
			timer.set_meta("team_path", team.get_path())
			timer.add_to_group("ExtractorRespawnTimer")
			timer.timeout.connect(_on_extractor_respawn_timer_timeout.bind(timer))
			add_child(timer)
			timer.start()

func _on_extractor_respawn_timer_timeout(timer):
	var cell_label = "%s%d" % [$CellLabels.cols.pick_random(), $CellLabels.rows.pick_random()]
	spawn_extractor(timer.get_meta("team_path"), $CellLabels.cell_label_to_pos(cell_label))
	timer.queue_free()

func blow_everything_up():
	assert(multiplayer.is_server())
	for unit in NodeUtils.get_nodes_in_group_for_node(self, "Unit"):
		var explosion = load("res://scenes/explosion.tscn").instantiate()
		explosion.init(unit.global_position)
		$Replicated.add_child(explosion, true)
		unit.queue_free()

	for building in NodeUtils.get_nodes_in_group_for_node(self, "Building"):
		var site = load("res://scenes/site.tscn").instantiate()
		site.init(building.water_path, building.global_position)
		$Replicated.add_child(site, true)

		for i in 8:
			var explosion = load("res://scenes/explosion.tscn").instantiate()
			var pos = building.global_position + Vector2(
				randf_range(-24.0, 24.0),
				randf_range(-24.0, 24.0)
			)
			explosion.init(pos)
			$Replicated.add_child(explosion, true)

		building.queue_free()

func build_building(team_path, site_path, building_type):
	assert(multiplayer.is_server())
	var site = get_node_or_null(site_path)
	if site == null or not site.is_in_group("Site"):
		return "No Site at " + str(site_path)

	var cost = 0
	if building_type == "data_center":
		cost = 50
	elif building_type == "skunk_works":
		cost = 100
	else:
		return "Invalid building_type: " + building_type

	var team = get_node(team_path)
	if team.minerals < cost:
		return "This building costs %d Minerals, Team does not have enough Minerals" % cost

	var building = load("res://scenes/%s.tscn" % building_type).instantiate()
	building.init(team_path, site.water_path, site.global_position)
	$Replicated.add_child(building, true)
	site.queue_free()
	team.minerals -= cost

	return "Successfully constructed building"

func get_unit_mineral_tax(team_path, building_group):
	var buildings = NodeUtils.get_nodes_in_group_for_node(self, "Building")
	var total_sites = len(NodeUtils.get_nodes_in_group_for_node(self, "Site")) + len(buildings)
	if total_sites == 0:
		return 0

	var team_building_count = 0
	for building in buildings:
		if building.team_path == team_path and building.is_in_group(building_group):
			team_building_count += 1

	return roundi(float(team_building_count) / total_sites * 10)

func get_world_state() -> Dictionary:
	var team_array: Array = []
	var mine_array: Array = []
	var water_array: Array = []
	var site_array: Array = []
	var transmission_tower_array: Array = []
	var skunk_works_array: Array = []
	var data_center_array: Array = []
	var skunk_drone_array: Array = []
	var data_drone_array: Array = []
	var spam_bot_array: Array = []
	var extractor_array: Array = []

	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		team_array.append({
			"path": str(team.get_path()),
			"minerals": team.minerals,
			"data": team.data,
			"clicks": team.clicks,
			"spam_bot_mineral_cost": 10 + get_unit_mineral_tax(team.get_path(), "DataCenter"),
			"drone_mineral_cost": 100 + get_unit_mineral_tax(team.get_path(), "SkunkWorks")
		})

	for mine in NodeUtils.get_nodes_in_group_for_node(self, "Mine"):
		var p: Vector2 = mine.global_position
		mine_array.append({
			"path": str(mine.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for water in NodeUtils.get_nodes_in_group_for_node(self, "Water"):
		var p: Vector2 = water.global_position
		water_array.append({
			"path": str(water.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p),
			"liters": water.liters
		})

	for site in NodeUtils.get_nodes_in_group_for_node(self, "Site"):
		var p: Vector2 = site.global_position
		site_array.append({
			"path": str(site.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for transmission_tower in NodeUtils.get_nodes_in_group_for_node(self, "TransmissionTower"):
		var p: Vector2 = transmission_tower.global_position
		transmission_tower_array.append({
			"path": str(transmission_tower.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for skunk_works in NodeUtils.get_nodes_in_group_for_node(self, "SkunkWorks"):
		var p: Vector2 = skunk_works.global_position
		skunk_works_array.append({
			"team_path": str(skunk_works.team_path),
			"path": str(skunk_works.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p),
			"producing": skunk_works.producing
		})

	for data_center in NodeUtils.get_nodes_in_group_for_node(self, "DataCenter"):
		var p: Vector2 = data_center.global_position
		data_center_array.append({
			"team_path": str(data_center.team_path),
			"path": str(data_center.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p),
			"producing": data_center.producing
		})

	for skunk_drone in NodeUtils.get_nodes_in_group_for_node(self, "SkunkDrone"):
		var p: Vector2 = skunk_drone.global_position
		skunk_drone_array.append({
			"team_path": str(skunk_drone.team_path),
			"path": str(skunk_drone.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for data_drone in NodeUtils.get_nodes_in_group_for_node(self, "DataDrone"):
		var p: Vector2 = data_drone.global_position
		data_drone_array.append({
			"team_path": str(data_drone.team_path),
			"path": str(data_drone.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for spam_bot in NodeUtils.get_nodes_in_group_for_node(self, "SpamBot"):
		var p: Vector2 = spam_bot.global_position
		spam_bot_array.append({
			"team_path": str(spam_bot.team_path),
			"path": str(spam_bot.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p)
		})

	for extractor in NodeUtils.get_nodes_in_group_for_node(self, "Extractor"):
		var p: Vector2 = extractor.global_position
		extractor_array.append({
			"team_path": str(extractor.team_path),
			"path": str(extractor.get_path()),
			"position": {
				"x": p.x,
				"y": p.y
			},
			"cell": $CellLabels.pos_to_cell_label(p),
			"mining": extractor.mining
		})

	var map_origin = $CellLabels.map_origin
	var map_size = $CellLabels.map_size

	var world_state = {
		"world": {
			"origin": {"x": map_origin.x, "y": map_origin.y},
			"size": {"w": map_size.x, "h": map_size.y},
			"units": "pixels",
			"x_direction": "east",
			"y_direction": "south"
		},
		"grid": {
			"cols": $CellLabels.cols,
			"rows": $CellLabels.rows,
			"cell_anchor": "center"
		},
		"data_center_mineral_cost": 50,
		"skunk_works_mineral_cost": 100,
		"spam_bot_data_cost": 25,
		"teams": team_array,
		"mines": mine_array,
		"waters": water_array,
		"sites": site_array,
		"transmission_towers": transmission_tower_array,
		"skunk_works": skunk_works_array,
		"data_centers": data_center_array,
		"skunk_drones": skunk_drone_array,
		"data_drones": data_drone_array,
		"spam_bots": spam_bot_array,
		"extractors": extractor_array
	}

	return world_state

func build_unit(team_path, building_path, unit_type):
	assert(multiplayer.is_server())
	var building = get_node_or_null(building_path)
	if building == null or not building.is_in_group("Building"):
		return "No building at " + str(building_path)
	if building.team_path != team_path:
		return "That building belongs to a different Team"

	return building.produce_unit(unit_type)

func set_target_to_object(team_path, unit_path, target_path):
	assert(multiplayer.is_server())
	var unit = get_node_or_null(unit_path)
	if unit == null or not unit.is_in_group("Unit"):
		return "No unit at " + str(unit_path)
	if unit.team_path != team_path:
		return "That unit belongs to a different Team"

	var target = get_node_or_null(target_path)
	if target == null or not target is Node2D:
		return "No object at " + str(target_path)

	unit.target_path = target.get_path()
	unit.target_position = Vector2.ZERO
	return "Successfully set the target of the unit"

func set_target_to_cell(team_path, unit_path, cell):
	assert(multiplayer.is_server())
	var unit = get_node_or_null(unit_path)
	if unit == null or not unit.is_in_group("Unit"):
		return "No unit at " + str(unit_path)
	if unit.team_path != team_path:
		return "That unit belongs to a different Team"

	var cell_position = $CellLabels.cell_label_to_pos(cell.to_upper())
	if cell_position == null:
		return "Invalid cell: " + cell

	unit.target_path = NodePath()
	unit.target_position = cell_position
	return "Successfully set the target of the unit"

func reconnect_meta_strike():
	assert(multiplayer.is_server())
	if is_instance_valid(meta_strike):
		meta_strike.queue_free()
		meta_strike = null

	meta_strike = load("res://scenes/meta_strike.tscn").instantiate()
	meta_strike.message_received.connect(_on_meta_strike_message_received)
	add_child(meta_strike)

@rpc("any_peer", "reliable")
func request_reconnect_meta_strike():
	if not multiplayer.is_server():
		return

	var app = get_node("/root/App")
	if not app.get_peer_ids_for_match(match_id).has(multiplayer.get_remote_sender_id()):
		return

	reconnect_meta_strike()

func _on_meta_strike_message_received(message) -> void:
	print("MetaStrike: " + message)
	if message == "STRIKE" and state == State.PLAYING:
		blow_everything_up()

func handle_function_call_request(team_path, function_name, arguments):
	assert(multiplayer.is_server())
	if not arguments is Dictionary:
		return "Invalid arguments"

	if function_name == "build_building":
		return build_building(team_path, NodePath(str(arguments.get("site_path", ""))), str(arguments.get("building_type", "")))
	elif function_name == "build_unit":
		return build_unit(team_path, NodePath(str(arguments.get("building_path", ""))), str(arguments.get("unit_type", "")))
	elif function_name == "set_target_to_object":
		return set_target_to_object(team_path, NodePath(str(arguments.get("unit_path", ""))), NodePath(str(arguments.get("target_path", ""))))
	elif function_name == "set_target_to_cell":
		return set_target_to_cell(team_path, NodePath(str(arguments.get("unit_path", ""))), str(arguments.get("cell", "")))

	return "Unknown function: " + function_name

func start_computer_ai():
	assert(multiplayer.is_server())
	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		if team.type == "computer":
			computer_team_path = team.get_path()

	if computer_team_path.is_empty():
		return

	computer_decider = EnemyDecider.new()
	computer_decider.decision_made.connect(_on_computer_decider_decision_made)
	computer_decider.decision_failed.connect(_on_computer_decider_decision_failed)
	add_child(computer_decider)

	computer_timer = Timer.new()
	computer_timer.one_shot = true
	computer_timer.timeout.connect(_on_computer_timer_timeout)
	add_child(computer_timer)

	reconnect_computer_deepgram()

func reconnect_computer_deepgram():
	if is_instance_valid(computer_deepgram):
		computer_deepgram.queue_free()
		computer_deepgram = null

	computer_deepgram = load("res://scenes/deepgram.tscn").instantiate()
	computer_deepgram.initialize("enemy")
	computer_deepgram.message_received.connect(_on_computer_deepgram_message_received)
	add_child(computer_deepgram)
	computer_timer.start()

func _on_computer_deepgram_message_received(message) -> void:
	var json := JSON.new()
	var err := json.parse(message)

	if err != OK:
		print("JSON parse failed: ", message)
		print("Error: ", json.get_error_message(), " at line ", json.get_error_line())
		reconnect_computer_deepgram()
		return

	var data = json.data

	if not (data is Dictionary):
		return

	if not data.has("type"):
		return

	if data["type"] == "FunctionCallRequest":
		for function in data["functions"]:
			var arguments = JSON.parse_string(function["arguments"])
			var result = handle_function_call_request(computer_team_path, function["name"], arguments)
			computer_deepgram.send_function_call_response(function["name"], result, function["id"])
	elif data["type"] == "ConversationText":
		broadcast_transcript(computer_team_path, data["role"], data["content"])
		if data["role"] == "assistant":
			computer_decider.push_assistant_message(data["content"])
	elif data["type"] == "AgentAudioDone":
		computer_timer.start()

func _on_computer_timer_timeout() -> void:
	if state != State.PLAYING:
		return

	if computer_deepgram:
		computer_decider.make_decision(computer_team_path, get_world_state())
	else:
		computer_timer.start()

func _on_computer_decider_decision_made(command: String) -> void:
	print("Computer made a decision: " + command)
	if state != State.PLAYING:
		return

	if computer_deepgram:
		computer_deepgram.replace_prompt(str(computer_team_path), JSON.stringify(get_world_state()))
		computer_deepgram.inject_user_message(command)

func _on_computer_decider_decision_failed(error: String) -> void:
	print("Computer failed to make a decision: " + error)
	computer_timer.start()

func start_player_voice():
	var team = get_local_human_team()
	if team == null:
		return

	player_team_path = team.get_path()

	player_tts_player = AudioStreamPlayer.new()
	add_child(player_tts_player)

	if OS.get_name() != "Web":
		player_microphone = load("res://scenes/microphone.tscn").instantiate()
		player_microphone.audio_captured.connect(_on_player_microphone_audio_captured)
		add_child(player_microphone)
		player_microphone.recording = true

	reconnect_player_deepgram()

func reconnect_player_deepgram():
	if is_instance_valid(player_deepgram):
		player_deepgram.queue_free()
		player_deepgram = null

	player_deepgram = load("res://scenes/deepgram.tscn").instantiate()
	player_deepgram.initialize("player")
	player_deepgram.muted = player_muted
	player_deepgram.message_received.connect(_on_player_deepgram_message_received)
	player_deepgram.binary_packet_received.connect(_on_player_deepgram_binary_packet_received)
	add_child(player_deepgram)
	clear_player_tts_audio()

func _on_player_microphone_audio_captured(mono_data) -> void:
	if player_deepgram:
		player_deepgram.forward_microphone_audio(mono_data)

func _on_player_deepgram_message_received(message) -> void:
	var json := JSON.new()
	var err := json.parse(message)

	if err != OK:
		print("JSON parse failed: ", message)
		print("Error: ", json.get_error_message(), " at line ", json.get_error_line())
		reconnect_player_deepgram()
		return

	var data = json.data

	if not (data is Dictionary):
		return

	if not data.has("type"):
		return

	if data["type"] == "FunctionCallRequest":
		for function in data["functions"]:
			if multiplayer.is_server():
				var arguments = JSON.parse_string(function["arguments"])
				var result = handle_function_call_request(player_team_path, function["name"], arguments)
				player_deepgram.send_function_call_response(function["name"], result, function["id"])
			else:
				request_function_call.rpc_id(1, player_team_path, function["name"], function["arguments"], function["id"])
	elif data["type"] == "ConversationText":
		share_transcript(player_team_path, data["role"], data["content"])
	elif data["type"] == "UserStartedSpeaking":
		player_deepgram.replace_prompt(str(player_team_path), JSON.stringify(get_world_state()))
		clear_player_tts_audio()

@rpc("any_peer", "reliable")
func request_function_call(team_path, function_name, arguments_json, id):
	if not multiplayer.is_server():
		return

	var sender_id = multiplayer.get_remote_sender_id()
	var team = get_node_or_null(team_path)
	if team == null or team.peer_id != sender_id:
		return

	var arguments = JSON.parse_string(arguments_json)
	var result = handle_function_call_request(team_path, function_name, arguments)
	respond_function_call.rpc_id(sender_id, function_name, result, id)

@rpc("authority", "reliable")
func respond_function_call(function_name, result, id):
	if player_deepgram:
		player_deepgram.send_function_call_response(function_name, result, id)

func share_transcript(team_path, role, content):
	if multiplayer.is_server():
		broadcast_transcript(team_path, role, content)
	else:
		request_transcript.rpc_id(1, team_path, role, content)

@rpc("any_peer", "reliable")
func request_transcript(team_path, role, content):
	if not multiplayer.is_server():
		return

	var team = get_node_or_null(team_path)
	if team == null or team.peer_id != multiplayer.get_remote_sender_id():
		return

	broadcast_transcript(team_path, role, content)

func broadcast_transcript(team_path, role, content):
	assert(multiplayer.is_server())
	for team in NodeUtils.get_nodes_in_group_for_node(self, "Team"):
		if team.peer_id == 1:
			continue
		announce_transcript.rpc_id(team.peer_id, team_path, role, content)

	announce_transcript(team_path, role, content)

@rpc("authority", "reliable")
func announce_transcript(team_path, role, content):
	var team = get_node_or_null(team_path)
	if team == null:
		return

	$UI.append_transcript(team.inverted, role, content)

func clear_player_tts_audio() -> void:
	player_tts_player.stop()

	var generator := AudioStreamGenerator.new()
	generator.mix_rate = AudioServer.get_mix_rate()
	generator.buffer_length = 60.0

	player_tts_player.stream = generator
	player_tts_player.play()
	player_tts_playback = player_tts_player.get_stream_playback()

func _on_player_deepgram_binary_packet_received(audio) -> void:
	if player_tts_playback == null:
		return

	for i in range(0, audio.size() - 1, 2):
		var f := float(audio.decode_s16(i)) / 32768.0
		player_tts_playback.push_frame(Vector2(f, f))
