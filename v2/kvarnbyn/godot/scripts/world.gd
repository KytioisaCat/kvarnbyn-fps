extends Node3D

const PlayerController = preload("res://scripts/player.gd")
const OverlayController = preload("res://scripts/overlay.gd")
const Lighting = preload("res://scripts/lighting.gd")
const StreetLights = preload("res://scripts/street_lights.gd")
const RiverWater = preload("res://scripts/river_water.gd")
const GameManager = preload("res://scripts/game.gd")
const HudController = preload("res://scripts/hud.gd")
const Fx = preload("res://scripts/fx.gd")
const TerrainCheck = preload("res://scripts/terrain_check.gd")
const CivilianWorld = preload("res://scripts/civilian_world.gd")
const TacticalMap = preload("res://scripts/tactical_map.gd")
const WORLD_PATH := "res://assets/world.glb"
const META_PATH := "res://assets/world_meta.json"
const BAKED_PATH := "res://assets/baked_world.tscn"

var player: CharacterBody3D
var overlay: Control
var canvas_layer: CanvasLayer
var metadata: Dictionary = {}
var world_instance: Node3D
var world_ready := false
var touch_mode := false
var started := false
var view_index := 0
var world_stats := {"meshes": 0, "triangles": 0, "colliders": 0, "explicit_collision_meshes": 0}
var options: Dictionary = {}
var bridge_callback: JavaScriptObject
var bridge_timer := 0.0
var load_msec := 0
var used_baked_world := false
var prepared_bake_scene := false
var spawn_position := Vector3.ZERO
var base_render_scale := 1.0
var quality_index := 0
var lighting_mode := "day"
var scene_environment: WorldEnvironment
var scene_sun: DirectionalLight3D
var street_lights: Node3D
var nature_audio := preload("res://scripts/nature_audio.gd").new()
var river_water: RefCounted
var game: Node
var hud: Control
var civilians: Node3D
var tactical_map: Control
var map_previous_paused := false
var map_previous_mouse_mode := Input.MOUSE_MODE_VISIBLE
var fx: Node3D
var bot_patrol = preload("res://scripts/bot_patrol.gd").new()
var bot_cleanup := false
var bot_mode := false
var bot_path := PackedVector3Array()
var bot_path_i := 0
var bot_cap := ""
var bot_last := Vector3.ZERO
var bot_stuck := 0.0
var bot_repath := 0.0
var bot_timeout := 900.0

