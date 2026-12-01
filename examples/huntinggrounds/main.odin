package huntinggrounds

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/noise"
import "core:math/rand"
import "core:mem"
import "core:slice"

import "ome:api"
import "ome:app"
import "ome:assets"
import "ome:bind"
import "ome:core"
import "ome:platform"
import "ome:render"
import "ome:script"
import "ome:ui"

track_start :: proc(allocator: mem.Allocator) -> (mem.Allocator, ^mem.Tracking_Allocator) {
	tracking_allocator: ^mem.Tracking_Allocator = new(mem.Tracking_Allocator)
	mem.tracking_allocator_init(tracking_allocator, allocator)
	return mem.tracking_allocator(tracking_allocator), tracking_allocator
}

track_finish :: proc(tracking_allocator: ^mem.Tracking_Allocator) {
	if len(tracking_allocator.allocation_map) > 0 {
		fmt.eprintf("=== %v allocations not freed: ===\n", len(tracking_allocator.allocation_map))
		for _, entry in tracking_allocator.allocation_map {
			fmt.eprintf("- %v bytes @ %v\n", entry.size, entry.location)
		}
	}

	mem.tracking_allocator_destroy(tracking_allocator)
}

move_camera :: proc(a: ^app.Engine) {
	if platform.key_down(.V) {
		render.renderer_get_camera2d(a.renderer, 1).zoom += 0.1
	}
	if platform.key_down(.C) {
		render.renderer_get_camera2d(a.renderer, 1).zoom -= 0.1
	}
	if platform.key_down(.W) {
		render.renderer_get_camera2d(a.renderer, 1).position.y -= 10 * a.clock.dt
	}
	if platform.key_down(.A) {
		render.renderer_get_camera2d(a.renderer, 1).position.x -= 10 * a.clock.dt
	}
	if platform.key_down(.S) {
		render.renderer_get_camera2d(a.renderer, 1).position.y += 10 * a.clock.dt
	}
	if platform.key_down(.D) {
		render.renderer_get_camera2d(a.renderer, 1).position.x += 10 * a.clock.dt
	}
}

// ============================================================================
// DEER HUNT (first person)
// World: +X right, +Y up, yaw 0 looks toward -Z, ground is y = 0, units are
// roughly metres. The field is a disc of FIELD_RADIUS around the origin.
// Deer and props (bushes, trees, grass) are vertical textured quads standing
// on the ground that turn around Y to face the player every frame
// (cylindrical billboards). There is no depth buffer, so everything is sorted
// far to near by distance from the eye before drawing.
// Deer enter at a random point on the field's edge and run across it along a
// chord. Leaving the field again counts as an escape.
// Deer flee when the player gets near, and from farther away on a gunshot.
// Controls: mouse look (captured), WASD move, Ctrl run, Space jump, Shift zoom,
// left click shoots through the screen centre. Esc opens the pause menu. The nearest quad hit takes
// the shot; trees block it, bushes and grass don't.
// Deer that leave the field just despawn. No game over. Quit via the Esc menu.
// ============================================================================

SCREEN_CAMERA_INDEX :: u32(1)
WORLD_CAMERA_INDEX :: u32(2)

// Hold Shift to zoom: narrows the field of view.
CAMERA_FOV :: f32(60) // degrees, unzoomed
CAMERA_FOV_ZOOMED :: f32(20) // degrees, fully zoomed (~3x)
ZOOM_SPEED :: f32(12) // higher = snappier

// Player / first person controls
MOUSE_SENSITIVITY :: f32(0.12) // degrees per mouse point
MAX_PITCH :: f32(85) // degrees up/down
EYE_HEIGHT :: f32(1.7)
WALK_SPEED :: f32(4) // units per second
RUN_SPEED :: f32(7) // hold Ctrl (Shift is zoom)
JUMP_SPEED :: f32(5) // initial upward velocity, units per second
GRAVITY :: f32(15) // units per second squared

// Deer run away from the player. Gunshots scare them from farther away.
FLEE_RADIUS :: f32(8) // deer closer than this to the player flee
SHOT_FLEE_RADIUS :: f32(25) // deer within this of a gunshot flee
FLEE_SPEED :: f32(8) // units per second while fleeing
FLEE_DURATION :: f32(2.5) // seconds of sprinting, then back to normal speed
FLEE_JITTER :: f32(0.35) // radians of random spread on the flee direction
BULLET_HEAR_RADIUS :: f32(6) // deer this close to a bullet's path hear it fly by
ALARM_RADIUS :: f32(15) // deer this close to one that gets shot panic

// Closest point on segment a-b to p, on the ground plane (y ignored).
closest_point_on_segment_xz :: proc(p, a, b: [3]f32) -> [3]f32 {
	ab := [2]f32{b.x - a.x, b.z - a.z}
	ap := [2]f32{p.x - a.x, p.z - a.z}
	len2 := linalg.dot(ab, ab)
	t := len2 > 0 ? clamp(linalg.dot(ap, ab) / len2, 0, 1) : 0
	return a + (b - a) * t
}

distance_xz :: proc(a, b: [3]f32) -> f32 {
	return linalg.length([2]f32{a.x - b.x, a.z - b.z})
}

FIELD_RADIUS :: f32(60) // deer enter and escape at this distance from origin

MAX_DEER :: 64
DEER_SIZE :: [2]f32{1.0, 1.4} // 64x90 frame aspect
// deer-sheet.png: frames side by side. 0 = standing/running, 1 = eating.
DEER_SHEET_FRAMES :: 2
DEER_FRAME_RUN :: 0
DEER_FRAME_EAT :: 1

sheet_frame :: proc(index, frame_count: int) -> core.Rect {
	w := 1 / f32(frame_count)
	return {f32(index) * w, 0, w, 1}
}
DEER_SCALE :: [2]f32{0.9, 1.3}
DEER_SPEED :: [2]f32{2.5, 4} // units per second
DEER_STOP_DURATION :: [2]f32{2, 4} // min, max seconds standing still
DEER_RUN_DURATION :: [2]f32{1.0, 3.0} // min, max seconds between stops

// Static scenery. Blocking props stop shots; the rest are decoration.
MAX_PROPS :: 2048

PropKind :: enum u8 {
	Bush,
	Tree,
	Grass,
}

PropInfo :: struct {
	sprite:         string,
	size:           [2]f32, // base world size, matches texture aspect
	scale:          [2]f32, // min, max random scale
	count:          [2]int, // min, max per round
	radius:         [2]f32, // min, max distance from the field centre
	blocks:         bool,
	// Solid parts of the sprite, normalized (x from left, y from top).
	// Smaller than the sprite because textures have transparent margins.
	hit_areas:      [2]core.Rect,
	hit_area_count: int,
}

@(rodata)
PROP_INFO := [PropKind]PropInfo {
	.Bush = { 	// 128x105
		sprite = "bush",
		size   = {2.0, 1.64},
		scale  = {0.8, 1.5},
		count  = {170, 240}, // scaled with field area
		radius = {4, FIELD_RADIUS},
		blocks = false, // decorative: shots pass through
	},
	.Tree = { 	// 128x166: canopy + thin trunk
		sprite         = "tree",
		size           = {3.5, 4.5},
		scale          = {0.9, 1.3},
		count          = {90, 140},
		radius         = {6, FIELD_RADIUS + 20}, // some outside the field as backdrop
		blocks         = true,
		hit_areas      = {{0.08, 0.1, 0.84, 0.55}, {0.42, 0.6, 0.14, 0.4}},
		hit_area_count = 2,
	},
	.Grass = { 	// 113x64
		sprite = "grass",
		size   = {1.4, 0.8},
		scale  = {0.8, 1.3},
		count  = {800, 1100},
		radius = {1.5, FIELD_RADIUS + 10},
		blocks = false,
	},
}

CROSSHAIR_SIZE :: [2]f32{48, 48}
DEATH_DURATION :: f32(0.35)
SHOT_FLASH_DURATION :: f32(0.06)
SPAWN_INTERVAL_START :: f32(1.4)
SPAWN_INTERVAL_MIN :: f32(0.35)

SKY_COLOR :: core.Color{140, 184, 214, 255}
GROUND_COLOR :: core.Color{58, 92, 44, 255}

