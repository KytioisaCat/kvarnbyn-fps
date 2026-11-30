extends CharacterBody3D

## Spelaren: förstapersonsrörelse (Codex grund: kantstenssteg, pekskärm) + Fas B: hälsa,
## skada, död, huka, sprint, siktläge, vapen, och känsla — acceleration, huvudgung, FOV vid
## sprint, landningsdipp, rekyl som kameran återhämtar sig från. Origo vid fötterna.

const Weapon = preload("res://scripts/weapon.gd")
const SFX = preload("res://scripts/sfx.gd")
const Grapple = preload("res://scripts/grapple.gd")
const MovementSettings = preload("res://scripts/movement_settings.gd")

var movement = MovementSettings.new()

const EYE_HEIGHT := 1.65
const CROUCH_EYE := 1.05
const MOUSE_SENSITIVITY := 0.0021
const TOUCH_SENSITIVITY := 0.0032
const STEP_HEIGHT := 0.23
const BASE_FOV := 72.0
# raketdubbelhopp (v1): mellanslag i luften tänder raketen, håll för mer kraft
# flygläge (felsökning, F): fritt genom väggar, ingen skada
const FLY_SPEED := 22.0
const FLY_FAST := 60.0

signal died

var active := false
var camera: Camera3D
var overlay: Control
var weapon: Node3D
var game: Node
var touch_move := Vector2.ZERO
var move_finger := -1
var look_finger := -1
var move_anchor := Vector2.ZERO
var move_position := Vector2.ZERO
var jump_requested := false
var free_flight := false
var input_suspended := false
var combat_enabled := false
# hälsa
var max_hp := 100.0
var hp := 100.0
var alive := true
var last_hurt := -99.0
var regen_delay := 5.0
var regen_rate := 25.0
var hurt_dir := Vector3.ZERO
var hurt_flash := 0.0
# känsla
var crouching := false
var eye_height := EYE_HEIGHT
var bob_t := 0.0
var land_dip := 0.0
var was_on_floor := true
var step_t := 0.0
var recoil := Vector2.ZERO          # (yaw, pitch) som ännu inte återhämtats
var sprinting := false
var rocket_used := false
var rocket_fuel := 0.0
var space_was_down := false
# bot (automatiskt spelprov)
var bot_input = null               # Vector2 eller null
var bot_sprint := false
var footstep: AudioStreamPlayer
var hurt_voice: AudioStreamPlayer
var rocket_voice: AudioStreamPlayer
var shape: CapsuleShape3D
var collision: CollisionShape3D
var grapple: Node3D
var momentum_mode := false

func _ready() -> void:
	collision_layer = 2
	collision_mask = 1 | 8
	floor_snap_length = 0.5
	floor_max_angle = deg_to_rad(55.0)
	floor_stop_on_slope = true
	collision = CollisionShape3D.new()
	shape = CapsuleShape3D.new()
	shape.radius = 0.29
	shape.height = 1.76
	collision.shape = shape
	collision.position.y = 0.88
	add_child(collision)
	camera = Camera3D.new()
	camera.name = "SpelarensKamera"
	camera.position.y = EYE_HEIGHT
	camera.fov = BASE_FOV
	camera.near = 0.05
	camera.far = 900.0
	camera.current = true
	add_child(camera)
	grapple = Grapple.new()
	grapple.player = self
	add_child(grapple)
	weapon = Weapon.new()
	weapon.player = self
	camera.add_child(weapon)
	footstep = AudioStreamPlayer.new()
	footstep.stream = SFX.get_sound("step")
	footstep.volume_db = -14.0
	add_child(footstep)
	hurt_voice = AudioStreamPlayer.new()
	hurt_voice.stream = SFX.get_sound("hurt")
	hurt_voice.volume_db = -4.0
	add_child(hurt_voice)
	rocket_voice = AudioStreamPlayer.new()
	rocket_voice.stream = SFX.get_sound("shot_far")
	rocket_voice.volume_db = -8.0
	rocket_voice.pitch_scale = 0.55
	add_child(rocket_voice)
	set_process_unhandled_input(true)