func _ready() -> void:
	var start_msec := Time.get_ticks_msec()
	options = read_options()
	var automated_run := options.has("no-movement-profile")
	for argument in OS.get_cmdline_args():
		if "/verify_" in argument:
			automated_run = true
	lighting_mode = "evening" if options.get("lighting", "day") == "evening" else "day"
	# Automated work must stay quiet while Joel uses the computer.
	for test_option in ["mute", "capture", "probe", "walktest", "bot", "map-export-check", "water-export-check", "front-export-check", "guards-export-check", "patrol-export-check", "render-scale-check", "grapple-export-check", "movement-export-check", "terrain-export-check", "civilian-export-check", "road-export-check", "roof-export-check", "entrance-export-check"]:
		if options.has(test_option):
			AudioServer.set_bus_mute(0, true)
			automated_run = true
			break
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	metadata = load_metadata()
	touch_mode = DisplayServer.is_touchscreen_available() or options.has("touch")
	if OS.has_feature("web"):
		touch_mode = touch_mode or bool(JavaScriptBridge.eval("navigator.maxTouchPoints > 0"))
	if touch_mode:
		# Smaller logical canvas gives phone buttons physical touch-target sizes.
		get_window().content_scale_size = Vector2i(960, 540)
		if OS.has_feature("web"):
			var dpr := float(JavaScriptBridge.eval("window.devicePixelRatio || 1"))
			base_render_scale = minf(1.0, 1.5 / maxf(1.0, dpr))
			get_viewport().scaling_3d_scale = base_render_scale
	player = PlayerController.new()
	player.name = "Spelare"
	add_child(player)
	player.movement.persistence_enabled = not automated_run
	if not automated_run:
		player.movement.load_profile()
	canvas_layer = CanvasLayer.new()
	canvas_layer.name = "Gränssnitt"
	add_child(canvas_layer)
	overlay = OverlayController.new()
	canvas_layer.add_child(overlay)
	overlay.player = player
	player.overlay = overlay
	overlay.configure(metadata, touch_mode)
	overlay.begin_requested.connect(begin_walk)
	overlay.pause_requested.connect(pause_walk)
	overlay.reset_requested.connect(reset_player)
	overlay.view_requested.connect(set_view)
	overlay.jump_pressed.connect(func(): player.jump_requested = true)
	overlay.fullscreen_requested.connect(toggle_fullscreen)
	overlay.quality_changed.connect(set_quality)
	overlay.lighting_changed.connect(set_lighting)
	overlay.set_open(true, true)
	if ResourceLoader.exists(BAKED_PATH):
		world_instance = load(BAKED_PATH).instantiate()
		prepared_bake_scene = true
		lighting_mode = "day"
	elif ResourceLoader.exists(WORLD_PATH):
		world_instance = load(WORLD_PATH).instantiate()
		scene_environment = Lighting.make_environment(lighting_mode)
		scene_sun = Lighting.make_sun(lighting_mode)
		add_child(scene_environment)
		add_child(scene_sun)
	else:
		scene_environment = Lighting.make_environment(lighting_mode)
		scene_sun = Lighting.make_sun(lighting_mode)
		add_child(scene_environment)
		add_child(scene_sun)
		overlay.show_error("Miljön kunde inte laddas. Vänta en stund och ladda sedan om sidan.")
		push_error("world.glb saknas. Exportera Blender-scenen till assets/world.glb.")
		install_bridge()
		return
	world_instance.name = "Varlden"
	add_child(world_instance)
	if prepared_bake_scene:
		# Keep runtime's sky/background settings current without rebaking geometry.
		for environment in world_instance.find_children("*", "WorldEnvironment", true, false):
			if environment.environment != null and environment.environment.sky != null and environment.environment.sky.sky_material is PanoramaSkyMaterial:
				continue
			var updated_environment := Lighting.make_environment()
			environment.environment = updated_environment.environment
			updated_environment.free()
	used_baked_world = has_baked_lighting(world_instance)
	nature_audio.name = "Naturljud"
	add_child(nature_audio)
	river_water = RiverWater.new()
	river_water.load_field()
	prepare_world()
	street_lights = StreetLights.new()
	street_lights.name = "Gatubelysning"
	add_child(street_lights)
	street_lights.configure(world_instance, metadata.get("lamps", []), player)
	street_lights.set_evening(lighting_mode == "evening")
	overlay.lighting_selector.select(1 if lighting_mode == "evening" else 0)
	overlay.lighting_selector.disabled = prepared_bake_scene
	player.camera.make_current()
	process_mode = Node.PROCESS_MODE_ALWAYS
	player.process_mode = Node.PROCESS_MODE_PAUSABLE
	if not options.has("explore"):
		setup_combat()
	tactical_map = TacticalMap.new()
	tactical_map.name = "Karta"
	canvas_layer.add_child(tactical_map)
	if not tactical_map.setup():
		push_warning("Kartans underlag saknas; kör återbyggnaden.")
	if game != null:
		tactical_map.configure_tactics(game.cfg)
	tactical_map.close_requested.connect(func(): set_map_open(false))
	tactical_map.visible = false
	civilians = CivilianWorld.new()
	civilians.name = "Civila"
	add_child(civilians)
	civilians.setup(self)
	await get_tree().physics_frame
	await get_tree().physics_frame
	civilians.settle()
	reset_player()
	if options.has("view"):
		var requested := str(options["view"])
		var views: Array = metadata.get("views", [])
		for index in range(views.size()):
			if str(index) == requested or str(views[index].get("id", "")) == requested:
				set_view(index)
				break
	load_msec = Time.get_ticks_msec() - start_msec
	get_viewport().size_changed.connect(func(): call_deferred("refresh_render_scale"))
	refresh_render_scale()
	world_ready = true
	install_bridge()
	print("KVARNBYN_READY ", JSON.stringify(snapshot()))
	if options.has("autostart") or options.has("map"):
		begin_walk()
	if options.has("map"):
		set_map_open(true)
	if options.has("hide-ui"):
		canvas_layer.visible = false
	if options.has("free-flight"):
		player.free_flight = true
	if options.has("render-scale-check"):
		check_render_scale()
	if options.has("map-export-check"):
		check_exported_map()
	if options.has("guards-export-check"):
		check_exported_guards()
	if options.has("front-export-check"):
		check_exported_front()
	if options.has("water-export-check"):
		check_exported_water()
	if options.has("road-export-check"):
		var road_report: Dictionary = await preload("res://scripts/road_check.gd").new().run(self)
		print("KVARNBYN_ROAD_EXPORT_CHECK ",JSON.stringify(road_report))
		get_tree().quit(0 if road_report.passed else 3)
	if options.has("roof-export-check"):
		var roof_report: Dictionary = await preload("res://scripts/roof_check.gd").new().run(self)
		print("KVARNBYN_ROOF_CHECK ",JSON.stringify(roof_report))
		get_tree().quit(0 if roof_report.passed else 3)
	if options.has("entrance-export-check"):
		# Stair step-up can briefly lift the capsule above the interpolated route.
		# Require exact floor contact after settling; flat-road tolerance stays .25.
		var entrance_report: Dictionary = await preload("res://scripts/road_check.gd").new().run(self,"gotafors_ground_checks",2,3,.35)
		print("KVARNBYN_ENTRANCE_CHECK ",JSON.stringify(entrance_report))
		get_tree().quit(0 if entrance_report.passed else 3)
	if options.has("civilian-export-check"):
		var civilian_report: Dictionary = await preload("res://scripts/civilian_check.gd").new().run(self)
		print("KVARNBYN_CIVILIAN_CHECK ", JSON.stringify(civilian_report))
		get_tree().quit(0 if civilian_report.passed else 3)
	if options.has("terrain-export-check"):
		var terrain_report := TerrainCheck.new().run(world_instance, metadata)
		print("KVARNBYN_TERRAIN_EXPORT_CHECK ", JSON.stringify(terrain_report))
		get_tree().quit(0 if terrain_report.passed else 1)
	if options.has("capture"):
		capture_after_frames(str(options["capture"]), int(options.get("frames", "45")))
	if options.has("probe"):
		run_physics_probe()
	if options.has("walktest"):
		run_walk_test()
	if options.has("quality"):
		set_quality(int(options["quality"]))
	if options.has("patrol-export-check"):
		check_exported_patrol()
	if options.has("grapple-export-check"):
		check_exported_grapple()
	if options.has("movement-export-check"):
		check_exported_movement()
	if options.has("bot"):
		start_bot()