Deer :: struct {
	alive:     bool, // slot in use (running or dying)
	dying:     f32, // > 0 while playing the death fade
	entered:   bool, // has been inside the field at least once
	pos:       [3]f32, // bottom-centre, on the ground
	vel:       [3]f32,
	size:      [2]f32,
	paused:    f32, // > 0 while standing still
	next_stop: f32, // countdown to the next stop
	speed:     f32, // normal running speed
	fleeing:   f32, // > 0 while sprinting away from the player
}

// Sends a deer sprinting directly away from `from` (with a little spread).
deer_flee :: proc(d: ^Deer, from: [3]f32) {
	away := [2]f32{d.pos.x - from.x, d.pos.z - from.z}
	angle := math.atan2(away.y, away.x) + rand.float32_range(-FLEE_JITTER, FLEE_JITTER)
	d.vel = {math.cos(angle), 0, math.sin(angle)} * FLEE_SPEED
	d.fleeing = FLEE_DURATION
	d.paused = 0
}

Prop :: struct {
	kind: PropKind,
	pos:  [3]f32, // bottom-centre, on the ground
	size: [2]f32,
	flip: core.Flip,
}

Player :: struct {
	pos:        [3]f32, // feet; y > 0 while in the air
	vertical_v: f32, // upward velocity
	yaw:        f32, // degrees, 0 = -Z, + = turning right
	pitch:      f32, // degrees, + = looking up
}

Game :: struct {
	terrain:        Terrain,
	tower:          Tower,
	player:         Player,
	props:          [MAX_PROPS]Prop,
	prop_count:     int,
	deer:           [MAX_DEER]Deer,
	spawn_timer:    f32,
	spawn_interval: f32,
	score:          int,
	shots:          int,
	elapsed:        f32,
	shot_flash:     f32,
	zoom:           f32, // 0 = normal, 1 = fully zoomed
	paused:         bool, // pause menu open
	tracers:        [MAX_TRACERS]Tracer,
	next_tracer:    int,
}

// --- player -----------------------------------------------------------------

// Eases zoom toward the Shift key state and returns the field of view to use.
game_update_zoom :: proc(game: ^Game, dt: f32) -> (fov_y: f32) {
	target: f32 = platform.key_down(.Left_Shift) ? 1 : 0
	game.zoom += (target - game.zoom) * min(1, ZOOM_SPEED * dt)
	return math.to_radians_f32(math.lerp(CAMERA_FOV, CAMERA_FOV_ZOOMED, game.zoom))
}

// Mouse look. Slower while zoomed, so the scope doesn't whip around.
game_update_look :: proc(game: ^Game) {
	delta := platform.mouse_delta()
	zoom_factor := math.lerp(f32(1), CAMERA_FOV_ZOOMED / CAMERA_FOV, game.zoom)
	sensitivity := MOUSE_SENSITIVITY * zoom_factor

	p := &game.player
	p.yaw += delta.x * sensitivity
	p.pitch = clamp(p.pitch - delta.y * sensitivity, -MAX_PITCH, MAX_PITCH)

	// Keep yaw in -180..180 so it never loses float precision.
	for p.yaw > 180 {
		p.yaw -= 360
	}
	for p.yaw < -180 {
		p.yaw += 360
	}
}

// WASD relative to where the player faces. Space jumps. Near the tower ladder,
// W/S climb instead. On the platform the railings keep you in, except at the
// gap above the ladder.
game_update_move :: proc(game: ^Game, dt: f32) {
	p := &game.player
	t := &game.tower

	yaw := math.to_radians_f32(p.yaw)
	forward := [3]f32{math.sin(yaw), 0, -math.cos(yaw)}
	right := [3]f32{math.cos(yaw), 0, math.sin(yaw)}

	ground := ground_height(game, p.pos.x, p.pos.z, p.pos.y)
	on_ground := p.pos.y <= ground + 0.01
	on_platform := on_ground && abs(p.pos.y - t.platform_y) < 0.01

	// Ladder: grab it by walking into it facing the tower, or by stepping off
	// the platform through the railing gap (then S climbs down).
	near_ladder := distance_xz(p.pos, t.ladder) < LADDER_REACH && p.pos.y < t.platform_y + 0.05
	facing_tower := linalg.dot(forward, -t.outward) > 0.3
	hanging := near_ladder && !on_ground
	grabbing := near_ladder && on_ground && !on_platform && facing_tower && platform.key_down(.W)
	if hanging || grabbing {
		if platform.key_down(.W) {
			p.pos.y += CLIMB_SPEED * dt
		}
		if platform.key_down(.S) {
			p.pos.y -= CLIMB_SPEED * dt
		}
		p.vertical_v = 0

		// Hold the player just in front of the ladder.
		hold := t.ladder + t.outward * 0.4
		p.pos.x, p.pos.z = hold.x, hold.z

		if p.pos.y >= t.platform_y {
			if platform.key_down(.W) { 	// top: step onto the platform
				top := t.centre + t.outward * (TOWER_HALF_SIZE - 0.6)
				p.pos = {top.x, t.platform_y, top.z}
			} else {
				p.pos.y = t.platform_y - 0.01 // hang at the top
			}
		}
		p.pos.y = max(p.pos.y, terrain_height(&game.terrain, p.pos.x, p.pos.z))
		return
	}

	if on_ground && platform.key_pressed(.Space) {
		p.vertical_v = JUMP_SPEED
		on_ground = false
	}

	move: [3]f32
	if platform.key_down(.W) {move += forward}
	if platform.key_down(.S) {move -= forward}
	if platform.key_down(.D) {move += right}
	if platform.key_down(.A) {move -= right}
	if move != {} {
		speed := platform.key_down(.Left_Control) ? RUN_SPEED : WALK_SPEED
		p.pos += linalg.normalize(move) * speed * dt
	}

	if on_platform {
		tower_clamp_to_platform(t, &p.pos)
	}

	// Follow the ground, or fall onto it. A big drop (off the platform) falls.
	ground = ground_height(game, p.pos.x, p.pos.z, p.pos.y)
	if on_ground && ground < p.pos.y - 0.5 {
		on_ground = false
	}
	if on_ground {
		p.pos.y = ground
		p.vertical_v = 0
	} else {
		p.vertical_v -= GRAVITY * dt
		p.pos.y += p.vertical_v * dt
		if p.pos.y <= ground {
			p.pos.y = ground
			p.vertical_v = 0
		}
	}
}

// Keeps a position inside the railings, except through the gap by the ladder.
tower_clamp_to_platform :: proc(t: ^Tower, pos: ^[3]f32) {
	local := pos^ - t.centre
	out := linalg.dot(local, t.outward)
	side := linalg.dot(local, t.along)
	limit := TOWER_HALF_SIZE - 0.3
	in_gap := abs(side) < LADDER_HALF_WIDTH + 0.2

	side = clamp(side, -limit, limit)
	out = in_gap ? max(out, -limit) : clamp(out, -limit, limit)

	clamped := t.centre + t.outward * out + t.along * side
	pos.x, pos.z = clamped.x, clamped.z
}

player_eye :: proc(p: Player) -> [3]f32 {
	return p.pos + {0, EYE_HEIGHT, 0}
}

player_forward :: proc(p: Player) -> [3]f32 {
	yaw := math.to_radians_f32(p.yaw)
	pitch := math.to_radians_f32(p.pitch)
	return {math.sin(yaw) * math.cos(pitch), math.sin(pitch), -math.cos(yaw) * math.cos(pitch)}
}

// --- camera & billboard helpers ---------------------------------------------

// Camera basis, same construction as core's view matrix.
camera_basis :: proc(cam: core.Camera3D) -> (forward, side, up: [3]f32) {
	forward = linalg.normalize(cam.target - cam.position)
	side = linalg.normalize(linalg.cross(forward, cam.up))
	up = linalg.cross(side, forward)
	return
}

// Screen y of the horizon (level line at infinity in the look direction).
camera_horizon_y :: proc(cam: core.Camera3D) -> f32 {
	forward, _, up := camera_basis(cam)
	d := linalg.normalize([3]f32{forward.x, 0, forward.z})
	ndc_y := linalg.dot(up, d) / linalg.dot(forward, d) / math.tan(cam.fov_y * 0.5)
	return cam.viewport.y + (1 - ndc_y) * 0.5 * cam.viewport.h
}

