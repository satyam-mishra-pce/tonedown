"""ToneDown website: the swear jar, rendered with Blender (Cycles).

Built from code like the app icon (tonedown-icons/scenes/quote.py), with the same porcelain and the
same coral glow: a clear glass jar, a porcelain lid whose coin slot glows coral like the icon's bleep
bar, and silver coins. The coins drop one at a time with rigid body physics, in four batches, and each
fill level is rendered from the same simulation, so a fuller jar keeps the coins of the emptier one
where they landed. Nothing is imported: no models, textures or generated images.

scripts/render-site-jar.sh runs this and turns the fullest level into the website's img/jar.webp. By hand:
  Blender -b --factory-startup -P scripts/site-jar.py -- --out DIR [--size 1100] [--samples 300] [--states 0,1,2,3,4]
It writes jar-<level>.png for each level asked for.
"""
import argparse
import math
import os
import random
import sys

import bmesh
import bpy
from mathutils import Vector

CORAL = "#FF6B57"

argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
p = argparse.ArgumentParser()
p.add_argument("--out", required=True)
p.add_argument("--size", type=int, default=1100, help="image width and height")
p.add_argument("--samples", type=int, default=300)
p.add_argument("--states", default="0,1,2,3,4")
p.add_argument("--seed", type=int, default=7)
a = p.parse_args(argv)
os.makedirs(a.out, exist_ok=True)
random.seed(a.seed)

# Coins in the jar at each fill level (cumulative).
LEVELS = [0, 9, 30, 70, 132]


def hex_lin(h, alpha=1.0):
    h = h.lstrip("#")

    def lin(c):
        c = int(c, 16) / 255
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    return (lin(h[0:2]), lin(h[2:4]), lin(h[4:6]), alpha)


# ------------------------------------------------------------------ scene

bpy.ops.wm.read_factory_settings(use_empty=True)
S = bpy.context.scene
S.render.engine = "CYCLES"
prefs = bpy.context.preferences.addons["cycles"].preferences
try:
    prefs.compute_device_type = "METAL"
    prefs.get_devices()
    for d in prefs.devices:
        d.use = True
    S.cycles.device = "GPU"
except Exception:
    S.cycles.device = "CPU"
S.cycles.samples = a.samples
S.cycles.use_denoising = True
S.cycles.max_bounces = 16
S.cycles.transmission_bounces = 16
S.cycles.glossy_bounces = 8
S.cycles.transparent_max_bounces = 16
S.cycles.caustics_reflective = False
S.cycles.caustics_refractive = False
S.cycles.blur_glossy = 0.5
S.render.resolution_x = a.size
S.render.resolution_y = a.size
S.render.resolution_percentage = 100
S.render.image_settings.file_format = "PNG"
S.render.image_settings.color_mode = "RGBA"
S.render.image_settings.color_depth = "16"
S.view_settings.view_transform = "Standard"
S.view_settings.look = "None"
S.render.fps = 30

world = bpy.data.worlds.new("World")
world.use_nodes = True
world.node_tree.nodes["Background"].inputs["Color"].default_value = (0, 0, 0, 1)
S.world = world


def material(name, **inputs):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    b = m.node_tree.nodes["Principled BSDF"]
    for key, value in inputs.items():
        socket = b.inputs[key.replace("_", " ")]
        if isinstance(value, str):
            value = hex_lin(value)
        socket.default_value = value
    return m


def glow(mat, seen, cast):
    """Emission that looks like the brand colour to the camera but still lights its neighbours."""
    nt = mat.node_tree
    lp = nt.nodes.new("ShaderNodeLightPath")
    mx = nt.nodes.new("ShaderNodeMix")
    mx.data_type = "FLOAT"
    mx.inputs["A"].default_value = cast
    mx.inputs["B"].default_value = seen
    nt.links.new(lp.outputs["Is Camera Ray"], mx.inputs["Factor"])
    nt.links.new(mx.outputs["Result"], nt.nodes["Principled BSDF"].inputs["Emission Strength"])
    return mat


porcelain = material("Porcelain", Base_Color="#D9D9DE", Roughness=0.14, Subsurface_Weight=0.5, Subsurface_Scale=0.015,
                     Coat_Weight=0.7, Coat_Roughness=0.04)