func load_metadata() -> Dictionary:
	if not FileAccess.file_exists(META_PATH):
		return {"title": "Kvarnbyn", "spawn": {"position": [0, 0, 14], "snap_to_ground": true},
			"attribution": ["Kartdata © OpenStreetMap-bidragsgivare. Höjddata: Lantmäteriet."]}
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(META_PATH))
	if not parsed is Dictionary:
		return {}
	var credits: Array = parsed.get("attribution", [])
	var sky_credit := "Himmel: Poly Haven, Greg Zaal/Jarod Guest (CC0)"
	if sky_credit not in credits:
		credits.append(sky_credit)
	var soldier_credit := "Soldatmodell: Quaternius, Ultimate Modular Men (CC0), anpassad med gevärsanimationer"
	if soldier_credit not in credits:
		credits.append(soldier_credit)
	parsed["attribution"] = credits
	return parsed

func read_options() -> Dictionary:
	var result := {}
	for argument in OS.get_cmdline_user_args():
		if not argument.begins_with("--"):
			continue
		var parts := argument.trim_prefix("--").split("=", true, 1)
		result[parts[0]] = parts[1] if parts.size() > 1 else "1"
	if OS.has_feature("web"):
		var query = JavaScriptBridge.eval("window.location.search.substring(1)")
		if query is String:
			for item in query.split("&", false):
				var parts: PackedStringArray = item.split("=", true, 1)
				result[parts[0].uri_decode()] = parts[1].uri_decode() if parts.size() > 1 else "1"
	return result

func mesh_nodes(parent: Node, result: Array[MeshInstance3D]) -> void:
	if parent is MeshInstance3D and parent.mesh != null:
		result.append(parent)
	for child in parent.get_children():
		mesh_nodes(child, result)

func collision_tagged(mesh_instance: MeshInstance3D) -> bool:
	var node: Node = mesh_instance
	while node != world_instance and node != null:
		if str(node.name).to_upper().begins_with("COL_"):
			return true
		node = node.get_parent()
	return false

func excluded_from_fallback_collision(mesh_instance: MeshInstance3D) -> bool:
	var value := str(mesh_instance.name).to_lower()
	for word in ["leaf", "foliage", "leaves", "grass", "window", "decal", "sign", "sky", "water", "roof_tile", "panel_detail", "lamp_glow"]:
		if word in value:
			return true
	return false

func prepare_world() -> void:
	# Restore procedural MultiMesh buffers after headless import/export.
	# This runs once with the real renderer before the first visible frame.
	var vegetation_instances := 0
	for group in world_instance.find_children("*", "MultiMeshInstance3D", true, false):
		if group.multimesh == null or not group.has_meta("instance_transforms"):
			continue
		var transforms: Array = group.get_meta("instance_transforms")
		for index in range(transforms.size()):
			group.multimesh.set_instance_transform(index, transforms[index])
		vegetation_instances += transforms.size()
	world_stats["vegetation_mesh_instances"] = vegetation_instances
	var meshes: Array[MeshInstance3D] = []
	mesh_nodes(world_instance, meshes)
	var explicit: Array[MeshInstance3D] = []
	for mesh_instance in meshes:
		animate_water_materials(mesh_instance)
		if collision_tagged(mesh_instance):
			explicit.append(mesh_instance)
	world_stats["explicit_collision_meshes"] = explicit.size()
	for mesh_instance in meshes:
		if collision_tagged(mesh_instance):
			mesh_instance.visible = false
		else:
			world_stats["meshes"] += 1
			for surface in range(mesh_instance.mesh.get_surface_count()):
				var arrays: Array = mesh_instance.mesh.surface_get_arrays(surface)
				var indices = arrays[Mesh.ARRAY_INDEX]
				if indices != null and indices.size() > 0:
					world_stats["triangles"] += int(indices.size() / 3)
				else:
					world_stats["triangles"] += int(arrays[Mesh.ARRAY_VERTEX].size() / 3)
		if (not explicit.is_empty() and mesh_instance in explicit) or (explicit.is_empty() and not excluded_from_fallback_collision(mesh_instance)):
			add_static_collision(mesh_instance)

func has_baked_lighting(node: Node) -> bool:
	if node is LightmapGI and node.light_data != null and node.light_data.get_user_count() > 0:
		return true
	for child in node.get_children():
		if has_baked_lighting(child):
			return true
	return false

func animate_water_materials(mesh_instance: MeshInstance3D) -> void:
	for surface in range(mesh_instance.mesh.get_surface_count()):
		var material := mesh_instance.get_active_material(surface)
		if material == null or "waterflow" not in str(material.resource_name).to_lower():
			continue
		var animated: ShaderMaterial = river_water.material_for(material)
		mesh_instance.set_surface_override_material(surface, animated)
		if mesh_instance.mesh.get_surface_count() == 1:
			mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

func add_static_collision(mesh_instance: MeshInstance3D) -> void:
	# Geometry is authored offline. Godot's physics owns collision and contact resolution.
	if mesh_instance.get_child_count() > 0:
		for child in mesh_instance.get_children():
			if child is StaticBody3D:
				world_stats["colliders"] += 1
				return
	var shape := mesh_instance.mesh.create_trimesh_shape()
	if shape == null:
		return
	shape.backface_collision = true
	var body := StaticBody3D.new()
	body.name = "Gångyta"
	body.collision_layer = 1
	body.collision_mask = 2
	var collider := CollisionShape3D.new()
	collider.shape = shape
	body.add_child(collider)
	mesh_instance.add_child(body)
	world_stats["colliders"] += 1