// A quad standing at pos, turned around Y to face the eye.
// normal points from the quad toward the eye; right is the quad's +x on screen.
billboard_axes :: proc(pos, eye: [3]f32) -> (right, normal: [3]f32) {
	to_eye := [3]f32{eye.x - pos.x, 0, eye.z - pos.z}
	length := linalg.length(to_eye)
	normal = length > 1e-4 ? to_eye / length : [3]f32{0, 0, 1}
	right = {normal.z, 0, -normal.x}
	return
}

billboard_corners :: proc(pos: [3]f32, size: [2]f32, eye: [3]f32) -> [4][3]f32 {
	right, _ := billboard_axes(pos, eye)
	half := right * (size.x * 0.5)
	up := [3]f32{0, size.y, 0}
	return {pos - half + up, pos + half + up, pos + half, pos - half}
}

// Ray vs part of a billboard. Returns distance along the ray.
// area: normalized sub-rect of the quad (x from left, y from top).
ray_hits_billboard :: proc(
	origin, dir: [3]f32,
	pos: [3]f32,
	size: [2]f32,
	eye: [3]f32,
	area: core.Rect = core.UNIT_RECT,
	flip: core.Flip = {},
) -> (
	dist: f32,
	hit: bool,
) {
	right, normal := billboard_axes(pos, eye)
	denom := linalg.dot(dir, normal)
	if abs(denom) < 1e-6 {
		return
	}
	dist = linalg.dot(pos - origin, normal) / denom
	if dist <= 0 {
		return
	}

	p := origin + dir * dist
	u := linalg.dot(p - pos, right) / size.x + 0.5 // 0 = left edge, 1 = right edge
	v := 1 - (p.y - pos.y) / size.y // 0 = top, 1 = bottom

	area_x := area.x
	if .X in flip {
		area_x = 1 - area.x - area.w // mirror the hit area with the sprite
	}
	hit = u >= area_x && u <= area_x + area.w && v >= area.y && v <= area.y + area.h
	return
}

// Nearest hit across all of a prop's solid areas.
ray_hits_prop :: proc(origin, dir: [3]f32, prop: Prop, eye: [3]f32) -> (dist: f32, hit: bool) {
	info := PROP_INFO[prop.kind]
	dist = max(f32)
	for area in info.hit_areas[:info.hit_area_count] {
		if d, h := ray_hits_billboard(origin, dir, prop.pos, prop.size, eye, area, prop.flip);
		   h && d < dist {
			dist = d
			hit = true
		}
	}
	return
}

// Uniformly distributed point in a ring on the ground.
random_point_in_ring :: proc(min_radius, max_radius: f32) -> [3]f32 {
	angle := rand.float32_range(0, math.TAU)
	// sqrt keeps density uniform over area instead of bunching at the centre.
	t := rand.float32_range((min_radius / max_radius) * (min_radius / max_radius), 1)
	r := math.sqrt(t) * max_radius
	return {math.cos(angle) * r, 0, math.sin(angle) * r}
}

ground_distance :: proc(pos: [3]f32) -> f32 {
	return linalg.length([2]f32{pos.x, pos.z})
}

// --- terrain ----------------------------------------------------------------
// Heightmap on a regular grid, drawn as flat-shaded triangles. Each cell is
// split along its (0,0)-(1,1) diagonal; terrain_height uses the same split so
// things stand exactly on the drawn surface.

TERRAIN_HALF_SIZE :: f32(120) // covers -120..120 on X and Z
TERRAIN_CELLS :: 192 // per side -> 1.25 unit cells, 73k triangles
TERRAIN_CELL :: TERRAIN_HALF_SIZE * 2 / TERRAIN_CELLS
TERRAIN_TRIANGLES :: TERRAIN_CELLS * TERRAIN_CELLS * 2
TERRAIN_AMPLITUDE :: f32(6) // roughly max hill height
TERRAIN_SCALE :: f32(70) // size of the largest hills
TERRAIN_EDGE_FADE :: f32(30) // flattens to y = 0 over this distance at the edge
TERRAIN_OCTAVES :: 5 // more = finer bumps on top of the big hills
// Pushes ground triangles slightly "farther" in the sort, so things standing
// on a triangle draw over it instead of having their feet cut off.
TERRAIN_SORT_BIAS :: TERRAIN_CELL * 0.5

TERRAIN_LOW_COLOR :: core.Color{52, 86, 40, 255}
TERRAIN_HIGH_COLOR :: core.Color{112, 130, 64, 255}
SUN_DIRECTION :: [3]f32{0.45, 0.8, 0.4} // toward the sun
FOG_START :: f32(45) // terrain fades into GROUND_COLOR between these distances
FOG_END :: f32(100)
// Nothing farther than this is drawn (terrain, props, deer). Keeps the
// per-frame sort small; fog hides the cut-off.
VIEW_DISTANCE :: f32(110)

Terrain :: struct {
	heights: [TERRAIN_CELLS + 1][TERRAIN_CELLS + 1]f32, // [z][x]
	colors:  [TERRAIN_TRIANGLES]core.Color, // lit colour per triangle
}

lerp_color :: proc(a, b: core.Color, t: f32) -> (out: core.Color) {
	for i in 0 ..< 4 {
		out[i] = u8(math.lerp(f32(a[i]), f32(b[i]), t))
	}
	return
}

shade_color :: proc(c: core.Color, light: f32) -> core.Color {
	return {
		u8(clamp(f32(c.r) * light, 0, 255)),
		u8(clamp(f32(c.g) * light, 0, 255)),
		u8(clamp(f32(c.b) * light, 0, 255)),
		c.a,
	}
}

terrain_vertex :: proc(t: ^Terrain, ix, iz: int) -> [3]f32 {
	return {
		-TERRAIN_HALF_SIZE + f32(ix) * TERRAIN_CELL,
		t.heights[iz][ix],
		-TERRAIN_HALF_SIZE + f32(iz) * TERRAIN_CELL,
	}
}

terrain_triangle :: proc(t: ^Terrain, index: int) -> (a, b, c: [3]f32) {
	cell := index / 2
	ix := cell % TERRAIN_CELLS
	iz := cell / TERRAIN_CELLS
	p00 := terrain_vertex(t, ix, iz)
	p10 := terrain_vertex(t, ix + 1, iz)
	p01 := terrain_vertex(t, ix, iz + 1)
	p11 := terrain_vertex(t, ix + 1, iz + 1)
	if index % 2 == 0 {
		return p00, p10, p11
	}
	return p00, p11, p01
}

terrain_generate :: proc(t: ^Terrain) {
	seed := i64(rand.int_max(1 << 30))

	for iz in 0 ..= TERRAIN_CELLS {
		for ix in 0 ..= TERRAIN_CELLS {
			x := -TERRAIN_HALF_SIZE + f32(ix) * TERRAIN_CELL
			z := -TERRAIN_HALF_SIZE + f32(iz) * TERRAIN_CELL

			// A few octaves of simplex noise: big hills plus smaller bumps.
			h: f32
			amplitude := f32(1)
			frequency := 1 / TERRAIN_SCALE
			for _ in 0 ..< TERRAIN_OCTAVES {
				h += noise.noise_2d(seed, {f64(x * frequency), f64(z * frequency)}) * amplitude
				amplitude *= 0.48
				frequency *= 2.05
			}

			// Flatten toward the edge so it meets the flat background ground.
			edge := max(abs(x), abs(z))
			fade := clamp((TERRAIN_HALF_SIZE - edge) / TERRAIN_EDGE_FADE, 0, 1)
			fade = fade * fade * (3 - 2 * fade)

			t.heights[iz][ix] = h * TERRAIN_AMPLITUDE * fade
		}
	}

	// Bake lighting: colour by height, darken slopes facing away from the sun.
	sun := linalg.normalize(SUN_DIRECTION)
	for i in 0 ..< TERRAIN_TRIANGLES {
		a, b, c := terrain_triangle(t, i)
		n := linalg.normalize(linalg.cross(b - a, c - a))
		if n.y < 0 {
			n = -n
		}
		light := 0.35 + 0.65 * max(linalg.dot(n, sun), 0)
		height := (a.y + b.y + c.y) / 3
		height_t := clamp(height / TERRAIN_AMPLITUDE * 0.5 + 0.5, 0, 1)
		t.colors[i] = shade_color(
			lerp_color(TERRAIN_LOW_COLOR, TERRAIN_HIGH_COLOR, height_t),
			light,
		)
	}
}

