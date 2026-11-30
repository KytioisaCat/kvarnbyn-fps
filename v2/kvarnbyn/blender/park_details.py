"""Kvarnbyparkens kvarnsten och torgets båglagda smågatsten."""
import math
from blender_materials import image_node, solid_material
from modelkit import color


def square_material(directory):
    mat = solid_material('Torget_baglagd_granit', color('#88847e'), .91)
    nodes = mat.node_tree.nodes
    links = mat.node_tree.links
    shader = nodes.get('Principled BSDF')
    albedo = image_node(nodes, directory/'PavingStones049_1K-JPG_Color.jpg', 'sRGB')
    relief = image_node(nodes, directory/'PavingStones049_1K-JPG_NormalGL.jpg', 'Non-Color')
    normal = nodes.new('ShaderNodeNormalMap')
    normal.inputs['Strength'].default_value = .45
    links.new(albedo.outputs['Color'], shader.inputs['Base Color'])
    links.new(relief.outputs['Color'], normal.inputs['Color'])
    links.new(normal.outputs['Normal'], shader.inputs['Normal'])
    mat['tile_size_m'] = 1.65
    return mat


def within_outline(tri, outline):
    x = sum(p[0] for p in tri)/3
    z = sum(p[2] for p in tri)/3
    inside = False
    for (ax,az),(bx,bz) in zip(outline,outline[1:]+outline[:1]):
        if (az>z) != (bz>z) and x < ax+(z-az)*(bx-ax)/(bz-az):
            inside = not inside
    return inside


def millstone(kit, materials, ground, centre):
    x,z = centre
    y = ground(x,z)
    kit.beam('Kvarnsten_fot', materials['stone'], (x,-z,y-.25),(x,-z,y+.46),.32,12)
    kit.beam('COL_Kvarnsten_fot', materials['collision'], (x,-z,y-.25),(x,-z,y+.46),.32,12)
    # Annular table with the original spindle bore, open from both sides.
    rings = []
    for i in range(32):
        angle = math.tau*i/32
        rings.append([(x+r*math.cos(angle),-z+r*math.sin(angle),y+h)
                      for r,h in ((.12,.46),(.75,.46),(.75,.65),(.12,.65))])
    for a,b in zip(rings,rings[1:]+rings[:1]):
        for j in range(4):
            k=(j+1)%4
            points=[a[j],b[j],b[k],a[k]]
            kit.face('Kvarnsten',materials['stone'],points)
            kit.face('COL_Kvarnsten',materials['collision'],points)


def spring_horse(kit, materials, x, z, floor):
    """A small farm-animal rider interpreted from the municipal description."""
    name = 'Kvarnbyparken_gunghast'
    coat = solid_material('Gunghast_ockra', color('#ae6239'), .77)
    def at(along, across, height):
        return x+along, -z+across, floor+height
    spring = [at(.072*math.cos(i*math.pi/6), .072*math.sin(i*math.pi/6), .03+i*.007)
              for i in range(49)]
    for a,b in zip(spring,spring[1:]):
        kit.beam(name,materials['iron'],a,b,.018,6)
    # Two cut wooden silhouettes around a low saddle and steel handles.
    profile = [(-.39,.41),(-.40,.69),(-.31,.63),(-.20,.67),(.10,.64),
               (.21,.91),(.26,.96),(.27,.87),(.35,.85),(.45,.76),
               (.42,.71),(.31,.73),(.24,.55),(.18,.40)]
    for side in (-.12,.12):
        for face_side in (-.017,.017):
            outline=[at(a,side+face_side,h) for a,h in profile]
            kit.face(name,coat,outline if face_side<0 else outline[::-1])
        for i,(a,h) in enumerate(profile):
            b,k=profile[(i+1)%len(profile)]
            kit.face(name,coat,[at(a,side-.017,h),at(a,side+.017,h),at(b,side+.017,k),at(b,side-.017,k)])
    kit.box(name,materials['trim_dark'],at(-.075,0,.63),(.43,.25,.045))
    kit.beam(name,materials['iron'],at(.26,-.20,.78),at(.26,.20,.78),.019,8)
    kit.box('COL_'+name,materials['collision'],at(-.035,0,.49),(.68,.26,.35))