func vector(value, default_value := Vector3.ZERO) -> Vector3:
	if value is Array and value.size() >= 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return default_value

func reset_player() -> void:
	var spawn: Dictionary = metadata.get("spawn", {})
	var location := vector(spawn.get("position", [0, 0, 14]))
	if bool(spawn.get("snap_to_ground", false)):
		location = ground_position(location)
	spawn_position = location
	player.place_at(location + Vector3.UP * 0.05, deg_to_rad(float(spawn.get("yaw_degrees", 0.0))), deg_to_rad(float(spawn.get("pitch_degrees", 0.0))))
	if spawn.has("target"):
		player.look_toward(vector(spawn["target"]))
	player.free_flight = false
	player.input_suspended = false
	player.camera.fov = 67.0
	if overlay != null:
		overlay.status_label.text = str(metadata.get("title", "Kvarnbyn"))

func ground_position(location: Vector3) -> Vector3:
	var query := PhysicsRayQueryParameters3D.create(location + Vector3.UP * 100, location - Vector3.UP * 150, 1)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	if not hit.is_empty():
		return hit.position
	return location

func set_view(index: int) -> void:
	var views: Array = metadata.get("views", [])
	if index < 0 or index >= views.size():
		return
	view_index = index
	var selected: Dictionary = views[index]
	player.camera.fov = float(selected.get("fov_degrees", 67.0))
	player.place_at(vector(selected.get("position", [0, 2, 14])), deg_to_rad(float(selected.get("yaw_degrees", 0))), deg_to_rad(float(selected.get("pitch_degrees", 0))), bool(selected.get("eye_position", true)))
	if selected.has("target"):
		player.look_toward(vector(selected["target"]))
	player.input_suspended = true
	player.free_flight = bool(selected.get("free_flight", false))
	overlay.status_label.text = str(selected.get("name", "Kvarnbyn"))
	overlay.view_selector.select(index)
	if street_lights != null:
		street_lights.refresh()
	if started:
		# A chosen view stays still until the player moves or looks around.
		overlay.status_override = "Gå eller dra för att utforska härifrån"

func setup_combat() -> void:
	fx = Fx.new()
	fx.name = "Effekter"
	fx.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(fx)
	hud = HudController.new()
	canvas_layer.add_child(hud)
	canvas_layer.move_child(hud, 0)
	game = GameManager.new()
	game.name = "Spel"
	game.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(game)
	if not game.setup(self, player, fx, hud):
		game.queue_free()
		game = null
		return
	hud.player = player
	hud.game = game
	player.game = game
	player.weapon.fx = fx
	player.weapon.hud = hud
	game.ended.connect(_on_game_ended)
	hud.restart_requested.connect(_on_restart)

func _on_game_ended(won: bool) -> void:
	set_map_open(false)
	hud.show_end(won)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	player.active = false
	player.grapple.release()

func _on_restart() -> void:
	hud.hide_end()
	game.restart()
	begin_walk()

func begin_walk() -> void:
	set_map_open(false)
	if world_instance == null:
		return
	if game != null and game.over:
		return
	get_tree().paused = false
	if game != null and not game.started:
		game.start()
	started = true
	nature_audio.start()
	player.active = true
	player.input_suspended = false
	overlay.status_override = ""
	overlay.set_open(false)
	if not touch_mode and not options.has("no-pointer-lock"):
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

func pause_walk() -> void:
	set_map_open(false)
	if game != null and game.started:
		get_tree().paused = true
	player.active = false
	player.reset_touches()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	overlay.set_open(true)

func check_exported_map() -> void:
	AudioServer.set_bus_mute(0,true)
	begin_walk()
	set_map_open(true)
	await get_tree().process_frame
	var result := {"passed":tactical_map != null and tactical_map.map_loaded and tactical_map.expanded and get_tree().paused,
		"map":tactical_map.snapshot() if tactical_map != null else {},"release":not OS.has_feature("editor")}
	print("KVARNBYN_MAP_EXPORT_CHECK ",JSON.stringify(result))
	get_tree().paused = false
	get_tree().quit(0 if result.passed else 3)

func check_exported_grapple() -> void:
	AudioServer.set_bus_mute(0, true)
	var check_node = load("res://scripts/grapple_check.gd").new()
	add_child(check_node)
	var result: Dictionary = await check_node.run()
	var city: Dictionary = await check_node.run_city(self)
	result["city"] = city
	result.passed = result.passed and city.passed
	print("KVARNBYN_GRAPPLE_EXPORT_CHECK ", JSON.stringify(result))
	check_node.queue_free()
	await get_tree().process_frame
	get_tree().quit(0 if result.passed else 3)

func check_exported_movement() -> void:
	var checker = load("res://scripts/movement_check.gd").new()
	add_child(checker)
	var result: Dictionary = await checker.run(self)
	print("KVARNBYN_MOVEMENT_CHECK ", JSON.stringify(result))
	get_tree().paused = false
	checker.queue_free()
	await get_tree().process_frame
	get_tree().quit(0 if result.passed else 3)