func _unhandled_input(event: InputEvent) -> void:
	if not active or input_suspended or not alive:
		return
	if event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_F:
		free_flight = not free_flight
		grapple.release()
		momentum_mode = false
		velocity = Vector3.ZERO
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		var sens: float = MOUSE_SENSITIVITY * (1.0 - 0.45 * weapon.ads)
		look(event.relative * sens)
	if event is InputEventScreenTouch:
		if event.pressed:
			var width := get_viewport().get_visible_rect().size.x
			if event.position.x < width * 0.44 and move_finger == -1:
				move_finger = event.index
				move_anchor = event.position
				move_position = event.position
			elif look_finger == -1:
				look_finger = event.index
		else:
			if event.index == move_finger:
				move_finger = -1
				touch_move = Vector2.ZERO
			if event.index == look_finger:
				look_finger = -1
	if event is InputEventScreenDrag:
		if event.index == move_finger:
			move_position = event.position
			var radius := joystick_radius()
			var vector: Vector2 = (event.position - move_anchor) / radius
			touch_move = vector.limit_length(1.0)
			if touch_move.length() < 0.12:
				touch_move = Vector2.ZERO
		elif event.index == look_finger:
			look(event.relative * TOUCH_SENSITIVITY)

func joystick_radius() -> float:
	return clampf(get_viewport().get_visible_rect().size.y * 0.11, 48.0, 92.0)

func look(delta: Vector2) -> void:
	rotation.y -= delta.x
	camera.rotation.x = clampf(camera.rotation.x - delta.y, -1.37, 1.37)

## Rekyl: kameran sparkas upp direkt; återhämtningen sker mjukt i _process.
func kick(pitch_rad: float, yaw_rad: float) -> void:
	camera.rotation.x = clampf(camera.rotation.x + pitch_rad, -1.37, 1.37)
	rotation.y += yaw_rad
	recoil += Vector2(yaw_rad, pitch_rad)

func _process(delta: float) -> void:
	# återhämta ~65 % av rekylen
	if recoil.length_squared() > 1e-8:
		var back := recoil * minf(1.0, delta * 7.0) * 0.65
		camera.rotation.x -= back.y
		rotation.y -= back.x
		recoil -= recoil * minf(1.0, delta * 7.0)
	# huvudgung, landningsdipp, hukning, FOV
	var hspeed := Vector2(velocity.x, velocity.z).length()
	var target_eye := CROUCH_EYE if crouching else EYE_HEIGHT
	if not alive:
		target_eye = 0.35
	eye_height = lerpf(eye_height, target_eye, minf(1.0, delta * (4.0 if not alive else 10.0)))
	land_dip = lerpf(land_dip, 0.0, minf(1.0, delta * 8.0))
	if is_on_floor() and hspeed > 0.5 and alive:
		bob_t += delta * hspeed * 1.7
	var bob: float = sin(bob_t) * 0.035 * (1.0 - weapon.ads * 0.8) * clampf(hspeed / movement.get_value("walk_speed"), 0.0, 1.4)
	camera.position.y = eye_height + bob - land_dip
	camera.position.x = cos(bob_t * 0.5) * 0.018 * clampf(hspeed / movement.get_value("walk_speed"), 0.0, 1.4) * (1.0 - weapon.ads)
	camera.rotation.z = lerpf(camera.rotation.z, (-0.35 if not alive else 0.0), minf(1.0, delta * 3.0))
	var target_fov := BASE_FOV + (6.0 if sprinting and hspeed > 5.0 else 0.0)
	if momentum_mode:
		target_fov = maxf(target_fov, BASE_FOV + clampf((hspeed - movement.get_value("run_speed")) * 0.45, 0.0, 10.0))
	target_fov = lerpf(target_fov, 48.0, weapon.ads)
	camera.fov = lerpf(camera.fov, target_fov, minf(1.0, delta * 10.0))
	hurt_flash = maxf(0.0, hurt_flash - delta * 1.6)
	# regeneration
	if alive and combat_enabled and hp < max_hp and Time.get_ticks_msec() / 1000.0 - last_hurt > regen_delay:
		hp = minf(max_hp, hp + regen_rate * delta)

func damage(amount: float, from_pos: Vector3) -> void:
	if not alive or not combat_enabled or free_flight:
		return
	hp -= amount
	last_hurt = Time.get_ticks_msec() / 1000.0
	hurt_dir = (from_pos - global_position).normalized()
	hurt_flash = minf(1.0, hurt_flash + 0.45)
	hurt_voice.pitch_scale = randf_range(0.9, 1.1)
	hurt_voice.play()
	camera.rotation.z += randf_range(-0.02, 0.02)
	if hp <= 0.0:
		hp = 0.0
		alive = false
		grapple.release()
		weapon.ads = 0.0
		died.emit()

func revive(at: Vector3, yaw: float) -> void:
	hp = max_hp
	alive = true
	crouching = false
	place_at(at, yaw, 0.0)
	camera.rotation.z = 0.0
	eye_height = EYE_HEIGHT
	weapon.refill()