porcelain.node_tree.nodes["Principled BSDF"].inputs["Subsurface Radius"].default_value = (1.0, 0.9, 0.85)
coral = material("Bleep", Base_Color=CORAL, Roughness=0.18, Coat_Weight=0.8, Coat_Roughness=0.05, Emission_Color=CORAL)
glow(coral, seen=0.8, cast=16.0)
glass = material("Glass", Base_Color="#FFFFFF", Roughness=0.0, IOR=1.47, Transmission_Weight=1.0)
silver = material("Silver", Base_Color="#DADBE0", Metallic=1.0, Roughness=0.3)
silver_face = material("SilverFace", Base_Color="#D0D1D6", Metallic=1.0, Roughness=0.42)


def finish(name, bm, mat, smooth=True):
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=1e-7)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    mesh = bpy.data.meshes.new(name)
    bm.to_mesh(mesh)
    bm.free()
    for poly in mesh.polygons:
        poly.use_smooth = smooth
    ob = bpy.data.objects.new(name, mesh)
    S.collection.objects.link(ob)
    if mat:
        ob.data.materials.append(mat)
    return ob


def lathe(name, profile, mat, steps=192):
    """Spins (radius, z) points around Z. A point with radius 0 is a pole."""
    bm = bmesh.new()
    rings = []
    for r, z in profile:
        if r <= 1e-9:
            rings.append([bm.verts.new((0, 0, z))])
        else:
            rings.append([bm.verts.new((r * math.cos(2 * math.pi * k / steps), r * math.sin(2 * math.pi * k / steps), z)) for k in range(steps)])
    for ra, rb in zip(rings, rings[1:]):
        if len(ra) == 1 and len(rb) == 1:
            continue
        if len(ra) == 1:
            for k in range(steps):
                bm.faces.new((ra[0], rb[k], rb[(k + 1) % steps]))
        elif len(rb) == 1:
            for k in range(steps):
                bm.faces.new((ra[k], ra[(k + 1) % steps], rb[0]))
        else:
            for k in range(steps):
                bm.faces.new((ra[k], ra[(k + 1) % steps], rb[(k + 1) % steps], rb[k]))
    return finish(name, bm, mat)