func check_exported_guards() -> void:
	AudioServer.set_bus_mute(0,true)
	if game==null:
		get_tree().quit(3)
		return
	begin_walk()
	get_tree().paused=true
	var before: int=game.allies.filter(func(s):return s.alive and s.role=="guard").size()
	for soldier in game.allies.duplicate():
		if soldier.role=="guard":soldier.hit(1000,false,game.spawn_point,null)
	var after_losses: int=game.allies.size()
	game.reinf_t=99999.0
	game.ally_reinf_t=0.0
	game._physics_process(1.0/60.0)
	var guards: Array=game.allies.filter(func(s):return s.alive and s.role=="guard")
	var expected: int=clampi(int(game.cfg.allies.guards),0,int(game.cfg.allies.count))
	var valid: bool=before==expected and after_losses==int(game.cfg.allies.count)-expected
	valid=valid and guards.size()==expected and game.allies.size()==int(game.cfg.allies.count)
	for soldier in guards:valid=valid and game.cap_target_for(soldier).id==str(game.cfg.base_cap)
	print("KVARNBYN_GUARDS_EXPORT_CHECK ",JSON.stringify({"passed":valid,"release":not OS.has_feature("editor"),
		"initial_guards":before,"survivors":after_losses,"replacement_guards":guards.size(),"squad_size":game.allies.size(),
		"scope":"actual exported GameManager/soldier deaths and reinforcement timer, controlled casualties"}))
	get_tree().paused=false
	get_tree().quit(0 if valid else 3)

func check_exported_front() -> void:
	AudioServer.set_bus_mute(0,true)
	if game==null:
		print("KVARNBYN_FRONT_EXPORT_CHECK ",JSON.stringify({"passed":false,"error":"combat world required"}))
		get_tree().quit(3)
		return
	begin_walk()
	set_map_open(true)
	var initial: Dictionary=tactical_map.snapshot()
	var base: Dictionary=game.base_cap()
	var original_owner: String=base.owner
	base.owner="friendly"
	base.contested=true
	base.enemies_in=2
	tactical_map.last_update_msec=-1000
	update_tactical_map()
	await get_tree().process_frame
	if options.has("front-export-image") and DisplayServer.get_name()!="headless":
		for frame in range(120):await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var error: Error=get_viewport().get_texture().get_image().save_png(str(options["front-export-image"]))
		if error!=OK:
			get_tree().quit(3)
			return
	var mixed: Dictionary=tactical_map.snapshot()
	var valid: bool=initial.front.regions==game.caps.size() and initial.front.incoming==game.cfg.enemy_entries.size()
	valid=valid and mixed.front.boundaries>0 and mixed.front.base_under_attack and mixed.enemy_positions==0
	base.owner=original_owner
	var result := {"passed":valid,"initial":initial,"mixed":mixed,"release":not OS.has_feature("editor"),
		"scope":"exported map code/assets with controlled zone-owner/base-alarm fixture; no observed battle outcome"}
	print("KVARNBYN_FRONT_EXPORT_CHECK ",JSON.stringify(result))
	get_tree().paused=false
	get_tree().quit(0 if valid else 3)

func check_exported_water() -> void:
	AudioServer.set_bus_mute(0,true)
	var valid: bool = river_water!=null and river_water.loaded and river_water.surfaces>0
	if valid:
		for material in river_water.materials:
			valid = valid and material.get_shader_parameter("flow_field")==river_water.field and material.get_shader_parameter("use_flow_field")==true
	var result := {"passed":valid,"water":river_water.snapshot() if river_water!=null else {},"release":not OS.has_feature("editor")}
	print("KVARNBYN_WATER_EXPORT_CHECK ",JSON.stringify(result))
	get_tree().quit(0 if valid else 3)

func set_map_open(value: bool) -> void:
	if tactical_map == null or not tactical_map.map_loaded:
		return
	if value == tactical_map.expanded:
		return
	if value:
		if not world_ready or not started or overlay.opening or (game != null and game.over):
			return
		map_previous_paused = get_tree().paused
		player.grapple.release()
		map_previous_mouse_mode = Input.mouse_mode
		tactical_map.set_expanded(true)
		update_tactical_map()
		get_tree().paused = true
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	else:
		tactical_map.set_expanded(false)
		get_tree().paused = map_previous_paused
		Input.mouse_mode = map_previous_mouse_mode if not get_tree().paused and player.active else Input.MOUSE_MODE_VISIBLE

func update_tactical_map() -> void:
	if tactical_map == null or player == null:
		return
	tactical_map.visible = started and not overlay.opening and (game == null or not game.over)
	if tactical_map.visible:
		tactical_map.set_state(player.global_position,player.rotation.y,game.caps if game != null else [],game.allies if game != null else [],game != null and game.started and not game.over and game.reinf_left>0)

func toggle_fullscreen() -> void:
	if DisplayServer.window_get_mode() == DisplayServer.WINDOW_MODE_FULLSCREEN:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
	else:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)

func set_lighting(index: int) -> void:
	if scene_environment == null or prepared_bake_scene:
		return
	lighting_mode = "evening" if index == 1 else "day"
	var replacement := Lighting.make_environment(lighting_mode)
	scene_environment.environment = replacement.environment
	replacement.free()
	if is_instance_valid(scene_sun):
		scene_sun.free()
	scene_sun = Lighting.make_sun(lighting_mode)
	add_child(scene_sun)
	street_lights.set_evening(lighting_mode == "evening")
	overlay.lighting_selector.select(index)
	set_quality(quality_index)