// Ground height at (x, z), exactly on the drawn triangles. 0 off the terrain.
terrain_height :: proc(t: ^Terrain, x, z: f32) -> f32 {
	gx := (x + TERRAIN_HALF_SIZE) / TERRAIN_CELL
	gz := (z + TERRAIN_HALF_SIZE) / TERRAIN_CELL
	if gx < 0 || gz < 0 || gx >= TERRAIN_CELLS || gz >= TERRAIN_CELLS {
		return 0
	}

	ix := int(gx)
	iz := int(gz)
	fx := gx - f32(ix)
	fz := gz - f32(iz)

	h00 := t.heights[iz][ix]
	h10 := t.heights[iz][ix + 1]
	h01 := t.heights[iz + 1][ix]
	h11 := t.heights[iz + 1][ix + 1]

	if fx >= fz { 	// triangle p00, p10, p11
		return h00 + fx * (h10 - h00) + fz * (h11 - h10)
	}
	// triangle p00, p11, p01
	return h00 + fz * (h01 - h00) + fx * (h11 - h01)
}

// First point where the ray goes below the ground: march, then bisect.
ray_hits_terrain :: proc(
	t: ^Terrain,
	origin, dir: [3]f32,
	max_dist: f32 = 100,
) -> (
	dist: f32,
	hit: bool,
) {
	STEP :: f32(0.5)
	below :: proc(t: ^Terrain, p: [3]f32) -> bool {
		return p.y < terrain_height(t, p.x, p.z)
	}

	previous := f32(0)
	for d := STEP; d <= max_dist; d += STEP {
		if below(t, origin + dir * d) {
			lo, hi := previous, d
			for _ in 0 ..< 8 {
				mid := (lo + hi) * 0.5
				if below(t, origin + dir * mid) {
					hi = mid
				} else {
					lo = mid
				}
			}
			return hi, true
		}
		previous = d
	}
	return
}

// --- game -------------------------------------------------------------------

game_reset :: proc(game: ^Game) {
	game^ = {}
	game.spawn_interval = SPAWN_INTERVAL_START
	game.spawn_timer = 0.5

	terrain_generate(&game.terrain)
	tower_build(&game.tower, &game.terrain)

	// New scenery layout every round.
	for kind in PropKind {
		info := PROP_INFO[kind]
		count := info.count[0] + rand.int_max(info.count[1] - info.count[0] + 1)
		for _ in 0 ..< count {
			if game.prop_count >= MAX_PROPS {
				return
			}
			flip: core.Flip
			if rand.int_max(2) == 0 {
				flip = {.X}
			}
			pos := random_point_in_ring(info.radius[0], info.radius[1])
			if distance_xz(pos, game.tower.centre) < TOWER_CLEAR_RADIUS {
				continue // keep the tower clear
			}
			pos.y = terrain_height(&game.terrain, pos.x, pos.z)
			game.props[game.prop_count] = Prop {
				kind = kind,
				pos  = pos,
				size = info.size * rand.float32_range(info.scale[0], info.scale[1]),
				flip = flip,
			}
			game.prop_count += 1
		}
	}
}

game_spawn_deer :: proc(game: ^Game) {
	slot := -1
	for d, i in game.deer {
		if !d.alive {
			slot = i
			break
		}
	}
	if slot < 0 {
		return
	}

	size := DEER_SIZE * rand.float32_range(DEER_SCALE[0], DEER_SCALE[1])

	// Enter just outside the field edge at a random angle and run to a point
	// roughly on the opposite side, so the path is a chord across the field.
	r := FIELD_RADIUS + size.x
	a := rand.float32_range(0, math.TAU)
	b := a + math.PI + rand.float32_range(-0.8, 0.8)
	start := [3]f32{math.cos(a) * r, 0, math.sin(a) * r}
	start.y = terrain_height(&game.terrain, start.x, start.z)
	end := [3]f32{math.cos(b) * r, 0, math.sin(b) * r}

	// Gets faster the longer you survive.
	speed := rand.float32_range(DEER_SPEED[0], DEER_SPEED[1]) + game.elapsed * 0.01

	game.deer[slot] = Deer {
		alive     = true,
		pos       = start,
		vel       = linalg.normalize(end - start) * speed,
		speed     = speed,
		size      = size,
		next_stop = rand.float32_range(DEER_RUN_DURATION[0], DEER_RUN_DURATION[1]),
	}
}

game_update :: proc(game: ^Game, dt: f32, cam: core.Camera3D) {
	if game.shot_flash > 0 {
		game.shot_flash -= dt
	}

	game.elapsed += dt

	tracers_update(game, dt)

	// Spawning
	game.spawn_timer -= dt
	if game.spawn_timer <= 0 {
		game_spawn_deer(game)
		game.spawn_interval = max(SPAWN_INTERVAL_MIN, game.spawn_interval * 0.97)
		game.spawn_timer = game.spawn_interval
	}

	// Movement, death fade, random stops, escapes
	for &d in game.deer {
		if !d.alive {
			continue
		}

		if d.dying > 0 {
			d.dying -= dt
			if d.dying <= 0 {
				d.alive = false
			}
			continue
		}

		// Flee when the player gets close.
		to_player := [2]f32{d.pos.x - game.player.pos.x, d.pos.z - game.player.pos.z}
		if linalg.length(to_player) < FLEE_RADIUS {
			deer_flee(&d, game.player.pos)
		}

		if d.fleeing > 0 {
			d.fleeing -= dt
			if d.fleeing <= 0 {
				d.vel = linalg.normalize(d.vel) * d.speed // calm down, keep heading
			}
		}

		// Random stops, only once inside the field and not fleeing.
		if d.paused > 0 {
			d.paused -= dt
			continue
		}
		if d.entered && d.fleeing <= 0 {
			d.next_stop -= dt
			if d.next_stop <= 0 {
				d.paused = rand.float32_range(DEER_STOP_DURATION[0], DEER_STOP_DURATION[1])
				d.next_stop = rand.float32_range(DEER_RUN_DURATION[0], DEER_RUN_DURATION[1])
				continue
			}
		}

		d.pos += d.vel * dt
		d.pos.y = terrain_height(&game.terrain, d.pos.x, d.pos.z)

		r := ground_distance(d.pos)
		if r < FIELD_RADIUS {
			d.entered = true
		} else if d.entered && r > FIELD_RADIUS + d.size.x {
			d.alive = false // left the field
		} else if !d.entered && r > FIELD_RADIUS * 2 {
			d.alive = false // scared off before ever entering
		}
	}

	// Shooting through the screen centre: the nearest quad on the ray takes it.
	if platform.mouse_button_pressed(.Left) {
		game.shots += 1
		game.shot_flash = SHOT_FLASH_DURATION

		eye := cam.position
		origin := eye
		dir, side, up := camera_basis(cam)

		nearest := max(f32)
		target_deer := -1 // -1 = nothing, or blocked by terrain or a prop

		if dist, hit := ray_hits_terrain(&game.terrain, origin, dir); hit {
			nearest = dist
		}
		if dist, hit := ray_hits_tower(&game.tower, origin, dir); hit && dist < nearest {
			nearest = dist
		}

		for prop in game.props[:game.prop_count] {
			if !PROP_INFO[prop.kind].blocks {
				continue
			}
			if dist, hit := ray_hits_prop(origin, dir, prop, eye); hit && dist < nearest {
				nearest = dist
				target_deer = -1
			}
		}
		for d, i in game.deer {
			if !d.alive || d.dying > 0 {
				continue
			}
			if dist, hit := ray_hits_billboard(origin, dir, d.pos, d.size, eye);
			   hit && dist < nearest {
				nearest = dist
				target_deer = i
			}
		}

		// Tracer from the muzzle to where the centre ray hit (or max range).
		hit_dist := min(nearest, TRACER_MAX_RANGE)
		muzzle := eye + side * MUZZLE_OFFSET.x + up * MUZZLE_OFFSET.y + dir * MUZZLE_OFFSET.z
		impact := origin + dir * hit_dist
		tracer_spawn(game, muzzle, impact)

		killed := target_deer >= 0
		killed_pos: [3]f32
		if killed {
			game.deer[target_deer].dying = DEATH_DURATION
			killed_pos = game.deer[target_deer].pos
			game.score += 1
		}

		// Spook surviving deer. Order matters only for the flee direction;
		// the first matching reason wins.
		for &d in game.deer {
			if !d.alive || d.dying > 0 {
				continue
			}

			switch {
			case killed && distance_xz(d.pos, killed_pos) < ALARM_RADIUS:
				// Saw a nearby deer go down: run from the body.
				deer_flee(&d, killed_pos)
			case distance_xz(d.pos, closest_point_on_segment_xz(d.pos, muzzle, impact)) <
			     BULLET_HEAR_RADIUS:
				// Bullet flew past: bolt sideways off the line of fire.
				deer_flee(&d, closest_point_on_segment_xz(d.pos, muzzle, impact))
			case distance_xz(d.pos, game.player.pos) < SHOT_FLEE_RADIUS:
				// Heard the gunshot: run from the shooter.
				deer_flee(&d, game.player.pos)
			}
		}
	}

}