func _physics_process(delta: float) -> void:
	if not active or input_suspended:
		grapple.release()
		velocity = Vector3.ZERO
		return
	if alive and not free_flight:
		grapple.poll(bot_input == null and Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT))
	else:
		grapple.release()
	var input_vector := touch_move
	var want_sprint := false
	var want_crouch := false
	if bot_input != null:
		input_vector = bot_input
		want_sprint = bot_sprint
	elif alive:
		if Input.is_physical_key_pressed(KEY_W) or Input.is_physical_key_pressed(KEY_UP):
			input_vector.y -= 1.0
		if Input.is_physical_key_pressed(KEY_S) or Input.is_physical_key_pressed(KEY_DOWN):
			input_vector.y += 1.0
		if Input.is_physical_key_pressed(KEY_A) or Input.is_physical_key_pressed(KEY_LEFT):
			input_vector.x -= 1.0
		if Input.is_physical_key_pressed(KEY_D) or Input.is_physical_key_pressed(KEY_RIGHT):
			input_vector.x += 1.0
		want_sprint = Input.is_physical_key_pressed(KEY_SHIFT) or touch_move.length() > 0.88
		want_crouch = Input.is_physical_key_pressed(KEY_C) or Input.is_physical_key_pressed(KEY_CTRL)
	if not alive:
		input_vector = Vector2.ZERO
	input_vector = input_vector.limit_length(1.0)
	crouching = want_crouch and not free_flight
	sprinting = want_sprint and not crouching and input_vector.y < -0.3 and weapon.ads < 0.3
	shape.height = 1.2 if crouching else 1.76
	collision.position.y = shape.height / 2.0
	var speed: float = movement.get_value("crouch_speed" if crouching else ("run_speed" if sprinting else "walk_speed"))
	speed *= 1.0 - 0.35 * weapon.ads
	var direction := basis * Vector3(input_vector.x, 0.0, input_vector.y)
	var grounded := is_on_floor()
	var accel: float = movement.get_value("walk_response" if grounded else "air_response")
	if direction.length_squared() < 0.01 and grounded:
		accel = movement.get_value("walk_brake")
	var weight := minf(delta * accel, 1.0)
	var space_down := jump_requested or (bot_input == null and alive and Input.is_physical_key_pressed(KEY_SPACE))
	if free_flight:
		# flyger dit kameran tittar; Shift = mycket fort
		var fly_speed := FLY_FAST if Input.is_physical_key_pressed(KEY_SHIFT) else FLY_SPEED
		var look_dir := camera.global_transform.basis * Vector3(input_vector.x, 0.0, input_vector.y)
		var target := look_dir * fly_speed
		if Input.is_physical_key_pressed(KEY_SPACE):
			target.y += fly_speed * 0.6
		if Input.is_physical_key_pressed(KEY_C) or Input.is_physical_key_pressed(KEY_CTRL):
			target.y -= fly_speed * 0.6
		velocity = velocity.lerp(target, minf(delta * 6.0, 1.0))
		global_position += velocity * delta
	else:
		if space_down and not space_was_down and not grounded and not rocket_used and alive:
			rocket_used = true
			rocket_fuel = movement.get_value("rocket_fuel")
			velocity.y = maxf(velocity.y + 4.0, 6.0)
			rocket_voice.play()
		if rocket_fuel > 0.0 and space_down and not grounded:
			# raketen brinner: lyft och fart framåt dit man tittar
			rocket_fuel -= delta
			velocity.y += movement.get_value("rocket_lift") * delta
			var rocket_dash: float = movement.get_value("rocket_dash")
			var forward := -basis.z * rocket_dash
			var dash_weight := minf(delta * 6.0, 1.0)
			if momentum_mode:
				accelerate_momentum(-basis.z, rocket_dash, rocket_dash * 6.0, delta)
			else:
				velocity.x = lerpf(velocity.x, forward.x, dash_weight)
				velocity.z = lerpf(velocity.z, forward.z, dash_weight)
		else:
			if not space_down:
				rocket_fuel = 0.0
			if momentum_mode:
				if not grapple.attached:
					if grounded:
						var planar := Vector3(velocity.x, 0.0, velocity.z)
						planar = planar.move_toward(Vector3.ZERO, delta * movement.get_value("crouch_drag" if crouching else "ground_drag"))
						velocity.x = planar.x
						velocity.z = planar.z
					if not grounded:
						var drag: float = exp(-movement.get_value("air_drag") * delta)
						velocity.x *= drag
						velocity.z *= drag
					accelerate_momentum(direction, speed, movement.get_value("ground_steer" if grounded else "air_steer"), delta)
					var finish_speed := speed + 0.1 if direction.length_squared() > 0.001 else 0.1
					if grounded and Vector2(velocity.x, velocity.z).length() <= finish_speed:
						momentum_mode = false
			else:
				velocity.x = lerpf(velocity.x, direction.x * speed, weight)
				velocity.z = lerpf(velocity.z, direction.z * speed, weight)
		if not grounded:
			velocity.y -= movement.get_value("gravity") * delta
		elif alive and (jump_requested or (bot_input == null and Input.is_physical_key_pressed(KEY_SPACE))) and not crouching:
			velocity.y = movement.get_value("jump_speed")
		else:
			velocity.y = -0.1
		grapple.accelerate(direction, delta)
		if is_on_floor() and direction.length_squared() > 0.01 and velocity.y <= 0.0:
			var travel := Vector3(velocity.x, 0.0, velocity.z) * delta
			if test_move(global_transform, travel):
				var raised := global_transform.translated(Vector3.UP * STEP_HEIGHT)
				if not test_move(raised, travel):
					global_position.y += STEP_HEIGHT
		var falling := velocity.y
		move_and_slide()
		if is_on_floor() and not was_on_floor and falling < -3.0:
			land_dip = clampf(-falling * 0.018, 0.03, 0.14)
			play_ground_step(true)
			step_t = 0.0
		elif alive and is_on_floor():
			var travel := get_position_delta()
			step_t += Vector2(travel.x, travel.z).length()
			var stride := 1.18 if sprinting else 0.81
			if step_t >= stride:
				step_t = fmod(step_t, stride)
				play_ground_step(false)
		else:
			step_t = 0.0
		was_on_floor = is_on_floor()
		if was_on_floor:
			rocket_used = false
			rocket_fuel = 0.0
	space_was_down = space_down
	jump_requested = false