func check_render_scale() -> void:
	AudioServer.set_bus_mute(0,true)
	var checks := []
	var window := get_window()
	for fullscreen in [false,true,false]:
		window.mode=Window.MODE_FULLSCREEN if fullscreen else Window.MODE_WINDOWED
		if not fullscreen:window.size=Vector2i(1600,900)
		for frame in range(30):await get_tree().process_frame
		for quality in [0,1]:
			set_quality(quality)
			for frame in range(3):await get_tree().process_frame
			var pixels := get_viewport().get_texture().get_size()
			var scale := get_viewport().scaling_3d_scale
			var expected := minf(1.0,sqrt(1920.0*1080.0/maxf(1.0,pixels.x*pixels.y)))*(0.85 if quality==1 else 1.0)
			checks.append({"fullscreen":fullscreen,"quality":quality,"viewport":[pixels.x,pixels.y],"scale":scale,
				"render_pixels":pixels.x*pixels.y*scale*scale,
				"passed":absf(scale-expected)<.001 and pixels.x*pixels.y*scale*scale<=1920.0*1080.0*1.001})
	var result := {"passed":checks.all(func(c):return bool(c.passed)),"checks":checks,"release":not OS.has_feature("editor")}
	var path: String=str(options.get("output",""))
	if not path.is_empty():
		var file:=FileAccess.open(path,FileAccess.WRITE)
		if file!=null:file.store_string(JSON.stringify(result,"	"))
	print("KVARNBYN_RENDER_SCALE_CHECK ",JSON.stringify(result))
	get_tree().quit(0 if result.passed else 3)

func refresh_render_scale() -> void:
	if not touch_mode:
		# Use actual viewport pixels, which can exceed the window size with HiDPI/stretch.
		var pixels := get_viewport().get_texture().get_size()
		base_render_scale=minf(1.0,sqrt(1920.0*1080.0/maxf(1.0,pixels.x*pixels.y)))
	get_viewport().scaling_3d_scale=base_render_scale*(0.85 if quality_index==1 else 1.0)

func set_quality(index: int) -> void:
	index = 1 if index == 1 else 0
	quality_index = index
	# 0 = Normal: realtids-GI, SSIL, volymdimma. 1 = Lägre belastning: utan dem, 85 % upplösning.
	refresh_render_scale()
	get_viewport().msaa_3d = Viewport.MSAA_DISABLED if index == 1 else Viewport.MSAA_2X
	for we in find_children("*", "WorldEnvironment", true, false):
		var env: Environment = we.environment
		env.sdfgi_enabled = index == 0
		env.ssil_enabled = index == 0
		env.volumetric_fog_enabled = index == 0
		env.ambient_light_energy = Lighting.ambient_energy(lighting_mode, index == 1)
	if street_lights != null:
		street_lights.set_low_quality(index == 1)

func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.physical_keycode == KEY_M:
			set_map_open(not tactical_map.expanded if tactical_map != null else false)
			get_viewport().set_input_as_handled()
			return
		if event.physical_keycode == KEY_ESCAPE:
			if tactical_map != null and tactical_map.expanded:
				set_map_open(false)
				get_viewport().set_input_as_handled()
				return
			if player.active:
				pause_walk()
			else:
				begin_walk()
			get_viewport().set_input_as_handled()
		elif tactical_map != null and tactical_map.expanded:
			get_viewport().set_input_as_handled()
			return
		elif event.physical_keycode == KEY_R and started and game == null:
			reset_player()
		elif event.physical_keycode == KEY_F11:
			toggle_fullscreen()
		elif event.physical_keycode == KEY_H:
			canvas_layer.visible = not canvas_layer.visible
	if player != null and player.input_suspended and player.active:
		if event is InputEventMouseMotion or event is InputEventScreenTouch or event is InputEventScreenDrag or event is InputEventKey:
			player.input_suspended = false
			overlay.status_override = ""

func _process(delta: float) -> void:
	if player == null:
		return
	if player.position.y < spawn_position.y - 80:
		reset_player()
	update_tactical_map()
	bridge_timer += delta
	if OS.has_feature("web") and bridge_timer > 0.5:
		bridge_timer = 0.0
		publish_state()

func snapshot() -> Dictionary:
	return {"civilians": civilians.snapshot() if civilians != null else [], "map":tactical_map.snapshot() if tactical_map != null else {},"ready": world_ready, "title": metadata.get("title", "Kvarnbyn"),
		"load_ms": load_msec, "baked_lightmaps": used_baked_world, "prepared_bake_scene": prepared_bake_scene,
		"lighting": lighting_mode, "street_lights": street_lights.snapshot() if street_lights != null else {},
		"water":river_water.snapshot() if river_water!=null else {},
		"touch": touch_mode, "world": world_stats, "player": player.snapshot() if player != null else {},
		"fps": Engine.get_frames_per_second(), "view": view_index,
		"draw_calls": Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME),
		"render_triangles": Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME),
		"cpu_render_ms": RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()),
		"gpu_render_ms": RenderingServer.viewport_get_measured_render_time_gpu(get_viewport().get_viewport_rid()),
		"process_ms": Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
		"physics_ms": Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0,
		"static_memory_bytes": OS.get_static_memory_usage(),
		"game": game.state() if game != null else {}}

func install_bridge() -> void:
	if not OS.has_feature("web"):
		return
	bridge_callback = JavaScriptBridge.create_callback(_bridge_command)
	var window := JavaScriptBridge.get_interface("window")
	window.__kvarnbynCommand = bridge_callback
	JavaScriptBridge.eval("window.__kvarnbyn = {get state(){return JSON.parse(window.__kvarnbynStateJSON || '{}')}, command:window.__kvarnbynCommand};", true)
	publish_state()

func publish_state() -> void:
	var window := JavaScriptBridge.get_interface("window")
	var state_json := JSON.stringify(snapshot())
	window.__kvarnbynStateJSON = state_json
	var document := JavaScriptBridge.get_interface("document")
	var state_node = document.getElementById("kvarnbyn-debug-state")
	if state_node != null:
		state_node.textContent = state_json

