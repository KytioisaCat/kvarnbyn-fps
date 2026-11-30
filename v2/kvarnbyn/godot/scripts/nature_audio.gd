extends Node3D

const WATER = preload("res://audio/rapids.ogg")
const WIND = preload("res://audio/leaves.ogg")

var reaches: Array[PackedVector3Array] = []
var crowns := PackedVector3Array()
var river := AudioStreamPlayer3D.new()
var leaves := AudioStreamPlayer.new()
var sample_in := 0.0
var source := Vector3.ZERO
var water_gain := 0.0
var wind_gain := 0.0

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_PAUSABLE
	var sites = JSON.parse_string(FileAccess.get_file_as_string("res://assets/nature_audio.json"))
	for points in sites.reaches:
		var reach := PackedVector3Array()
		for p in points:
			reach.append(Vector3(p[0], p[1], p[2]))
		reaches.append(reach)
	for p in sites.trees:
		crowns.append(Vector3(p[0], p[1] + 4.0, p[2]))
	river.stream = WATER
	river.attenuation_model = AudioStreamPlayer3D.ATTENUATION_DISABLED
	river.panning_strength = 0.65
	river.volume_db = -80
	add_child(river)
	leaves.stream = WIND
	leaves.volume_db = -80
	add_child(leaves)
	set_process(false)

func start() -> void:
	if is_processing():
		return
	var camera := get_viewport().get_camera_3d()
	if camera == null:
		return
	sample_listener(camera.global_position)
	river.global_position = source
	river.play()
	leaves.play()
	set_process(true)

func sample_listener(ear: Vector3) -> void:
	water_gain = 0.0
	for reach in reaches:
		for i in range(1, reach.size()):
			var a := reach[i-1]
			var b := reach[i]
			if a.is_equal_approx(b):
				continue
			var point := Geometry3D.get_closest_point_to_segment(ear, a, b)
			var metres := ear.distance_to(point)
			var grade := absf(b.y - a.y) / maxf(0.1, Vector2(b.x - a.x, b.z - a.z).length())
			var strength := lerpf(0.23, 0.92, smoothstep(0.015, 0.13, grade))
			var gain := strength / (1.0 + pow(metres / 24.0, 1.7)) * (1.0 - smoothstep(125, 205, metres))
			if gain > water_gain:
				water_gain = gain
				source = point
	var nearest_tree := INF
	for crown in crowns:
		nearest_tree = minf(nearest_tree, ear.distance_squared_to(crown))
	wind_gain = 0.34 * (1.0 - smoothstep(4, 32, sqrt(nearest_tree)))

func _process(delta: float) -> void:
	sample_in -= delta
	if sample_in <= 0:
		var camera := get_viewport().get_camera_3d()
		if camera:
			sample_listener(camera.global_position)
		sample_in = 0.16
	var weight := 1.0 - exp(-delta * 4.0)
	river.global_position = river.global_position.lerp(source, weight)
	river.volume_db = linear_to_db(maxf(0.0001, lerpf(db_to_linear(river.volume_db), water_gain, weight)))
	leaves.volume_db = linear_to_db(maxf(0.0001, lerpf(db_to_linear(leaves.volume_db), wind_gain, weight)))