// --- watch tower ------------------------------------------------------------
// Built on the highest terrain point at generation. Made of axis-aligned boxes
// (legs, platform, railings, roof, ladder) drawn as flat-shaded triangles and
// sorted with everything else. The platform is walkable; the ladder is climbed
// by walking into it while facing the tower (W up, S down). Boxes block shots.
// Legs and railings have no collision for walking.

MAX_TOWER_BOXES :: 64
TOWER_HALF_SIZE :: f32(2) // platform is 4x4
TOWER_PLATFORM_HEIGHT :: f32(7) // platform top above the peak
TOWER_ROOF_CLEARANCE :: f32(2.6) // platform top to roof bottom
TOWER_LEG_HALF :: f32(0.15)
TOWER_CLEAR_RADIUS :: f32(6) // no props closer than this to the tower centre
TOWER_WOOD_COLOR :: core.Color{120, 84, 52, 255}
TOWER_ROOF_COLOR :: core.Color{86, 56, 38, 255}

LADDER_OFFSET :: f32(0.3) // ladder sits this far outside the platform edge
LADDER_HALF_WIDTH :: f32(0.3)
LADDER_RUNG_SPACING :: f32(0.35)
LADDER_REACH :: f32(0.8) // how close to the ladder you must be to grab it
CLIMB_SPEED :: f32(3) // units per second

TowerBox :: struct {
	lo, hi: [3]f32,
	color:  core.Color,
}

Tower :: struct {
	centre:     [3]f32, // xz centre; y = terrain peak
	platform_y: f32, // walkable top of the platform
	outward:    [3]f32, // unit axis from centre toward the ladder side
	along:      [3]f32, // unit axis along the ladder side
	ladder:     [3]f32, // xz of the ladder; y = its foot
	boxes:      [MAX_TOWER_BOXES]TowerBox,
	box_count:  int,
}

tower_add_box :: proc(t: ^Tower, a, b: [3]f32, color: core.Color) {
	if t.box_count >= MAX_TOWER_BOXES {
		return
	}
	t.boxes[t.box_count] = {
		lo    = {min(a.x, b.x), min(a.y, b.y), min(a.z, b.z)},
		hi    = {max(a.x, b.x), max(a.y, b.y), max(a.z, b.z)},
		color = color,
	}
	t.box_count += 1
}

tower_build :: proc(t: ^Tower, terrain: ^Terrain) {
	t^ = {}

	// Highest grid vertex. Skip the outer ring so legs stay on the terrain.
	best := min(f32)
	for iz in 2 ..< TERRAIN_CELLS - 1 {
		for ix in 2 ..< TERRAIN_CELLS - 1 {
			if v := terrain_vertex(terrain, ix, iz); v.y > best {
				best = v.y
				t.centre = v
			}
		}
	}

	// Ladder on the side facing the map centre (where the player starts).
	to_origin := -t.centre
	if abs(to_origin.x) > abs(to_origin.z) {
		t.outward = {math.sign(to_origin.x), 0, 0}
	} else {
		t.outward = {0, 0, to_origin.z >= 0 ? 1 : -1}
	}
	t.along = {t.outward.z, 0, -t.outward.x}

	c := t.centre
	s := TOWER_HALF_SIZE
	t.platform_y = c.y + TOWER_PLATFORM_HEIGHT
	roof_y := t.platform_y + TOWER_ROOF_CLEARANCE
	wood := TOWER_WOOD_COLOR

	// Legs reach down to the lowest ground under any corner.
	leg := s - TOWER_LEG_HALF
	corners := [4][2]f32{{-leg, -leg}, {leg, -leg}, {leg, leg}, {-leg, leg}}
	foot := max(f32)
	for k in corners {
		foot = min(foot, terrain_height(terrain, c.x + k.x, c.z + k.y))
	}
	foot -= 0.3
	for k in corners {
		x, z := c.x + k.x, c.z + k.y
		tower_add_box(
			t,
			{x - TOWER_LEG_HALF, foot, z - TOWER_LEG_HALF},
			{x + TOWER_LEG_HALF, roof_y, z + TOWER_LEG_HALF},
			wood,
		)
	}

	// Platform and roof.
	tower_add_box(
		t,
		{c.x - s, t.platform_y - 0.25, c.z - s},
		{c.x + s, t.platform_y, c.z + s},
		wood,
	)
	tower_add_box(
		t,
		{c.x - s - 0.3, roof_y, c.z - s - 0.3},
		{c.x + s + 0.3, roof_y + 0.2, c.z + s + 0.3},
		TOWER_ROOF_COLOR,
	)

	// Railings: a thin bar along each side; the ladder side has a gap.
	rail_lo := t.platform_y + 0.9
	rail_hi := t.platform_y + 1.0
	gap := LADDER_HALF_WIDTH + 0.25
	sides := [4][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0, 0, -1}}
	for n in sides {
		tangent := [3]f32{n.z, 0, -n.x}
		edge := c + n * (s - 0.05)
		if n == t.outward {
			for sign in ([2]f32{-1, 1}) {
				a := edge + tangent * (sign * gap) + n * 0.05
				b := edge + tangent * (sign * s) - n * 0.05
				tower_add_box(t, {a.x, rail_lo, a.z}, {b.x, rail_hi, b.z}, wood)
			}
		} else {
			a := edge - tangent * s + n * 0.05
			b := edge + tangent * s - n * 0.05
			tower_add_box(t, {a.x, rail_lo, a.z}, {b.x, rail_hi, b.z}, wood)
		}
	}

	// Ladder: two rails and rungs, just outside the platform edge.
	l := c + t.outward * (s + LADDER_OFFSET)
	l.y = terrain_height(terrain, l.x, l.z) - 0.1
	t.ladder = l
	for sign in ([2]f32{-1, 1}) {
		r := l + t.along * (sign * LADDER_HALF_WIDTH)
		tower_add_box(
			t,
			{r.x - 0.04, l.y, r.z - 0.04},
			{r.x + 0.04, t.platform_y + 1.0, r.z + 0.04},
			wood,
		)
	}
	for y := l.y + 0.3; y < t.platform_y; y += LADDER_RUNG_SPACING {
		a := l - t.along * LADDER_HALF_WIDTH - t.outward * 0.03
		b := l + t.along * LADDER_HALF_WIDTH + t.outward * 0.03
		tower_add_box(t, {a.x, y, a.z}, {b.x, y + 0.05, b.z}, wood)
	}
}

// Platform height if (x, z) is over the platform and feet are near or above it.
tower_ground :: proc(t: ^Tower, x, z, feet_y: f32) -> (height: f32, ok: bool) {
	if abs(x - t.centre.x) > TOWER_HALF_SIZE || abs(z - t.centre.z) > TOWER_HALF_SIZE {
		return
	}
	if feet_y < t.platform_y - 0.6 {
		return // underneath the platform
	}
	return t.platform_y, true
}