func _bridge_command(arguments: Array) -> void:
	if arguments.is_empty():
		return
	var command = JSON.parse_string(str(arguments[0]))
	if not command is Dictionary:
		return
	match str(command.get("action", "")):
		"begin": begin_walk()
		"pause": pause_walk()
		"reset": reset_player()
		"view": set_view(int(command.get("index", 0)))
		"quality": set_quality(int(command.get("index", 0)))
		"ui": canvas_layer.visible = bool(command.get("visible", true))
		"teleport":
			player.place_at(vector(command.get("position", [0, 0, 0])), float(command.get("yaw", 0)), float(command.get("pitch", 0)), bool(command.get("eye_position", false)))
			player.free_flight = bool(command.get("free_flight", false))
			player.input_suspended = bool(command.get("hold", true))
		"look": player.look_toward(vector(command.get("target", [0, 0, 0])))
	publish_state()

func capture_after_frames(path: String, frame_count: int) -> void:
	if not options.has("bot"):
		player.input_suspended = true
	for frame in range(maxi(frame_count, 2)):
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	var error := image.save_png(path)
	print("KVARNBYN_CAPTURE ", path, " result=", error)
	print("KVARNBYN_RENDER ", JSON.stringify(snapshot()))
	get_tree().quit(error)

func run_physics_probe() -> void:
	player.active = true
	player.input_suspended = false
	for frame in range(90):
		await get_tree().physics_frame
	print("KVARNBYN_PROBE ", JSON.stringify(snapshot()))
	if not options.has("capture"):
		get_tree().quit(0 if player.is_on_floor() else 2)


## Gångtest över hela zonen: släpp spelaren 1,5 m ovanför varje provpunkt längs gatorna
## (world_meta.json → probe_points), stega fysiken och kontrollera att hen landar på en yta
## nära den förväntade markhöjden — inte faller igenom, fastnar i något eller svävar.
func run_walk_test() -> void:
	var points: Array = metadata.get("probe_points", [])
	var fails: Array = []
	var landed := 0
	player.active = true
	player.input_suspended = false   # gravitationen gäller bara när inmatningen är på; inga tangenter trycks
	for p in points:
		var target := Vector3(float(p[0]), float(p[1]), float(p[2]))
		player.place_at(target + Vector3(0, 1.5, 0), 0.0, 0.0, false)
		player.velocity = Vector3.ZERO
		for frame in range(50):
			await get_tree().physics_frame
		var y: float = player.global_position.y
		var ok: bool = player.is_on_floor() and absf(y - target.y) < 1.2
		if ok:
			landed += 1
		else:
			fails.append({"at": [snappedf(target.x, 0.1), snappedf(target.y, 0.1), snappedf(target.z, 0.1)], "y": snappedf(y, 0.01), "floor": player.is_on_floor()})
	var result := {"points": points.size(), "landed": landed, "failed": fails.size(), "fails": fails.slice(0, 25)}
	print("KVARNBYN_WALKTEST ", JSON.stringify(result))
	get_tree().quit(0 if fails.is_empty() else 3)


# ---------- bot: spelar en hel omgång automatiskt (spelprov utan människa) ----------
## Tar zonerna i ordningen C → B → A längs vägnätet, siktar på närmaste synliga fiende inom 60 m
## (med lite fel), skjuter, laddar om. Kör med --bot [--speed=3] [--botlimit=900] (sekunder speltid).

func check_exported_patrol() -> void:
	AudioServer.set_bus_mute(0,true)
	if game==null:
		get_tree().quit(3)
		return
	# Controlled navigation fixture: real world/player, no battle or hidden targets.
	game.set_physics_process(false)
	for cap in game.caps:
		cap.owner="friendly";cap.contested=false;cap.enemies_in=0
	started=true
	player.active=true
	player.combat_enabled=false
	overlay.set_open(false)
	player.bot_input=Vector2.ZERO
	for frame in range(60):await get_tree().physics_frame
	var start: Vector3=player.global_position
	var previous: Vector3=start
	var travelled := 0.0
	var grounded := 0
	var frames := 0
	bot_timeout=99999.0
	bot_mode=true
	for frame in range(60*180):
		await get_tree().physics_frame
		var point: Vector3=player.global_position
		travelled+=Vector2(point.x-previous.x,point.z-previous.z).length()
		previous=point
		frames+=1
		if player.is_on_floor():grounded+=1
		if bot_patrol.visits>=3 and travelled>30.0:break
		if not player.alive:break
	bot_mode=false
	player.bot_input=Vector2.ZERO
	var valid: bool=bot_patrol.visits>=3 and travelled>30.0 and player.alive and grounded>0
	print("KVARNBYN_PATROL_EXPORT_CHECK ",JSON.stringify({"passed":valid,"release":not OS.has_feature("editor"),
		"scope":"actual imported world/player capsule, controlled friendly zones and no enemies; not a battle result",
		"frames":frames,"grounded_frames":grounded,"travelled_m":travelled,"patrol":bot_patrol.snapshot(),
		"start":[start.x,start.y,start.z],"end":[previous.x,previous.y,previous.z]}))
	get_tree().quit(0 if valid else 3)

func start_bot() -> void:
	if options.has("bot-seed"):seed(int(options["bot-seed"]))
	bot_patrol.configure(game.nav)
	bot_cleanup=false
	bot_mode = true
	bot_timeout = float(options.get("botlimit", "900"))
	Engine.time_scale = float(options.get("speed", "3"))
	begin_walk()
	player.bot_input = Vector2.ZERO
	game.ended.connect(func(won: bool): _bot_finish("seger" if won else "förlust"))

