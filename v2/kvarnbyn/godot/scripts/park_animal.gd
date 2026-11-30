extends Node3D

var settled := false
var time := 0.0

func _physics_process(_delta: float) -> void:
	var village = get_parent()
	if not village.world_ready:
		return
	var origin := global_position
	var ray := PhysicsRayQueryParameters3D.create(origin + Vector3.UP * 70, origin - Vector3.UP * 40, 1)
	var result := get_world_3d().direct_space_state.intersect_ray(ray)
	if result.is_empty():
		return
	global_position = result.position
	settled = true
	show()
	set_physics_process(false)

func _process(delta: float) -> void:
	if not settled:
		return
	time += delta
	var cat := name == &"Kajsa"
	$Tail.rotation.y = sin(time * (1.25 if cat else 4.0)) * (0.25 if cat else 0.52)
	$Head.rotation.y = 0.26 * sin(time * (0.53 if cat else 0.41))
	$Head.rotation.z = 0.04 * sin(time * 0.73)