// Walkable height under the player: terrain, or the tower platform.
ground_height :: proc(game: ^Game, x, z, feet_y: f32) -> f32 {
	h := terrain_height(&game.terrain, x, z)
	if th, ok := tower_ground(&game.tower, x, z, feet_y); ok {
		h = max(h, th)
	}
	return h
}

// Corners (for two triangles 0-1-2, 0-2-3) and outward normal of a box face.
box_face :: proc(b: TowerBox, face: int) -> (corners: [4][3]f32, normal: [3]f32) {
	lo, hi := b.lo, b.hi
	switch face {
	case 0:
		return {
			{hi.x, lo.y, lo.z},
			{hi.x, hi.y, lo.z},
			{hi.x, hi.y, hi.z},
			{hi.x, lo.y, hi.z},
		}, {1, 0, 0}
	case 1:
		return {
			{lo.x, lo.y, lo.z},
			{lo.x, lo.y, hi.z},
			{lo.x, hi.y, hi.z},
			{lo.x, hi.y, lo.z},
		}, {-1, 0, 0}
	case 2:
		return {
			{lo.x, hi.y, lo.z},
			{lo.x, hi.y, hi.z},
			{hi.x, hi.y, hi.z},
			{hi.x, hi.y, lo.z},
		}, {0, 1, 0}
	case 3:
		return {
			{lo.x, lo.y, lo.z},
			{hi.x, lo.y, lo.z},
			{hi.x, lo.y, hi.z},
			{lo.x, lo.y, hi.z},
		}, {0, -1, 0}
	case 4:
		return {
			{lo.x, lo.y, hi.z},
			{hi.x, lo.y, hi.z},
			{hi.x, hi.y, hi.z},
			{lo.x, hi.y, hi.z},
		}, {0, 0, 1}
	case:
		return {
			{lo.x, lo.y, lo.z},
			{lo.x, hi.y, lo.z},
			{hi.x, hi.y, lo.z},
			{hi.x, lo.y, lo.z},
		}, {0, 0, -1}
	}
}

// Ray vs axis-aligned box (slab test). Rays starting inside don't count.
ray_hits_box :: proc(origin, dir: [3]f32, b: TowerBox) -> (dist: f32, hit: bool) {
	t_min := min(f32)
	t_max := max(f32)
	for i in 0 ..< 3 {
		if abs(dir[i]) < 1e-8 {
			if origin[i] < b.lo[i] || origin[i] > b.hi[i] {
				return
			}
			continue
		}
		t1 := (b.lo[i] - origin[i]) / dir[i]
		t2 := (b.hi[i] - origin[i]) / dir[i]
		if t1 > t2 {
			t1, t2 = t2, t1
		}
		t_min = max(t_min, t1)
		t_max = min(t_max, t2)
	}
	if t_min <= 0 || t_max < t_min {
		return
	}
	return t_min, true
}

ray_hits_tower :: proc(t: ^Tower, origin, dir: [3]f32) -> (dist: f32, hit: bool) {
	dist = max(f32)
	for b in t.boxes[:t.box_count] {
		if d, h := ray_hits_box(origin, dir, b); h && d < dist {
			dist = d
			hit = true
		}
	}
	return
}

// --- bullet tracers ----------------------------------------------------------
// A short bright streak that flies from the muzzle to whatever the shot hit.
// Drawn as a thin camera-facing ribbon (two triangles) after the world.

MAX_TRACERS :: 16
TRACER_SPEED :: f32(250) // units per second
TRACER_LENGTH :: f32(5) // length of the visible streak
TRACER_MAX_RANGE :: f32(150) // end point when the shot hits nothing
TRACER_WIDTH :: f32(0.03)
TRACER_GLOW_WIDTH :: f32(0.12)
TRACER_COLOR :: core.Color{255, 240, 170, 255}
TRACER_GLOW_COLOR :: core.Color{255, 190, 90, 90}
// Muzzle position relative to the eye: right, up, forward.
MUZZLE_OFFSET :: [3]f32{0.22, -0.18, 0.6}

Tracer :: struct {
	alive: bool,
	start: [3]f32,
	end:   [3]f32,
	age:   f32,
}

tracer_spawn :: proc(game: ^Game, start, end: [3]f32) {
	game.tracers[game.next_tracer] = Tracer {
		alive = true,
		start = start,
		end   = end,
	}
	game.next_tracer = (game.next_tracer + 1) % MAX_TRACERS // oldest is overwritten
}

tracers_update :: proc(game: ^Game, dt: f32) {
	for &t in game.tracers {
		if !t.alive {
			continue
		}
		t.age += dt
		if t.age * TRACER_SPEED > linalg.length(t.end - t.start) + TRACER_LENGTH {
			t.alive = false // tail has reached the end point
		}
	}
}

// Thin quad from a to b, turned around its own axis to face the eye.
draw_ribbon :: proc(renderer: ^render.Renderer, a, b, eye: [3]f32, width: f32, color: core.Color) {
	side := linalg.cross(b - a, eye - (a + b) * 0.5)
	length := linalg.length(side)
	if length < 1e-6 {
		return // looking straight along it
	}
	side *= width * 0.5 / length
	render.triangle3d(renderer, a - side, a + side, b + side, color)
	render.triangle3d(renderer, a - side, b + side, b - side, color)
}

tracers_draw :: proc(game: ^Game, renderer: ^render.Renderer, eye: [3]f32) {
	for t in game.tracers {
		if !t.alive {
			continue
		}
		total := linalg.length(t.end - t.start)
		if total < 1e-4 {
			continue
		}
		dir := (t.end - t.start) / total
		travelled := t.age * TRACER_SPEED
		head := t.start + dir * min(travelled, total)
		tail := t.start + dir * clamp(travelled - TRACER_LENGTH, 0, total)

		draw_ribbon(renderer, tail, head, eye, TRACER_GLOW_WIDTH, TRACER_GLOW_COLOR)
		draw_ribbon(renderer, tail, head, eye, TRACER_WIDTH, TRACER_COLOR)
	}
}

DrawableKind :: enum u8 {
	Deer,
	Prop,
	Terrain,
	Tower, // index = box * 6 + face
}

Drawable :: struct {
	dist2: f32, // squared distance from the eye
	kind:  DrawableKind,
	index: int,
}