def arc(cx, cz, r, a0, a1, n=12):
    return [(cx + r * math.cos(math.radians(a0 + (a1 - a0) * i / n)), cz + r * math.sin(math.radians(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]


def bez(p0, p1, p2, p3, n=20):
    return [tuple((1 - t) ** 3 * p0[i] + 3 * (1 - t) ** 2 * t * p1[i] + 3 * (1 - t) * t * t * p2[i] + t ** 3 * p3[i] for i in (0, 1))
            for t in [k / n for k in range(n + 1)]]


# ------------------------------------------------------------------ the jar

R = 0.9         # body radius
RN = 0.66       # neck radius (outer)
T = 0.04        # wall
TB = 0.09       # base
H_WALL = 1.30   # where the shoulder starts
H_NECK = 1.58   # where the neck starts
H_TOP = 1.72    # top of the rim
C = 0.16        # bottom corner radius

outer = [(0.0, 0.0)]
outer += arc(R - C, C, C, -90, 0, 14)
outer += [(R, H_WALL)]
outer += bez((R, H_WALL), (R, H_WALL + 0.17), (RN + 0.06, H_NECK - 0.03), (RN, H_NECK), 18)[1:]
outer += [(RN, H_TOP - 0.03)]
outer += arc(RN - 0.02, H_TOP - 0.03, 0.02, 0, 90, 6)[1:]
inner_top = [(RN - T, H_TOP - 0.01)]
inner = [(RN - T, H_TOP - 0.03), (RN - T, H_NECK + 0.01)]
inner += bez((RN - T, H_NECK + 0.01), (RN + 0.04 - T, H_NECK - 0.04), (R - T, H_WALL + 0.15), (R - T, H_WALL - 0.01), 18)[1:]
inner += [(R - T, TB + C - 0.04)]
inner += arc(R - C, TB + C - 0.04, C - T, 0, -90, 14)[1:]
inner += [(0.0, TB - 0.04 + T)]
jar = lathe("Jar", outer + inner_top + inner, glass)

# The lid: a porcelain cap with a slot, and the slot glows coral.
RL = RN + 0.07
LID0, LID1 = H_NECK + 0.03, H_TOP + 0.13
lid_profile = [(0.0, LID1)]
lid_profile += arc(RL - 0.065, LID1 - 0.065, 0.065, 90, 0, 12)[1:]
lid_profile += [(RL, LID0 + 0.03)]
lid_profile += arc(RL - 0.03, LID0 + 0.03, 0.03, 0, -90, 6)[1:]
lid_profile += [(RN + 0.005, LID0), (RN + 0.005, H_TOP + 0.005), (0.0, H_TOP + 0.005)]
lid = lathe("Lid", lid_profile, porcelain)

SLOT_L, SLOT_W, SLOT_D = 0.62, 0.105, 0.07     # tip to tip, width and depth of the coin slot
bpy.ops.mesh.primitive_cylinder_add(vertices=64, radius=SLOT_W / 2, depth=0.6, location=(0, 0, LID1))
cyl_a = bpy.context.object
cyl_a.location.x = -(SLOT_L / 2 - SLOT_W / 2)
bpy.ops.mesh.primitive_cylinder_add(vertices=64, radius=SLOT_W / 2, depth=0.6, location=(SLOT_L / 2 - SLOT_W / 2, 0, LID1))
cyl_b = bpy.context.object
bpy.ops.mesh.primitive_cube_add(size=1, location=(0, 0, LID1))
box = bpy.context.object
box.scale = (SLOT_L - SLOT_W, SLOT_W, 0.6)
for c in (cyl_a, cyl_b, box):
    c.location.z = LID1 + 0.3 - SLOT_D
for c in (cyl_a, cyl_b, box):
    mod = lid.modifiers.new("slot", "BOOLEAN")
    mod.operation = "DIFFERENCE"
    mod.object = c
    mod.solver = "EXACT"
deps = bpy.context.evaluated_depsgraph_get()
baked = bpy.data.meshes.new_from_object(lid.evaluated_get(deps))
lid.modifiers.clear()
old = lid.data
lid.data = baked
bpy.data.meshes.remove(old)
for c in (cyl_a, cyl_b, box):
    bpy.data.objects.remove(c, do_unlink=True)
# Keep the slot's edges crisp: split normals where faces meet at a steep angle.
for poly in lid.data.polygons:
    poly.use_smooth = True
try:
    lid.data.set_sharp_from_angle(angle=math.radians(35))
except Exception as e:
    print("sharp edges:", e)

# The glowing bar sits a little down inside the slot.
bar_r = 0.036
bar_len = SLOT_L - 0.036
bm = bmesh.new()
segs, rings = 48, 12
half = bar_len / 2 - bar_r
loops = []
for i in range(2 * rings + 2):
    top = i > rings
    phi = (-90 + 90 * i / rings) if not top else (90 * (i - rings - 1) / rings)
    r = bar_r * math.cos(math.radians(phi))
    x = bar_r * math.sin(math.radians(phi)) + (half if top else -half)
    loops.append([bm.verts.new((x, r * math.cos(2 * math.pi * k / segs), r * math.sin(2 * math.pi * k / segs))) for k in range(segs)])
for la, lb in zip(loops, loops[1:]):
    for k in range(segs):
        try:
            bm.faces.new((la[k], la[(k + 1) % segs], lb[(k + 1) % segs], lb[k]))
        except ValueError:
            pass
bar = finish("Bleep", bm, coral)
bar.location.z = LID1 + 0.004 - bar_r

# ------------------------------------------------------------------ floor

bpy.ops.mesh.primitive_plane_add(size=40, location=(0, 0, 0))
floor = bpy.context.object
fm = bpy.data.materials.new("Floor")
fm.use_nodes = True
nt = fm.node_tree
nt.nodes.clear()
out = nt.nodes.new("ShaderNodeOutputMaterial")
gloss = nt.nodes.new("ShaderNodeBsdfGlossy")
gloss.inputs["Roughness"].default_value = 0.09
gloss.inputs["Color"].default_value = (1, 1, 1, 1)
black = nt.nodes.new("ShaderNodeBsdfDiffuse")
black.inputs["Color"].default_value = (0, 0, 0, 1)
mixs = nt.nodes.new("ShaderNodeMixShader")
# reflection strength falls off with distance from the jar, to pure black
tc = nt.nodes.new("ShaderNodeTexCoord")
dist = nt.nodes.new("ShaderNodeVectorMath")
dist.operation = "LENGTH"
nt.links.new(tc.outputs["Object"], dist.inputs[0])
fall = nt.nodes.new("ShaderNodeMapRange")
fall.inputs["From Min"].default_value = 1.1
fall.inputs["From Max"].default_value = 2.0
fall.inputs["To Min"].default_value = 0.13
fall.inputs["To Max"].default_value = 0.0
fall.interpolation_type = "SMOOTHERSTEP"
nt.links.new(dist.outputs["Value"], fall.inputs["Value"])
nt.links.new(fall.outputs["Result"], mixs.inputs["Fac"])
nt.links.new(black.outputs[0], mixs.inputs[1])
nt.links.new(gloss.outputs[0], mixs.inputs[2])
nt.links.new(mixs.outputs[0], out.inputs["Surface"])
floor.data.materials.append(fm)

# ------------------------------------------------------------------ lights


def area(name, loc, power, size, size_y=None, color="#FFFFFF", target=(0, 0, 0.8)):
    light = bpy.data.lights.new(name, "AREA")
    light.energy = power
    light.color = hex_lin(color)[:3]
    light.size = size
    if size_y:
        light.shape = "RECTANGLE"
        light.size_y = size_y
    ob = bpy.data.objects.new(name, light)
    ob.location = loc
    ob.rotation_euler = (Vector(target) - Vector(loc)).to_track_quat("-Z", "Y").to_euler()
    ob.visible_glossy = False
    S.collection.objects.link(ob)
    return ob


area("Key", (-4.5, -6.0, 6.0), 320, 5)
area("Fill", (6.0, -5.5, 2.2), 150, 9)
area("Back", (-2.5, 4.5, 5.0), 420, 4, target=(0, 0, 1.6))
area("Top", (0.3, 0.2, 5.5), 120, 2.4, target=(0, 0, 0.4))


def softbox(name, loc, sx, sy, strength, target=(0, 0, 0.9), color="#FFFFFF", diffuse=True):
    """An emitting panel that the camera can't see. Glass, metal and porcelain reflect it."""
    bpy.ops.mesh.primitive_plane_add(size=1, location=loc)
    ob = bpy.context.object
    ob.name = name
    ob.scale = (sx, sy, 1)
    ob.rotation_euler = (Vector(target) - Vector(loc)).to_track_quat("Z", "Y").to_euler()
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    nt = m.node_tree
    nt.nodes.clear()
    o = nt.nodes.new("ShaderNodeOutputMaterial")
    e = nt.nodes.new("ShaderNodeEmission")
    e.inputs["Color"].default_value = hex_lin(color)
    # Soft edges: full strength in the middle, falling off to the border.
    tc = nt.nodes.new("ShaderNodeTexCoord")
    sp = nt.nodes.new("ShaderNodeSeparateXYZ")
    nt.links.new(tc.outputs["UV"], sp.inputs[0])
    def edge(sock):
        m1 = nt.nodes.new("ShaderNodeMath"); m1.operation = "SUBTRACT"; m1.inputs[1].default_value = 0.5
        nt.links.new(sock, m1.inputs[0])
        m2 = nt.nodes.new("ShaderNodeMath"); m2.operation = "ABSOLUTE"
        nt.links.new(m1.outputs[0], m2.inputs[0])
        return m2.outputs[0]
    mx = nt.nodes.new("ShaderNodeMath"); mx.operation = "MAXIMUM"
    nt.links.new(edge(sp.outputs["X"]), mx.inputs[0]); nt.links.new(edge(sp.outputs["Y"]), mx.inputs[1])
    rng = nt.nodes.new("ShaderNodeMapRange"); rng.interpolation_type = "SMOOTHSTEP"
    rng.inputs["From Min"].default_value = 0.22; rng.inputs["From Max"].default_value = 0.5
    rng.inputs["To Min"].default_value = strength; rng.inputs["To Max"].default_value = 0.0
    nt.links.new(mx.outputs[0], rng.inputs["Value"])
    nt.links.new(rng.outputs["Result"], e.inputs["Strength"])
    nt.links.new(e.outputs[0], o.inputs["Surface"])
    ob.data.materials.append(m)
    ob.visible_camera = False
    ob.visible_shadow = False
    ob.visible_diffuse = diffuse
    return ob


# Reflections only: two tall strips at the sides for the glass edges, a soft panel up front
# for the lid and shoulder, and a wide panel overhead that the coins pick up.
softbox("StripL", (-2.8, 1.4, 0.35), 0.5, 2.0, 1.8, diffuse=False)
softbox("StripR", (2.8, 1.4, 0.35), 0.5, 2.0, 1.2, diffuse=False)
softbox("Front", (-1.8, -4.6, 3.8), 5.0, 2.6, 0.3, diffuse=False)
softbox("Over", (0.0, 0.3, 4.6), 5.0, 3.8, 1.8, target=(0, 0, 0), diffuse=False)

# ------------------------------------------------------------------ camera

cam_data = bpy.data.cameras.new("Camera")
cam_data.lens = 85
cam_data.sensor_fit = "VERTICAL"
cam_data.sensor_height = 24
cam = bpy.data.objects.new("Camera", cam_data)
S.collection.objects.link(cam)
S.camera = cam
target = Vector((0, 0, 0.74))
elev = math.radians(23)
dist_cam = 10.4
cam.location = target + Vector((0, -math.cos(elev) * dist_cam, math.sin(elev) * dist_cam))
cam.rotation_euler = (target - cam.location).to_track_quat("-Z", "Y").to_euler()

# ------------------------------------------------------------------ coins

COIN_R, COIN_T = 0.15, 0.03


def coin_mesh():
    e, rim, dome = 0.008, 0.016, 0.0035
    t = COIN_T / 2
    face = [(COIN_R - rim - 0.003 - (COIN_R - rim - 0.003) * i / 8, t - 0.0015 + dome * (1 - (1 - i / 8) ** 2)) for i in range(9)]
    prof = [(x, -z) for x, z in reversed(face)]
    prof += [(COIN_R - rim, -t), (COIN_R - e, -t)]
    prof += arc(COIN_R - e, -t + e, e, -90, 0, 5)[1:]
    prof += arc(COIN_R - e, t - e, e, 0, 90, 5)[1:]
    prof += [(COIN_R - rim, t)] + face
    ob = lathe("CoinMesh", prof, silver, steps=72)
    ob.data.materials.append(silver_face)
    # the recessed faces get the slightly duller material
    for poly in ob.data.polygons:
        if abs(poly.normal.z) > 0.8 and math.hypot(poly.center.x, poly.center.y) < COIN_R - 0.02:
            poly.material_index = 1
    return ob.data


coin_data = coin_mesh()
bpy.data.objects.remove(bpy.data.objects["CoinMesh"], do_unlink=True)
# Physics uses a plain 16-sided disc of the same size; the detailed coin replaces it for rendering.
_t = COIN_T / 2
phys = lathe("CoinPhys", [(0.0, -_t), (COIN_R, -_t), (COIN_R, _t), (0.0, _t)], None, steps=16)
phys_data = phys.data
bpy.data.objects.remove(phys, do_unlink=True)

bpy.ops.rigidbody.world_add()
rbw = S.rigidbody_world
rbw.substeps_per_frame = 40
rbw.solver_iterations = 30
rbw.point_cache.frame_start = 1
rbw.point_cache.frame_end = 3000
S.frame_start, S.frame_end = 1, 3000

# The glass is too thin to collide reliably, so coins hit an invisible thick copy of its inside,
# with a chimney above the opening that keeps them from bouncing out.
col_profile = [(0.0, -0.4), (R + 0.4, -0.4), (R + 0.4, 9.0), (RN - T, 9.0)] + inner[:]
collider = lathe("Collider", col_profile, None, steps=96)
collider.hide_render = True
for ob, shape in ((collider, "MESH"), (floor, "BOX")):
    bpy.context.view_layer.objects.active = ob
    ob.select_set(True)
    bpy.ops.rigidbody.object_add()
    ob.rigid_body.type = "PASSIVE"
    ob.rigid_body.collision_shape = shape
    ob.rigid_body.friction = 0.6 if ob is floor else 0.5
    ob.rigid_body.restitution = 0.02
    ob.rigid_body.collision_margin = 0.004
    ob.select_set(False)

batches = [LEVELS[i + 1] - LEVELS[i] for i in range(len(LEVELS) - 1)]
STAGGER, SETTLE = 10, 70
coins = []   # (object, batch)
settled = []
f = 12
for b, n in enumerate(batches):
    for j in range(n):
        r = f + j * STAGGER
        ang = math.radians(j * 137.5 + random.uniform(-15, 15))
        rad = random.uniform(0.08, 0.24)
        x, y, z = rad * math.cos(ang), rad * math.sin(ang), H_TOP + 0.3 + random.uniform(0, 0.08)
        ob = bpy.data.objects.new(f"Coin{b}_{j}", phys_data)
        S.collection.objects.link(ob)
        # Parked well away until its turn, then it waits at its spot for a few frames and drops from rest.
        ob.location = (x + 24 + 0.6 * (j % 20), y + 0.6 * (j // 20), z + 2 * b)
        ob.keyframe_insert(data_path="location", frame=1)
        ob.keyframe_insert(data_path="location", frame=r - 4)
        ob.location = (x, y, z)
        ob.keyframe_insert(data_path="location", frame=r - 3)
        ob.keyframe_insert(data_path="location", frame=r - 1)
        # Coins drop roughly flat, the way they leave a hand, so they land and stay.
        ob.rotation_euler = (random.uniform(-0.6, 0.6), random.uniform(-0.6, 0.6), random.uniform(0, math.pi))
        bpy.context.view_layer.objects.active = ob
        ob.select_set(True)
        bpy.ops.rigidbody.object_add()
        rb = ob.rigid_body
        rb.type = "ACTIVE"
        rb.collision_shape = "CONVEX_HULL"
        rb.mass = 1.0
        rb.friction = 0.9
        rb.restitution = 0.0
        rb.collision_margin = 0.004
        rb.linear_damping = 0.4
        rb.angular_damping = 0.95
        # Coins at rest go to sleep, so the pile holds still until another coin lands on it.
        rb.use_deactivation = True
        rb.use_start_deactivated = False
        rb.deactivate_linear_velocity = 0.15
        rb.deactivate_angular_velocity = 0.35
        rb.kinematic = True
        ob.keyframe_insert(data_path="rigid_body.kinematic", frame=1)
        ob.keyframe_insert(data_path="rigid_body.kinematic", frame=r - 1)
        rb.kinematic = False
        ob.keyframe_insert(data_path="rigid_body.kinematic", frame=r)
        ob.select_set(False)
        for fc in ob.animation_data.action.fcurves:
            for kp in fc.keyframe_points:
                kp.interpolation = "CONSTANT"
        coins.append((ob, b))
    f += n * STAGGER + SETTLE
    settled.append(f - 4)
rbw.point_cache.frame_end = f + 2
S.frame_end = f + 2

states = [int(s) for s in a.states.split(",") if s.strip() != ""]
frames = [1] + settled
poses = []
if states:
    print("simulating", len(coins), "coins", flush=True)
    for f in range(1, S.frame_end + 1):
        S.frame_set(f)
    print("simulated", flush=True)
    for fr in frames:
        S.frame_set(fr)
        poses.append({ob.name: ob.matrix_world.copy() for ob, b in coins})
# Freeze: no more physics or keyframes, so nothing can reset the poses while rendering.
for ob, b in coins:
    ob.animation_data_clear()
    ob.data = coin_data
for ob in [o for o, b in coins] + [collider, floor]:
    if ob.rigid_body:
        bpy.context.view_layer.objects.active = ob
        ob.select_set(True)
        bpy.ops.rigidbody.object_remove()
        ob.select_set(False)
bpy.ops.rigidbody.world_remove()
bpy.data.objects.remove(collider, do_unlink=True)
S.frame_set(1)

# ------------------------------------------------------------------ bloom on the bar

S.view_layers[0].use_pass_emit = True
S.use_nodes = True
ct = S.node_tree
ct.nodes.clear()
rl = ct.nodes.new("CompositorNodeRLayers")
glare = ct.nodes.new("CompositorNodeGlare")
glare.glare_type = "FOG_GLOW"
glare.quality = "HIGH"
try:
    glare.threshold = 0.0
    glare.size = 7
except Exception:
    pass
for name, val in (("Threshold", 0.0), ("Size", 0.6), ("Strength", 1.0)):
    if name in glare.inputs:
        glare.inputs[name].default_value = val
add = ct.nodes.new("CompositorNodeMixRGB")
add.blend_type = "ADD"
add.inputs[0].default_value = 0.55
comp = ct.nodes.new("CompositorNodeComposite")
ct.links.new(rl.outputs["Emit"], glare.inputs["Image"])
ct.links.new(rl.outputs["Image"], add.inputs[1])
ct.links.new(glare.outputs["Image"], add.inputs[2])
ct.links.new(add.outputs["Image"], comp.inputs["Image"])

# ------------------------------------------------------------------ render the fill levels

for k in states:
    for ob, b in coins:
        ob.matrix_world = poses[k][ob.name]
        ob.hide_render = b >= k
    S.render.filepath = os.path.join(a.out, f"jar-{k}.png")
    bpy.ops.render.render(write_still=True)
    print("rendered", k, flush=True)