func play_ground_step(landing: bool) -> void:
	var floor_body: Node
	for i in range(get_slide_collision_count()):
		var hit := get_slide_collision(i)
		if hit.get_normal().dot(Vector3.UP) >= cos(floor_max_angle):
			floor_body = hit.get_collider() as Node
			break
	# Floor snapping on descending slopes can leave the slide list empty.
	if floor_body == null:
		var ray := PhysicsRayQueryParameters3D.create(global_position + Vector3.UP * 0.12,
			global_position + Vector3.DOWN * floor_snap_length, 1)
		floor_body = get_world_3d().direct_space_state.intersect_ray(ray).get("collider")
	var sound := "step"
	if floor_body and floor_body.get_parent():
		sound = SFX.step_for_surface(str(floor_body.get_parent().name))
	footstep.stream = SFX.get_sound(sound)
	footstep.volume_db = -10.0 if landing else (-19.0 if crouching else -14.0)
	footstep.pitch_scale = randf_range(0.93, 1.07) * (0.88 if landing else 1.0)
	footstep.play()

func accelerate_momentum(direction: Vector3, target_speed: float, acceleration: float, delta: float) -> void:
	# Styrning får fylla fart i en riktning men tar inte bort en befintlig slungning.
	if direction.length_squared() < 0.001:
		return
	var wish := direction.normalized()
	var remaining := target_speed * minf(direction.length(), 1.0) - velocity.dot(wish)
	if remaining > 0.0:
		velocity += wish * minf(remaining, acceleration * delta)

func reset_touches() -> void:
	if grapple != null:
		grapple.release()
	move_finger = -1
	look_finger = -1
	touch_move = Vector2.ZERO
	jump_requested = false

func place_at(position_value: Vector3, yaw: float, pitch: float, eye_position := false) -> void:
	global_position = position_value - Vector3.UP * EYE_HEIGHT if eye_position else position_value
	rotation.y = yaw
	camera.rotation.x = clampf(pitch, -1.37, 1.37)
	velocity = Vector3.ZERO
	step_t = 0.0
	momentum_mode = false
	rocket_used = false
	rocket_fuel = 0.0
	space_was_down = false
	recoil = Vector2.ZERO
	reset_touches()

func look_toward(target: Vector3) -> void:
	var eye := global_position + Vector3.UP * EYE_HEIGHT
	var direction := target - eye
	if direction.length_squared() < 0.0001:
		return
	rotation.y = atan2(-direction.x, -direction.z)
	camera.rotation.x = atan2(direction.y, Vector2(direction.x, direction.z).length())

func eye_position() -> Vector3:
	return camera.global_position

func snapshot() -> Dictionary:
	return {"position": [global_position.x, global_position.y, global_position.z],
		"eye": [camera.global_position.x, camera.global_position.y, camera.global_position.z],
		"yaw": rotation.y, "pitch": camera.rotation.x,
		"fov_degrees": camera.fov, "hp": hp, "alive": alive,
		"on_floor": is_on_floor(), "active": active, "free_flight": free_flight,
		"velocity": [velocity.x, velocity.y, velocity.z], "momentum_mode": momentum_mode,
		"grapple": grapple.snapshot(), "movement": movement.snapshot()}