game_draw :: proc(
	game: ^Game,
	renderer: ^render.Renderer,
	atlas: assets.AtlasHandle,
	font: assets.FontHandle,
	screen: [2]f32,
	cam: core.Camera3D,
) {
	eye := cam.position

	// Background: sky and ground, split at the horizon (screen space).
	render.renderer_set_camera(renderer, SCREEN_CAMERA_INDEX)
	horizon := clamp(camera_horizon_y(cam), 0, screen.y)
	render.rect(renderer, {0, 0, screen.x, horizon}, SKY_COLOR)
	render.rect(renderer, {0, horizon, screen.x, screen.y - horizon}, GROUND_COLOR)

	// World: collect, sort far to near, draw.
	// Full 3D distance: from the tower, the terrain far below must sort
	// behind the platform even though it's horizontally close.
	dist2 :: proc(pos, eye: [3]f32) -> f32 {
		d := pos - eye
		return linalg.dot(d, d)
	}

	drawables := make(
		[]Drawable,
		MAX_DEER + MAX_PROPS + TERRAIN_TRIANGLES + MAX_TOWER_BOXES * 6,
		context.temp_allocator,
	)
	count := 0

	// Skip anything beyond VIEW_DISTANCE or clearly behind the camera.
	look, _, _ := camera_basis(cam)
	look_flat := [2]f32{look.x, look.z}
	cull := linalg.length(look_flat) > 0.1 // looking nearly straight down: draw all
	if cull {
		look_flat = linalg.normalize(look_flat)
	}
	visible :: proc(pos, eye: [3]f32, look_flat: [2]f32, cull: bool, margin: f32) -> bool {
		to := [2]f32{pos.x - eye.x, pos.z - eye.z}
		if to.x * to.x + to.y * to.y > VIEW_DISTANCE * VIEW_DISTANCE {
			return false
		}
		return !cull || linalg.dot(to, look_flat) >= -margin
	}

	// Only scan the cells within VIEW_DISTANCE of the eye.
	reach := int(VIEW_DISTANCE / TERRAIN_CELL) + 1
	eye_ix := int((eye.x + TERRAIN_HALF_SIZE) / TERRAIN_CELL)
	eye_iz := int((eye.z + TERRAIN_HALF_SIZE) / TERRAIN_CELL)
	for iz in max(eye_iz - reach, 0) ..< min(eye_iz + reach + 1, TERRAIN_CELLS) {
		for ix in max(eye_ix - reach, 0) ..< min(eye_ix + reach + 1, TERRAIN_CELLS) {
			for half in 0 ..< 2 {
				i := (iz * TERRAIN_CELLS + ix) * 2 + half
				a, b, c := terrain_triangle(&game.terrain, i)
				centre := (a + b + c) / 3
				if !visible(centre, eye, look_flat, cull, TERRAIN_CELL * 2) {
					continue
				}
				d := math.sqrt(dist2(centre, eye)) + TERRAIN_SORT_BIAS
				drawables[count] = {d * d, .Terrain, i}
				count += 1
			}
		}
	}

	// Tower faces facing the camera. Sorted by their farthest corner, so big
	// faces (the floor) go behind the smaller parts standing on them.
	for b, bi in game.tower.boxes[:game.tower.box_count] {
		for face in 0 ..< 6 {
			corners, normal := box_face(b, face)
			centre := (corners[0] + corners[1] + corners[2] + corners[3]) / 4
			if linalg.dot(normal, eye - centre) <= 0 {
				continue // back face
			}
			if !visible(centre, eye, look_flat, cull, 6) {
				continue
			}
			farthest: f32
			for corner in corners {
				farthest = max(farthest, dist2(corner, eye))
			}
			drawables[count] = {farthest, .Tower, bi * 6 + face}
			count += 1
		}
	}

	// Props and deer: same distance / behind-camera culling.
	for prop, i in game.props[:game.prop_count] {
		if visible(prop.pos, eye, look_flat, cull, prop.size.x) {
			drawables[count] = {dist2(prop.pos, eye), .Prop, i}
			count += 1
		}
	}
	for d, i in game.deer {
		if d.alive && visible(d.pos, eye, look_flat, cull, d.size.x) {
			drawables[count] = {dist2(d.pos, eye), .Deer, i}
			count += 1
		}
	}
	slice.sort_by(
		drawables[:count],
		proc(a, b: Drawable) -> bool {
			return a.dist2 > b.dist2 // farthest first
		},
	)

	render.renderer_set_camera(renderer, WORLD_CAMERA_INDEX)
	for item in drawables[:count] {
		switch item.kind {
		case .Tower:
			b := game.tower.boxes[item.index / 6]
			corners, normal := box_face(b, item.index % 6)
			light := 0.45 + 0.55 * max(linalg.dot(normal, linalg.normalize(SUN_DIRECTION)), 0)
			color := shade_color(b.color, light)
			render.triangle3d(renderer, corners[0], corners[1], corners[2], color)
			render.triangle3d(renderer, corners[0], corners[2], corners[3], color)
		case .Terrain:
			a, b, c := terrain_triangle(&game.terrain, item.index)
			distance := math.sqrt(item.dist2) - TERRAIN_SORT_BIAS
			fog := clamp((distance - FOG_START) / (FOG_END - FOG_START), 0, 1)
			color := lerp_color(game.terrain.colors[item.index], GROUND_COLOR, fog)
			render.triangle3d(renderer, a, b, c, color)
		case .Prop:
			prop := game.props[item.index]
			render.sprite3d(
				renderer,
				atlas,
				PROP_INFO[prop.kind].sprite,
				billboard_corners(prop.pos, prop.size, eye),
				flip = prop.flip,
			)
		case .Deer:
			d := game.deer[item.index]

			// Texture faces right: mirror when running leftward on screen.
			right, _ := billboard_axes(d.pos, eye)
			flip: core.Flip
			if linalg.dot(d.vel, right) < 0 {
				flip = {.X}
			}

			color := core.WHITE
			if d.dying > 0 {
				t := d.dying / DEATH_DURATION
				color = core.Color{255, 60, 60, u8(255 * t)}
			}
			// Eats while stopped (keeps the frame if shot mid-meal).
			frame := DEER_FRAME_RUN
			if d.paused > 0 {
				frame = DEER_FRAME_EAT
			}
			render.sprite3d(
				renderer,
				atlas,
				"deer-sheet",
				billboard_corners(d.pos, d.size, eye),
				color,
				flip,
				sheet_frame(frame, DEER_SHEET_FRAMES),
			)
		}
	}

	// Tracers on top of the world. No depth buffer: they can show through
	// things standing between the camera and the streak.
	tracers_draw(game, renderer, eye)

	// HUD (screen space)
	render.renderer_set_camera(renderer, SCREEN_CAMERA_INDEX)

	accuracy := 0
	if game.shots > 0 {
		accuracy = game.score * 100 / game.shots
	}
	hud := fmt.tprintf("Score: %d   Accuracy: %d%%", game.score, accuracy)
	render.text(renderer, hud, font, 32, {16, 16, screen.x, 48}, core.WHITE)
	render.text(
		renderer,
		"mouse look   WASD move   Ctrl run   Space jump   Shift zoom   LMB shoot   Esc menu",
		font,
		32,
		{16, screen.y - 48, screen.x, 48},
		core.Color{255, 255, 255, 160},
	)

	// Crosshair fixed at the screen centre, on top of everything.
	// Hidden while paused: the system cursor is back.
	if game.paused {
		return
	}
	crosshair_color := core.WHITE
	if game.shot_flash > 0 {
		crosshair_color = core.Color{255, 200, 80, 255}
	}
	render.sprite(
		renderer,
		atlas,
		"crosshair",
		{
			(screen.x - CROSSHAIR_SIZE.x) / 2,
			(screen.y - CROSSHAIR_SIZE.y) / 2,
			CROSSHAIR_SIZE.x,
			CROSSHAIR_SIZE.y,
		},
		crosshair_color,
	)
}

// --- pause menu -------------------------------------------------------------
// Esc toggles it. While open the game is frozen and the mouse is released to
// the system so the buttons can be clicked.

MenuAction :: enum u8 {
	None,
	Pause, // menu just opened
	Resume, // menu just closed
	Quit,
}

MenuButton :: enum u8 {
	Resume,
	Quit,
}

@(rodata)
MENU_BUTTON_LABELS := [MenuButton]string {
	.Resume = "Resume",
	.Quit   = "Quit",
}

MENU_BUTTON_SIZE :: [2]f32{280, 56}
MENU_BUTTON_GAP :: f32(16)
MENU_OVERLAY_COLOR :: core.Color{0, 0, 0, 150}
MENU_BUTTON_COLOR :: core.Color{40, 52, 40, 230}
MENU_BUTTON_HOVER_COLOR :: core.Color{84, 116, 72, 240}

menu_button_rect :: proc(button: MenuButton, screen: [2]f32) -> core.Rect {
	count := f32(len(MenuButton))
	total_height := count * MENU_BUTTON_SIZE.y + (count - 1) * MENU_BUTTON_GAP
	top := (screen.y - total_height) / 2 + 40 // leaves room for the title
	return {
		(screen.x - MENU_BUTTON_SIZE.x) / 2,
		top + f32(button) * (MENU_BUTTON_SIZE.y + MENU_BUTTON_GAP),
		MENU_BUTTON_SIZE.x,
		MENU_BUTTON_SIZE.y,
	}
}

menu_update :: proc(game: ^Game, screen: [2]f32) -> MenuAction {
	if platform.key_pressed(.Escape) {
		game.paused = !game.paused
		return game.paused ? MenuAction.Pause : MenuAction.Resume
	}

	if !game.paused || !platform.mouse_button_pressed(.Left) {
		return .None
	}

	mouse := platform.mouse_position()
	for button in MenuButton {
		if !core.rect_contains(menu_button_rect(button, screen), mouse) {
			continue
		}
		switch button {
		case .Resume:
			game.paused = false
			return .Resume
		case .Quit:
			return .Quit
		}
	}
	return .None
}