func _bot_finish(result: String) -> void:
	# Post-run diagnostics only; never supplied to navigation or the map.
	var remaining := []
	for soldier in game.enemies:
		if soldier.alive:
			remaining.append({"position":[soldier.global_position.x,soldier.global_position.y,soldier.global_position.z],
				"role":soldier.role,"stuck":soldier.stuck_n})
	print("KVARNBYN_BOT ", JSON.stringify({"result": result, "state": game.state(), "patrol":bot_patrol.snapshot(),
		"seed":options.get("bot-seed","unseeded"),"remaining_diagnostics":remaining}))
	Engine.time_scale = 1.0
	get_tree().quit(0)

func bot_navigation_goal(delta: float) -> Dictionary:
	var base: Dictionary=game.base_cap()
	var alarm: bool=str(base.owner)=="friendly" and bool(base.contested) and int(base.get("enemies_in",0))>0
	var cleanup: bool=not alarm and game.caps.all(func(c):return str(c.owner)=="friendly")
	if cleanup:
		if not bot_cleanup:
			bot_patrol.configure(game.nav)
			bot_cleanup=true
		var patrol_goal: Dictionary=bot_patrol.goal(player.global_position,delta)
		if not patrol_goal.is_empty():return patrol_goal
	else:bot_cleanup=false
	var goal_cap: Dictionary = game.base_cap()
	for id in ["C", "B", "A"]:
		for c in game.caps:
			if c["id"] == id and c["owner"] != "friendly" and goal_cap == game.base_cap() and game.base_cap()["owner"] == "friendly":
				goal_cap = c
	if game.base_cap()["owner"] != "friendly" or (game.base_cap()["contested"] and game.base_cap().get("enemies_in", 0) > 0):
		goal_cap = game.base_cap()
	return goal_cap

func _physics_process(delta: float) -> void:
	if not bot_mode or game == null or game.over:
		return
	if game.elapsed > bot_timeout:
		_bot_finish("tidsgräns")
		return
	var w = player.weapon
	w.bot_trigger = false
	w.bot_ads = false
	if not player.alive:
		player.bot_input = Vector2.ZERO
		bot_path = PackedVector3Array()
		return
	var eye: Vector3 = player.eye_position()
	var target: Node3D = null
	var best := 60.0
	for e in game.enemies:
		if not e.alive:
			continue
		var d: float = eye.distance_to(e.global_position)
		if d < best:
			var q := PhysicsRayQueryParameters3D.create(eye, e.global_position + Vector3.UP * 1.3, 1)
			if get_world_3d().direct_space_state.intersect_ray(q).is_empty():
				best = d
				target = e
	if target != null:
		var aim: Vector3 = target.global_position + Vector3.UP * randf_range(1.1, 1.6) + Vector3(randf_range(-0.25, 0.25), 0, randf_range(-0.25, 0.25))
		var dir := aim - eye
		var want_yaw := atan2(-dir.x, -dir.z)
		var want_pitch := atan2(dir.y, Vector2(dir.x, dir.z).length())
		player.rotation.y = lerp_angle(player.rotation.y, want_yaw, minf(1.0, delta * 9.0))
		player.camera.rotation.x = lerpf(player.camera.rotation.x, want_pitch, minf(1.0, delta * 9.0))
		var off := absf(angle_difference(player.rotation.y, want_yaw))
		w.bot_ads = best > 18.0
		w.bot_trigger = off < 0.06
		player.bot_input = Vector2(sin(game.elapsed * 1.3) * 0.6, 0.0) if best < 25.0 else Vector2.ZERO
		player.bot_sprint = false
		return
	if w.mag < 12 and not w.reloading:
		w.bot_reload = true
	var goal_cap: Dictionary=bot_navigation_goal(delta)
	var goal: Vector3 = goal_cap["pos"]
	bot_repath -= delta
	if str(goal_cap["id"]) != bot_cap or bot_path.is_empty() or bot_repath <= 0.0:
		bot_cap = str(goal_cap["id"])
		bot_path = game.nav.path(player.global_position, goal)
		bot_path_i = 0
		bot_repath = 20.0
	var to := Vector3.ZERO
	while bot_path_i < bot_path.size():
		to = bot_path[bot_path_i] - player.global_position
		to.y = 0
		if to.length() < 2.0 and bot_path_i < bot_path.size() - 1:
			bot_path_i += 1
		else:
			break
	if Vector2(player.global_position.x - goal.x, player.global_position.z - goal.z).length() < goal_cap["radius"] * 0.6:
		player.bot_input = Vector2.ZERO
		player.rotation.y += delta * 0.8
		return
	if to.length() > 0.3:
		player.rotation.y = lerp_angle(player.rotation.y, atan2(-to.x, -to.z), minf(1.0, delta * 6.0))
		player.camera.rotation.x = lerpf(player.camera.rotation.x, 0.0, minf(1.0, delta * 4.0))
	player.bot_input = Vector2(0, -1)
	player.bot_sprint = true
	bot_stuck += delta
	if bot_stuck > 2.0:
		if player.global_position.distance_to(bot_last) < 1.0:
			player.jump_requested = true
			player.bot_input = Vector2(1 if randf() < 0.5 else -1, -0.3)
			bot_path = PackedVector3Array()
		bot_stuck = 0.0
		bot_last = player.global_position