menu_draw :: proc(
	game: ^Game,
	renderer: ^render.Renderer,
	font: assets.FontHandle,
	screen: [2]f32,
) {
	if !game.paused {
		return
	}

	text_centered :: proc(
		renderer: ^render.Renderer,
		font: assets.FontHandle,
		text: string,
		size: u32,
		rect: core.Rect,
		color: core.Color,
	) {
		measured := assets.font_text_measure(
			assets.library_get_font(renderer.library, font),
			text,
			size,
		)
		x := rect.x + (rect.w - measured.x) / 2
		y := rect.y + (rect.h - measured.y) / 2
		render.text(renderer, text, font, size, {x, y, measured.x + 1, measured.y}, color)
	}

	render.renderer_set_camera(renderer, SCREEN_CAMERA_INDEX)
	render.rect(renderer, {0, 0, screen.x, screen.y}, MENU_OVERLAY_COLOR)

	first := menu_button_rect(MenuButton(0), screen)
	text_centered(renderer, font, "PAUSED", 64, {0, first.y - 120, screen.x, 80}, core.WHITE)

	mouse := platform.mouse_position()
	for button in MenuButton {
		rect := menu_button_rect(button, screen)
		color := MENU_BUTTON_COLOR
		if core.rect_contains(rect, mouse) {
			color = MENU_BUTTON_HOVER_COLOR
		}
		render.rect(renderer, rect, color)
		text_centered(renderer, font, MENU_BUTTON_LABELS[button], 32, rect, core.WHITE)
	}
}

main :: proc() {
	// --- LEAKS TRACKING ---
	tracked_allocator, tracking_allocator := track_start(context.allocator)
	context.allocator = tracked_allocator

	defer track_finish(tracking_allocator)

	opts: bit_set[runtime.Logger_Option] = {.Level}
	context.logger = log.create_console_logger(opt = opts)
	defer log.destroy_console_logger(context.logger)
	// ---------

	// --- WINDOW & APP ---
	width: f32 = 1080
	height: f32 = 720

	engine, engine_ok := app.engine_create("Ome", i32(width), i32(height))
	if !engine_ok {
		return
	}
	defer app.engine_destroy(engine)
	// ---------

	// --- RESOURCES ---
	library := engine.renderer.library

	font_handle, ferr := assets.library_load_font(
		library,
		"assets/fonts/Iosevka.ttf",
		"iosevka",
		{32, 64},
	)
	if ferr != .None {
		return
	}

	ok := assets.library_load_atlases(library, "assets/textures")
	if !ok {
		return
	}
	// ---------

	// --- UI ---
	screen_rect := core.Rect{0, 0, width, height}
	stage := ui.stage_create(library)
	defer ui.stage_destroy(stage)

	app.engine_add_event_handler(engine, stage, ui.stage_handle_event)

	scene_handle := ui.stage_add_scene(stage, "main", screen_rect)
	scene := ui.stage_get_scene(stage, scene_handle)
	scene.debug = true
	ui.stage_show_scene(stage, scene_handle)
	// ---------

	// --- SCRIPT ---
	vm, vm_ok := script.vm_create()
	if !vm_ok {
		return
	}
	defer script.vm_destroy(vm)
	// ---------

	// --- API ---
	host := api.host_create(engine.renderer, engine.window, &engine.clock, font_handle)
	defer api.host_destroy(host)
	api.host_register(host, vm)

	// ---------

	// --- BIND ---
	binder := bind.binder_create(stage, vm, library)
	defer bind.binder_destroy(binder)

	bind.binder_add_view(
		binder,
		bind.NO_LUA,
		"assets/ui/main.json",
		scene_handle,
		scene.root_handle,
	)

	// --- CAMERAS ---
	render.renderer_get_camera2d(engine.renderer, 1).zoom = 1

	// render.renderer_set_camera3d(
	// 	engine.renderer,
	// 	2,
	// 	core.Camera3D {
	// 		position = {3, 3, 5},
	// 		target = {0, 0, 0},
	// 		up = {0, 1, 0},
	// 		fov_y = math.to_radians_f32(60),
	// 		near = 0.1,
	// 		far = 100,
	// 		viewport = {0, 0, width, height},
	// 	},
	// )

	// Eye height ~1.7, looking slightly down across the field toward -Z.
	render.renderer_set_camera3d(
		engine.renderer,
		WORLD_CAMERA_INDEX,
		core.Camera3D {
			position = {0, 1.7, 0},
			target = {0, 1.0, -20},
			up = {0, 1, 0},
			fov_y = math.to_radians_f32(CAMERA_FOV),
			near = 0.1,
			far = 160,
			viewport = {0, 0, width, height},
		},
	)
	// ---------


	// --- GAME ---
	player_atlas, player_atlas_found := assets.library_find_atlas(library, "player")
	if !player_atlas_found {
		log.error("huntinggrounds: player_atlas not loaded")
		return
	}

	platform.cursor_set_visible(false)
	if !platform.window_set_relative_mouse(engine.window, true) {
		log.warn("huntinggrounds: relative mouse mode unavailable, mouse look will not work")
	}

	// The engine quits on Esc unless a handler consumes the key first.
	// Esc opens the pause menu instead (polled in menu_update).
	app.engine_add_event_handler(engine, nil, proc(_: rawptr, event: platform.Event) -> bool {
		key, is_key := event.(platform.KeyEvent)
		return is_key && key.key == .Escape
	})

	// Heap: ~500 KB (terrain grid), too big for the stack.
	game := new(Game)
	defer free(game)
	game_reset(game)
	// ---------

	// --- LOOP ---
	for app.engine_next_frame(engine) {
		// bind.binder_update(binder, engine.clock.dt)

		// render.renderer_set_camera(engine.renderer, 1)
		// bind.binder_draw(binder)

		// ui.stage_render(stage, engine.renderer)
		// render.renderer_set_camera(engine.renderer, 1)
		// render.text(
		// 	engine.renderer,
		// 	fmt.tprint(engine.clock.fps),
		// 	font_handle,
		// 	64,
		// 	{0, screen_rect.h / 2, 500, 500},
		// 	core.Color{0, 0, 255, 255},
		// )

		screen := [2]f32{engine.window.info.logical_width, engine.window.info.logical_height}

		action := menu_update(game, screen)
		switch action {
		case .Pause:
			_ = platform.window_set_relative_mouse(engine.window, false)
			platform.cursor_set_visible(true)
		case .Resume:
			platform.cursor_set_visible(false)
			_ = platform.window_set_relative_mouse(engine.window, true)
		case .Quit:
			engine.quit = true
		case .None:
		}

		// Frozen while paused, and on the frame the menu toggles, so the click
		// on "Resume" doesn't also fire a shot.
		running := !game.paused && action == .None

		world_camera := render.renderer_get_camera3d(engine.renderer, WORLD_CAMERA_INDEX)
		if running {
			world_camera.fov_y = game_update_zoom(game, engine.clock.dt)
			game_update_look(game)
			game_update_move(game, engine.clock.dt)
			world_camera.position = player_eye(game.player)
			world_camera.target = world_camera.position + player_forward(game.player)
		}
		cam := world_camera^

		if running {
			game_update(game, engine.clock.dt, cam)
		}
		game_draw(game, engine.renderer, player_atlas, font_handle, screen, cam)
		menu_draw(game, engine.renderer, font_handle, screen)

		// FPS counter, top-right. clock.fps is averaged over 1 second windows.
		fps_text := fmt.tprintf("%.0f FPS", engine.clock.fps)
		fps_size := assets.font_text_measure(
			assets.library_get_font(library, font_handle),
			fps_text,
			32,
		)
		render.renderer_set_camera(engine.renderer, SCREEN_CAMERA_INDEX)
		render.text(
			engine.renderer,
			fps_text,
			font_handle,
			32,
			{screen.x - fps_size.x - 16, 16, fps_size.x + 1, fps_size.y},
			core.Color{255, 255, 120, 255},
		)
	}
}
