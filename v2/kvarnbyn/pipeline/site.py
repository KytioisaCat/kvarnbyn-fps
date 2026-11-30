#!/usr/bin/env python3
"""Platsens markytor för hela zonen: terräng, gator, trottoarer, kantsten, ytor, ån, broar.

Generalisering av torget-provets prepare_site.py, skriven för att skala (spatial index och
vektoriserad shapely i stället för loopar över alla vägar per punkt).

Regler:
- Gatuprofil = LiDAR-DTM längs mittlinjen, utjämnad (~6 m), så att diken/gropar i DTM:en
  inte syns. Gatan äger sin yta; terrängen under sänks och blandas ut 2,5 m utanför.
- Parkeringar/torg = plan anpassat mot DTM (lutning ≤ 6 %), plan äger ytan.
- Ån: vattenyta längs mittlinjen ur DTM, utjämnad och aldrig stigande nedströms;
  botten 0,7 m under ytan; stenmur där strandkanten ligger ≥ 0,8 m över vattnet.
- Broar: däck rakt mellan landningarnas gatuhöjder, minst 2 m över vattnet.

    tools/venv/bin/python v2/kvarnbyn/pipeline/site.py
"""
import argparse, json, math, time
from pathlib import Path
import numpy as np
import shapely
from shapely.geometry import LineString, Polygon, Point, box, MultiPolygon
from shapely.ops import unary_union, substring
from shapely.strtree import STRtree
import mapbox_earcut as earcut

from garden_levels import grade_house_ground, levels as garden_levels
from common import ZONE, BACKDROP, DATA, Y_OFFSET, raw_height, land_class
from terrain_cover import exposure
from road_layout import corridor
from road_review_checks import make_checks
from authored_ground import AuthoredGround, SurfaceReference
from roten_ground import RotenGround
from stalliden import StallidenGround
from stalliden_garden import StallidenGarden
from m25_ground import M25Ground
from north_bank_ground import NorthBankGround

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--stage-dir', type=Path, help='Write site/nav/game here, without touching active Godot assets.')
options = parser.parse_args()
OUTPUT = options.stage_dir.resolve() if options.stage_dir else DATA
OUTPUT.mkdir(parents=True, exist_ok=True)

T0 = time.time()
city = json.loads((DATA / 'city.json').read_text())
zone = box(*ZONE)
work = zone.buffer(30, join_style=2)
TILE = 100.0
DRIVE = {'primary', 'secondary', 'tertiary', 'residential', 'living_street', 'unclassified', 'service',
         'primary_link', 'secondary_link', 'tertiary_link', 'trunk', 'trunk_link', 'motorway', 'motorway_link'}
SIDEWALK = {'primary', 'secondary', 'tertiary', 'residential', 'living_street', 'unclassified', 'tertiary_link'}
FOOT = {'footway', 'pedestrian', 'cycleway'}   # trappor byggs som egna steg (stairs)
TRAIL = {'path', 'track'}


def log(msg):
    print(f'[{time.time() - T0:6.1f}s] {msg}', flush=True)


def polys_of(g):
    if g.is_empty: return []
    if isinstance(g, Polygon): return [g]
    return [p for p in getattr(g, 'geoms', []) if isinstance(p, Polygon) and not p.is_empty]


# ---------- profiler längs gator ----------
def profile_for(line):
    L = line.length
    n = max(2, int(math.ceil(L / 2.0)) + 1)
    s = np.linspace(0, L, n)
    pts = shapely.line_interpolate_point(line, s)
    xy = shapely.get_coordinates(pts)
    h = raw_height(xy[:, 0], xy[:, 1])
    if n >= 5:
        k = np.array([1, 4, 6, 4, 1], float); k /= k.sum()
        hp = np.pad(h, 2, mode='edge')
        h = np.convolve(hp, k, mode='valid')
    return s, h


roads = [r for r in city['roads'] if not r['tunnel']]
ground_roads, bridge_roads = [], []
for r in roads:
    line = LineString(r['line_xz'])
    if not line.intersects(work) or line.length < 0.5: continue
    (bridge_roads if r['bridge'] else ground_roads).append((r, line))
profiles = []
for r, line in ground_roads:
    s, h = profile_for(line)
    profiles.append((r, line, s, h))
log(f'{len(profiles)} gatuprofiler, {len(bridge_roads)} broar')

# ---------- ån ----------
river_lines = [LineString(w['line_xz']) for w in city['waterways']]
river_lines = [l for l in river_lines if l.intersects(work.buffer(200))]
water_polys = [Polygon(p['polygon_xz']).buffer(0) for p in city['water_polygons']]
channel = unary_union([l.buffer(w['channel_width_m'] / 2, cap_style=2, join_style=2) for l, w in zip(river_lines, city['waterways'])] + water_polys).buffer(0)
channel = channel.intersection(work)
river_prof = []
for line in river_lines:
    L = line.length; n = max(2, int(L / 2) + 1); s = np.linspace(0, L, n)
    xy = shapely.get_coordinates(shapely.line_interpolate_point(line, s))
    # vattenytan: lägsta DTM i tvärled (±3 m) ≈ vattenspegeln i laserdatan
    d = np.array([[0, 0]])
    nx = np.gradient(xy[:, 0]); nz = np.gradient(xy[:, 1]); nl = np.hypot(nx, nz) + 1e-9
    ox, oz = -nz / nl, nx / nl
    samples = np.stack([raw_height(xy[:, 0] + ox * t, xy[:, 1] + oz * t) for t in (-3, -1.5, 0, 1.5, 3)])
    h = samples.min(axis=0)
    if h[0] < h[-1]: xy, h, s = xy[::-1], h[::-1], (L - s)[::-1]; line = LineString(xy)
    k = np.ones(7) / 7; h = np.convolve(np.pad(h, 3, mode='edge'), k, mode='valid')
    h = np.minimum.accumulate(h)                     # aldrig uppför nedströms
    river_prof.append((LineString(xy), np.linspace(0, LineString(xy).length, len(h)), h))
river_tree = STRtree([p[0] for p in river_prof]) if river_prof else None


def water_level(x, z):
    x = np.atleast_1d(x); z = np.atleast_1d(z)
    pts = shapely.points(x, z)
    idx = river_tree.nearest(pts)
    out = np.empty(len(x))
    for k in np.unique(idx):
        sel = idx == k; line, s, h = river_prof[k]
        out[sel] = np.interp(shapely.line_locate_point(line, pts[sel]), s, h)
    return out


# ---------- ytor (plan) ----------
park = json.loads((DATA.parent/'reference/kvarnbyparken/park.json').read_text())
park_play = dict(id='kvarnbyparken', kind='playground', polygon_xz=park['play_area_xz'])
surfaces = []
for s in [park_play] + city['surfaces']:
    poly = Polygon(s['polygon_xz']).buffer(0)
    if poly.is_empty or not poly.intersects(work): continue
    q = np.array(poly.exterior.coords)
    inner = shapely.get_coordinates(shapely.points(q))
    ys = raw_height(q[:, 0], q[:, 1])
    a, b, c = np.linalg.lstsq(np.column_stack([q[:, 0], q[:, 1], np.ones(len(q))]), ys, rcond=None)[0]
    lim = 0.015 if s['kind'] == 'pitch' or s['id'] in [park_play['id'], *park['parking_ids']] else 0.06
    sl = math.hypot(a, b)
    if sl > lim:
        a, b = a * lim / sl, b * lim / sl
        c = float(np.median(ys - a * q[:, 0] - b * q[:, 1]))
    surfaces.append((s, poly, (a, b, c)))
park_surface = next(row for row in surfaces if row[0]['id'] == park_play['id'])
surf_tree = STRtree([p.buffer(1e-6) for _, p, _ in surfaces]) if surfaces else None

# ---------- polygoner för gator ----------
buildings = unary_union([Polygon(b.get('build_footprint_xz', b['footprint_xz'])).buffer(0) for b in city['buildings']])
drive_lines = [(r, line) for r, line, _, _ in profiles if r['kind'] in DRIVE]
asphalt = unary_union([corridor(r) for r, line in drive_lines])
def has_sidewalk(r):
    tag = r.get('sidewalk', '')
    if tag in ('no', 'none', 'separate'): return False
    if tag in ('both', 'left', 'right', 'yes'): return True
    return r['kind'] in ('primary', 'secondary', 'tertiary', 'tertiary_link')   # villagator utan tagg: ingen trottoar
side = unary_union([corridor(r, extra=1.6) for r, line in drive_lines if has_sidewalk(r)])
footw = unary_union([line.buffer(r['width_m'] / 2, cap_style=1, join_style=1) for r, line, _, _ in profiles if r['kind'] in FOOT])
trail = unary_union([line.buffer(r['width_m'] / 2, cap_style=1, join_style=1) for r, line, _, _ in profiles if r['kind'] in TRAIL])
surf_union = unary_union([p for _, p, _ in surfaces]) if surfaces else Polygon()
parking_u = unary_union([p for s, p, _ in surfaces if s['kind'] == 'parking']) if surfaces else Polygon()
square_u = unary_union([p for s, p, _ in surfaces if s['kind'] == 'square']) if surfaces else Polygon()
other_u = unary_union([p for s, p, _ in surfaces if s['kind'] in ('pitch', 'playground')]) if surfaces else Polygon()
bridge_clear = unary_union([LineString(r['line_xz']).buffer(r['width_m'] / 2 + 0.3, cap_style=2) for r, _ in bridge_roads]) if bridge_roads else Polygon()
entrance_reference=json.loads((DATA.parent/'reference/gotafors/entrance.json').read_text())
entrance_house=next(b for b in city['buildings']if b['id']==entrance_reference['building'])
entrance_foot=entrance_house['build_footprint_xz'];entrance_index=entrance_house['street_edge']
entrance_a=np.array(entrance_foot[entrance_index]);entrance_b=np.array(entrance_foot[(entrance_index+1)%len(entrance_foot)])
entrance_u=(entrance_b-entrance_a)/np.linalg.norm(entrance_b-entrance_a);entrance_n=np.array([-entrance_u[1],entrance_u[0]])
entrance_spec=entrance_reference['estimates']
entrance_coverage=Polygon([entrance_a+entrance_u*s+entrance_n*d for s,d in [(-entrance_spec['entry_length_m'],.06),(entrance_spec['to_s_m'],.06),(entrance_spec['to_s_m'],entrance_spec['depth_m']),(-entrance_spec['entry_length_m'],entrance_spec['depth_m'])]])
cut = buildings.buffer(0.05).union(channel.buffer(0.05)).union(bridge_clear).union(entrance_coverage)
asphalt = asphalt.union(parking_u).difference(square_u).difference(other_u).difference(cut).intersection(work)
centre = Point(0, 0).buffer(140)                       # gatsten kring Gamla torget, annars asfalterad gångbana
paving_all = side.union(footw).union(square_u).difference(asphalt).difference(other_u).difference(cut).intersection(work)
# Use mapped footway materials before the historic-centre fallback. The
# reviewed square and authored entrances retain their own surface ownership.
def footway_material(material):
    return unary_union([line.buffer(r['width_m']/2, cap_style=1, join_style=1)
                        for r, line, _, _ in profiles
                        if r['kind'] in FOOT and r['surface'] == material])

stone_area = centre.difference(footway_material('asphalt')).union(square_u.buffer(2))
paving = paving_all.intersection(stone_area.union(footway_material('sett')))
walkway = paving_all.difference(paving)
trail = trail.difference(asphalt).difference(paving_all).difference(other_u).difference(cut).intersection(work)
pitch_u = unary_union([p for s, p, _ in surfaces if s['kind'] == 'pitch']).difference(cut).intersection(work) if surfaces else Polygon()
play_u = unary_union([p for s, p, _ in surfaces if s['kind'] == 'playground']).difference(cut).intersection(work) if surfaces else Polygon()
edge_bands=[]
gravel_edge_bands=[]
for r,line in drive_lines:
    if not r.get('width_profile_m'):continue
    span=r['width_profile_m']
    extent=substring(line,span[1][0],span[-2][0]).buffer(r['width_m']/2+1)
    is_gravel = r.get('reviewed_edge') == 'gravel'
    bands = gravel_edge_bands if is_gravel else edge_bands
    bands.append(corridor(r,extra=.65 if is_gravel else .28).difference(corridor(r)).intersection(extent))
street_edges=unary_union(edge_bands).difference(cut).difference(paving_all).difference(other_u).intersection(work)
street_gravel_edges=unary_union(gravel_edge_bands).difference(cut).difference(paving_all).difference(other_u).difference(asphalt).intersection(work)
urban = unary_union([asphalt, paving_all, pitch_u, play_u, street_edges, street_gravel_edges, entrance_coverage])
# Restore the observed Torget ground description lost in the first large-world pass.
# Existing asphalt, bridges, buildings, water and other authored OSM surfaces win.
original_urban = urban
authored = AuthoredGround(city.get('authored_ground'), cut.union(asphalt).union(other_u), original_urban, work, asphalt)
paving_all = paving_all.union(authored.paving).difference(authored.soil)
paving = paving.union(authored.paving).difference(authored.soil)
walkway = walkway.difference(authored.coverage)
trail = trail.difference(authored.coverage)
urban = unary_union([asphalt, paving_all, pitch_u, play_u, authored.soil, street_edges, street_gravel_edges, entrance_coverage])
log(f'handgranskat torg: {authored.paving.area:.0f} m² sten + {authored.soil.area:.0f} m² planteringsöar (uppskattade konturer)')
log(f'ytor: asfalt {asphalt.area:.0f} m², gatsten {paving.area:.0f} m², gångbana {walkway.area:.0f} m², stig {trail.area:.0f} m², å {channel.area:.0f} m²')

# ---------- höjd för en byggd yta i punkter ----------
road_lines = [line for _, line, _, _ in profiles]
road_tree = STRtree(road_lines)


def base_surface_height(x, z):
    """Höjd (rå m ö.h.) för gator/ytor i punkterna: plan om i en yta, annars närmaste gatuprofil."""
    x = np.atleast_1d(np.asarray(x, float)); z = np.atleast_1d(np.asarray(z, float))
    pts = shapely.points(x, z)
    out = np.full(len(x), np.nan)
    if surfaces:
        pi, si = surf_tree.query(pts, predicate='covered_by')
        for k in np.unique(si):
            sel = pi[si == k]; a, b, c = surfaces[k][2]
            out[sel] = a * x[sel] + b * z[sel] + c
    rest = np.isnan(out)
    if rest.any():
        idx = road_tree.nearest(pts[rest]); ri = np.nonzero(rest)[0]
        for k in np.unique(idx):
            sel = ri[idx == k]; _, line, s, h = profiles[k]
            out[sel] = np.interp(shapely.line_locate_point(line, pts[sel]), s, h)
    return out


def triangulate(geom, height_fn, lift, step=2.):
    """Polygoner → höjdsatta trianglar. Små trädgårdsformer kräver tätare celler."""
    out = {}
    for poly in polys_of(geom):
        minx, minz, maxx, maxz = poly.bounds
        gx = np.arange(math.floor(minx / step) * step, maxx, step); gz = np.arange(math.floor(minz / step) * step, maxz, step)
        if len(gx) == 0 or len(gz) == 0: continue
        GX, GZ = np.meshgrid(gx, gz)
        cells = shapely.box(GX.ravel(), GZ.ravel(), GX.ravel() + step, GZ.ravel() + step)
        hit = shapely.intersects(cells, poly)
        pieces = shapely.intersection(cells[hit], poly)
        for piece in pieces:
            for pp in polys_of(piece):
                if pp.area < 1e-4: continue
                rings = [np.array(pp.exterior.coords)[:-1]] + [np.array(r.coords)[:-1] for r in pp.interiors]
                verts = np.vstack(rings)
                ends = np.cumsum([len(r) for r in rings]).astype(np.uint32)
                tri = earcut.triangulate_float64(verts, ends).reshape(-1, 3)
                if len(tri) == 0: continue
                y = height_fn(verts[:, 0], verts[:, 1]) + lift - Y_OFFSET
                cx, cz = verts[:, 0].mean(), verts[:, 1].mean()
                key = '%d_%d' % (math.floor(cx / TILE), math.floor(cz / TILE))
                bucket = out.setdefault(key, [])
                for a, b, c in tri:
                    bucket.append([[round(float(verts[i, 0]), 3), round(float(y[i]), 3), round(float(verts[i, 1]), 3)] for i in (a, b, c)])
    return out



# Tie new paving to the actual triangulated road surface. Nearest-profile height
# can switch to an uphill footpath even at a street edge, creating a false hump.
connection_reference = SurfaceReference(triangulate(original_urban, base_surface_height, 0.),
                                     base_surface_height, Y_OFFSET, 0.,
                                     authored.coverage.bounds if not authored.coverage.is_empty else None)
authored.fit(base_surface_height, connection_reference.height)


def surface_height(x, z):
    x = np.atleast_1d(np.asarray(x, float)); z = np.atleast_1d(np.asarray(z, float))
    return authored.height(x, z, base_surface_height(x, z))


# M29 joins sample the actual existing FINISHED floor, including each old lift.
# Keep this local study out of urban conformation: its garden margins already
# feather to DTM. Existing streets, bridges and their collision triangles win.
existing_floor = {}
reference_bounds = box(-10, 64, 134, 144)  # grid-aligned; covers M29 and the whole Stalleliden chain
for kind, geom, fn, lift in [('asphalt', asphalt, base_surface_height, .03),
                              ('paving', paving, surface_height, .13),
                              ('walkway', walkway, surface_height, .12),
                              ('trail', trail, raw_height, .05)]:
    for tile, triangles in triangulate(geom.intersection(reference_bounds), fn, lift).items():
        existing_floor[kind + tile] = triangles
roten_reference = SurfaceReference(existing_floor, lambda x,z: raw_height(x,z)+.05,
                                   Y_OFFSET, 0., (-8, 66, 132, 142))
roten = RotenGround(city, cut.union(urban).union(trail), work, raw_height,
                   roten_reference.height, Y_OFFSET)
forest_urban = urban
# Reviewed north-bank route: old OSM surface=asphalt was rendered as generic dirt.
# Sample existing FINISHED triangles before cutting any old path owner.
north_bounds = box(-35,-32,72,35)
north_floors = {}
for kind, geom, fn, lift in [('asphalt',asphalt,base_surface_height,.03),
                           ('paving',paving,surface_height,.13),
                           ('walkway',walkway,surface_height,.12),
                           ('trail',trail,raw_height,.05)]:
    for tile, triangles in triangulate(geom.intersection(north_bounds),fn,lift).items():
        north_floors[kind+tile] = triangles
north_road_reference = SurfaceReference(triangulate(asphalt.intersection(north_bounds),base_surface_height,.03),
                                      lambda x,z:base_surface_height(x,z)+.03,Y_OFFSET,0.,north_bounds.bounds)
north_paving_reference = SurfaceReference(triangulate(paving.intersection(north_bounds),surface_height,.13),
                                        lambda x,z:surface_height(x,z)+.13,Y_OFFSET,0.,north_bounds.bounds)
north_end_reference = SurfaceReference(north_floors,lambda x,z:raw_height(x,z)+.05,Y_OFFSET,0.,north_bounds.bounds)
north_spec = json.loads((DATA.parent/'reference/nordbanken/ground.json').read_text())
north_bank = NorthBankGround(city,cut.union(asphalt).union(other_u).union(paving_all),work,
                            raw_height,Y_OFFSET,north_road_reference.height,north_end_reference.height,north_spec,
                            sidewalk_geom=paving.intersection(north_bounds),sidewalk_height=north_paving_reference.height)
trail = trail.difference(north_bank.coverage)
# Preserve old sidewalks at joins; new infill and corridor have their own lift0.
urban = urban.union(north_bank.coverage)
stalliden_domain = StallidenGround.original_domain(city)
stalliden = StallidenGround(city, cut.union(urban.difference(stalliden_domain)).union(trail.difference(stalliden_domain)),
                            work, raw_height, roten_reference.height, Y_OFFSET)
# Existing street/path owners remain untouched. Only the explicitly authored
# corridor is removed from the old bands; every new surface uses finished lift0.
paving = paving.difference(stalliden.replacement_domain)
paving_all = paving_all.difference(stalliden.replacement_domain)
walkway = walkway.difference(stalliden.replacement_domain)
trail = trail.difference(stalliden.replacement_domain)
urban = urban.difference(stalliden.replacement_domain)
m25spec = city['reviewed_houses']['stalleliden_m25']
m25 = M25Ground(city, stalliden, cut.union(urban).union(trail), work, raw_height, Y_OFFSET,
                dict(floor_raw_m=m25spec['override']['base_height_raw_m'], door_ab=[m25spec['door']['a'],m25spec['door']['b']]))
stalliden_garden = StallidenGarden(city, stalliden, cut.union(urban).union(trail).union(stalliden.coverage).union(m25.domain), raw_height, Y_OFFSET)


def distance_to(geom, x, z):
    return shapely.distance(geom, shapely.points(x, z))


# ---------- terräng ----------
house_pads = json.loads((DATA.parent/'reference/gorjelyck/house-ground.json').read_text())
house_delta = None

def terrain_grid(bounds, step, conform):
    global house_delta
    x0, z0, x1, z1 = bounds
    xs = np.arange(math.floor(x0 / step) * step, x1 + step, step)
    zs = np.arange(math.floor(z0 / step) * step, z1 + step, step)
    X, Z = np.meshgrid(xs, zs)
    H = raw_height(X.ravel(), Z.ravel())
    if conform:
        xf, zf = X.ravel(), Z.ravel()
        # gator/ytor: terrängen under ytan, 2,5 m utblandning
        d = distance_to(urban, xf, zf)
        near = d < 2.5
        if near.any():
            sh = surface_height(xf[near], zf[near])
            t = np.clip(1 - d[near] / 2.5, 0, 1)
            inside = d[near] <= 0
            target = np.where(inside, sh - 0.12, sh)
            H[near] = H[near] * (1 - t) + target * t
        # ån: botten under vattenytan, 1,5 m släntkant
        dc = distance_to(channel, xf, zf)
        inch = dc < 1.5
        if inch.any() and river_prof:
            wl = water_level(xf[inch], zf[inch])
            bed = wl - 0.7
            t = np.clip(1 - dc[inch] / 1.5, 0, 1)
            H[inch] = np.where(dc[inch] <= 0, np.minimum(H[inch], bed), H[inch] * (1 - t) + np.minimum(H[inch], wl + 0.25) * t)
        # Tie the playground's edge to its own surveyed ground plane. On the
        # uphill side leave the actual street surface and its grading intact.
        _, play_poly, (pa,pb,pc) = park_surface
        play_distance = distance_to(play_poly, xf, zf)
        near_play = (play_distance < 1.5) & (distance_to(asphalt,xf,zf) > .15)
        play_mix = np.clip(1-play_distance[near_play]/1.5, 0., 1.)
        H[near_play] += (pa*xf[near_play]+pb*zf[near_play]+pc-.10-H[near_play])*play_mix
        # Short level apron at the museum plinth, feathered into the lower lawn.
        house = next(b for b in city['buildings'] if b['id'] == park['house'])
        footprint = Polygon(house['build_footprint_xz'])
        distance = distance_to(footprint, xf, zf)
        apron = (distance < 3.5) & (shapely.distance(shapely.points(xf, zf), urban) > .6)
        blend = np.clip((3.5-distance[apron])/2., 0., 1.)
        H[apron] += (house['base_height_raw_m']-.12-H[apron])*blend
        house_delta = grade_house_ground(xf, zf, H, city['buildings'], house_pads,
                                        urban.union(walkway).union(trail)).reshape(X.shape)
    xf, zf = X.ravel(), Z.ravel()
    cls = land_class(xf, zf)
    # Physical slope before any street/river grading: appearance cannot alter
    # the surface, collisions, road exemptions or the navigation graph.
    dx = (raw_height(xf + 1., zf) - raw_height(xf - 1., zf)) / 2.
    dz = (raw_height(xf, zf + 1.) - raw_height(xf, zf - 1.)) / 2.
    rock = exposure(xf, zf, np.hypot(dx, dz), cls)
    if conform:
        g = cls.reshape(X.shape[0], X.shape[1], 4)
        k = np.array([1, 4, 6, 4, 1], float); k /= k.sum()
        for axis in (0, 1):
            g = np.apply_along_axis(lambda v: np.convolve(np.pad(v, 2, mode='edge'), k, mode='valid'), axis, g)
        cls = g.reshape(-1, 4)
    return dict(x0=float(xs[0]), z0=float(zs[0]), step=step, nx=len(xs), nz=len(zs),
                heights=[round(float(v) - Y_OFFSET, 3) for v in H],
                land=[[round(float(a), 2) for a in c] for c in cls],
                rock_exposure=[round(float(a), 3) for a in rock])


tb = work.bounds
fine = terrain_grid(tb, 2.0, True)
log(f'terräng zon: {fine["nx"]}×{fine["nz"]} punkter à 2 m')
coarse = terrain_grid(BACKDROP, 8.0, False)
log(f'terräng kuliss: {coarse["nx"]}×{coarse["nz"]} punkter à 8 m')

# ---------- trianglar för byggda ytor, per 100 m-ruta ----------

def plane_height(x, z):
    return surface_height(x, z)


# Grading boundaries must be explicit mesh edges. A unified polygon otherwise
# lets a triangle carry an old uphill-profile vertex across the new paving.
paving_mesh = triangulate(paving.difference(authored.coverage), surface_height, .13)
for tile, triangles in triangulate(authored.paving, surface_height, .13).items():
    paving_mesh.setdefault(tile, []).extend(triangles)

street_setts = unary_union([corridor(r) for r, line in drive_lines
                            if r.get('reviewed_surface', r['surface']) == 'sett']).intersection(asphalt)
meshes = {
    'street_setts': triangulate(street_setts, base_surface_height, .03),
    'street_edges': triangulate(street_edges, base_surface_height, .03),
    'street_gravel_edges': triangulate(street_gravel_edges, base_surface_height, .03),
    'asphalt': triangulate(asphalt.difference(street_setts), base_surface_height, 0.03),
    'paving': paving_mesh,
    'walkway': triangulate(walkway, surface_height, 0.12),
    'trail': triangulate(trail, lambda x, z: raw_height(x, z), 0.05),
    'pitch': triangulate(pitch_u, surface_height, 0.05),
    'playground': triangulate(play_u, surface_height, 0.05),
    'soil': triangulate(authored.soil, surface_height, 0.08),
}
roten_mesh_kinds, roten_collision_only = {}, []
for surface in roten.surfaces:
    key = 'm29_' + surface['id']
    meshes[key] = triangulate(surface['geom'], surface['height_fn'], 0., step=.4)
    roten_mesh_kinds[key] = surface['kind']
    if surface['collision_only']: roten_collision_only.append(key)
stalliden_mesh_kinds, stalliden_collision_only = {}, []
for surface in stalliden.surfaces:
    key = 'stalliden_' + surface['id']
    meshes[key] = triangulate(surface['geom'], surface['height_fn'], 0., step=.3)
    stalliden_mesh_kinds[key] = surface['kind']
    if surface['collision_only']: stalliden_collision_only.append(key)
stalliden_garden_mesh_kinds = {}
for surface in stalliden_garden.surfaces:
    key = 'stalliden_garden_' + surface['id']
    meshes[key] = triangulate(surface['geom'], surface['height_fn'], 0., step=.3)
    stalliden_garden_mesh_kinds[key] = surface['kind']
m25_mesh_kinds = {}
for surface in m25.surfaces:
    key = 'm25_' + surface['id']
    meshes[key] = triangulate(surface['geom'], surface['height_fn'], 0., step=.20)
    m25_mesh_kinds[key] = surface['kind']
north_bank_mesh_kinds = {}
north_bank_collision_only = []
for surface in north_bank.surfaces:
    key = 'northbank_' + surface['id']
    meshes[key] = triangulate(surface['geom'],surface['height_fn'],0.,step=.35)
    north_bank_mesh_kinds[key] = surface['kind']
    if surface['collision_only']:north_bank_collision_only.append(key)
if river_prof:
    meshes['water'] = triangulate(channel, lambda x, z: water_level(x, z), 0.0)
log('trianglar: ' + ', '.join(f'{k} {sum(len(v) for v in m.values())}' for k, m in meshes.items()))

# Exact terrain cuts under the new surfaces prevent 2 m grass triangles crossing
# a pavement edge. Replacement triangles keep the original cell interpolation.
terrain_overrides = {}
ground_cut = authored.coverage.union(roten.coverage).union(stalliden.coverage).union(stalliden_garden.coverage).union(m25.coverage).union(north_bank.coverage)
roten_margin = roten.coverage.buffer(.8)
stalliden_margin = stalliden.coverage.union(stalliden_garden.coverage).union(m25.coverage).buffer(.8)
north_margin = north_bank.coverage.buffer(.8)
affected_ground = authored.coverage.union(roten_margin).union(stalliden_margin).union(north_margin)
roten_fixed_ground = urban.union(trail).buffer(.015)
if not ground_cut.is_empty:
    H = np.asarray(fine['heights']).reshape(fine['nz'], fine['nx'])
    minx, minz, maxx, maxz = affected_ground.bounds
    for k in range(max(0, int((minz - fine['z0']) // 2)), min(fine['nz'] - 1, int((maxz - fine['z0']) // 2) + 1)):
        for i in range(max(0, int((minx - fine['x0']) // 2)), min(fine['nx'] - 1, int((maxx - fine['x0']) // 2) + 1)):
            xa, za = fine['x0'] + i * 2, fine['z0'] + k * 2
            cell = box(xa, za, xa + 2, za + 2)
            if not cell.intersects(affected_ground): continue
            def cell_height(x, z):
                tx, tz = (x - xa) / 2, (z - za) / 2
                old = (H[k, i] * (1-tx) + H[k, i+1] * tx) * (1-tz) + (H[k+1, i] * (1-tx) + H[k+1, i+1] * tx) * tz + Y_OFFSET
                pts = shapely.points(x,z)
                for patch in (roten, stalliden, stalliden_garden, m25, north_bank):
                    if patch.coverage.is_empty: continue
                    distance = shapely.distance(pts,patch.coverage)
                    near = (distance<.8) & ~shapely.covers(roten_fixed_ground,pts)
                    if near.any():
                        q = shapely.get_point(shapely.shortest_line(pts[near],patch.coverage),-1)
                        qx,qz = shapely.get_x(q),shapely.get_y(q)
                        target = patch.height(qx,qz,raw_height(qx,qz))
                        w = np.clip(1-distance[near]/.8,0,1); w=w*w*(3-2*w)
                        old[near] += (target-old[near])*w
                return old
            replacement = triangulate(cell.difference(ground_cut), cell_height, 0., step=.3 if cell.intersects(stalliden_margin) else .35 if cell.intersects(north_margin) else .4 if cell.intersects(roten_margin) else 2.)
            terrain_overrides[str(k * (fine['nx'] - 1) + i)] = [tri for bucket in replacement.values() for tri in bucket]

# Close the regraded garden volume against the old ground. These are technical
# rock/soil edge fills, not extra visually surveyed retaining walls.
roten_supports = []
H = np.asarray(fine['heights']).reshape(fine['nz'], fine['nx'])
for poly in polys_of(roten.coverage):
    for ring in [poly.exterior] + list(poly.interiors):
        q = np.asarray(ring.segmentize(.4).coords)
        fx, fz = (q[:,0]-fine['x0'])/2, (q[:,1]-fine['z0'])/2
        i, k = fx.astype(int), fz.astype(int); tx, tz = fx-i, fz-k
        old = (H[k,i]*(1-tx)+H[k,i+1]*tx)*(1-tz)+(H[k+1,i]*(1-tx)+H[k+1,i+1]*tx)*tz
        new = roten.height(q[:,0],q[:,1],raw_height(q[:,0],q[:,1]))-Y_OFFSET
        top = new
        bottom = np.minimum(new,old)-.25
        for j in range(len(q)-1):
            roten_supports.append([*q[j],top[j],bottom[j],*q[j+1],top[j+1],bottom[j+1]])

# Fill outer edges down into the terrain. These are foundations, not invented
# garden retaining walls; no internal kerbs are made at shared paving borders.
supports, planter_kerbs = [], []
for poly in polys_of(authored.coverage):
    for ring in [poly.exterior] + list(poly.interiors):
        q = np.asarray(ring.segmentize(1.).coords)
        tops = surface_height(q[:, 0], q[:, 1]) + .13 - Y_OFFSET
        bottoms = np.minimum(raw_height(q[:, 0], q[:, 1]) - Y_OFFSET - .35, tops - .35)
        for j in range(len(q) - 1):
            supports.append([*q[j], tops[j], bottoms[j], *q[j+1], tops[j+1], bottoms[j+1]])
for poly in polys_of(authored.soil):
    for ring in [poly.exterior] + list(poly.interiors):
        q = np.asarray(ring.segmentize(.5).coords)
        ys = surface_height(q[:, 0], q[:, 1]) - Y_OFFSET
        for j in range(len(q) - 1):
            planter_kerbs.append([q[j, 0], ys[j], q[j, 1], q[j+1, 0], ys[j+1], q[j+1, 1]])
authored_trees, shrubs = authored.planting(surface_height, Y_OFFSET)
garden_trees, garden_shrubs = roten.planting(
    lambda x,z: roten.height(x,z,raw_height(x,z)), Y_OFFSET)
authored_trees.extend(garden_trees); shrubs.extend(garden_shrubs)
stalliden_trees, stalliden_shrubs = stalliden_garden.planting(stalliden_garden._height, Y_OFFSET)
authored_trees.extend(stalliden_trees); shrubs.extend(stalliden_shrubs)

# ---------- kantsten mellan asfalt och trottoar, fundament runt upphöjda ytor ----------
kerbs = []
pave_b = paving_all.buffer(0.3)
for poly in polys_of(asphalt):
    for ring in [poly.exterior] + list(poly.interiors):
        seg = ring.segmentize(3.0); c = np.array(seg.coords)
        a, b = c[:-1], c[1:]
        L = np.hypot(*(b - a).T)
        mid = (a + b) / 2
        ok = (L > 0.2) & shapely.contains_xy(pave_b, mid[:, 0], mid[:, 1])
        if not ok.any(): continue
        ha = surface_height(a[ok, 0], a[ok, 1]); hb = surface_height(b[ok, 0], b[ok, 1])
        for (p, q, y1, y2) in zip(a[ok], b[ok], ha, hb):
            kerbs.append([round(float(p[0]), 3), round(float(y1 + 0.13 - Y_OFFSET), 3), round(float(p[1]), 3),
                          round(float(q[0]), 3), round(float(y2 + 0.13 - Y_OFFSET), 3), round(float(q[1]), 3)])
log(f'kantsten: {len(kerbs)} bitar')

# ---------- åmurar ----------
river_walls = []
if river_prof:
    for poly in polys_of(channel):
        for ring in [poly.exterior] + list(poly.interiors):
            seg = ring.segmentize(2.5); c = np.array(seg.coords)
            a, b = c[:-1], c[1:]; mid = (a + b) / 2
            inside_zone = shapely.contains_xy(zone.buffer(10), mid[:, 0], mid[:, 1])
            if not inside_zone.any(): continue
            wl = water_level(mid[:, 0], mid[:, 1])
            d = b - a; L = np.hypot(*d.T) + 1e-9; nrm = np.column_stack([-d[:, 1], d[:, 0]]) / L[:, None]
            # utåt = bort från vattnet
            probe = mid + nrm * 1.2
            flip = shapely.contains_xy(channel, probe[:, 0], probe[:, 1])
            nrm[flip] *= -1
            bank = raw_height(mid[:, 0] + nrm[:, 0] * 2.0, mid[:, 1] + nrm[:, 1] * 2.0)
            if len(profiles):
                road_near = distance_to(urban, mid[:, 0] + nrm[:, 0] * 2, mid[:, 1] + nrm[:, 1] * 2) < 1.0
                if road_near.any():
                    bank[road_near] = np.maximum(bank[road_near], surface_height(mid[road_near, 0] + nrm[road_near, 0] * 2, mid[road_near, 1] + nrm[road_near, 1] * 2))
            for k in np.nonzero(inside_zone & (bank - wl > 0.8) & ~shapely.contains_xy(bridge_clear.buffer(1.0), mid[:, 0], mid[:, 1]))[0]:
                river_walls.append(dict(a=[round(float(a[k, 0]), 3), round(float(a[k, 1]), 3)], b=[round(float(b[k, 0]), 3), round(float(b[k, 1]), 3)],
                                        top_y=round(float(bank[k] + 0.12 - Y_OFFSET), 3), bottom_y=round(float(wl[k] - 1.0 - Y_OFFSET), 3),
                                        out=[round(float(nrm[k, 0]), 3), round(float(nrm[k, 1]), 3)]))
log(f'åmurar: {len(river_walls)} segment')

# ---------- broar ----------
bridges = []
for r, line in bridge_roads:
    if not line.intersects(zone.buffer(10)): continue
    c = np.array(line.coords)
    ends = []
    for p in (c[0], c[-1]):
        near = [(pr, ln) for pr, ln in zip(profiles, road_lines) if ln.distance(Point(p)) < 1.0]
        h = None
        if near:
            h = float(surface_height([p[0]], [p[1]])[0])
        if h is None: h = float(raw_height([p[0]], [p[1]])[0])
        ends.append(h)
    L = line.length; n = max(2, int(L / 2) + 1); s = np.linspace(0, L, n)
    xy = shapely.get_coordinates(shapely.line_interpolate_point(line, s))
    deck = ends[0] + (ends[1] - ends[0]) * s / max(L, 1e-6)
    if river_prof and line.intersects(channel):
        wl = water_level(xy[:, 0], xy[:, 1]); inch = shapely.contains_xy(channel, xy[:, 0], xy[:, 1])
        if inch.any(): deck = np.maximum(deck, np.where(inch, wl + 2.0, -1e9))
        k = np.ones(5) / 5; deck = np.convolve(np.pad(deck, 2, mode='edge'), k, mode='valid')
        deck[0], deck[-1] = ends
    ground = raw_height(xy[:, 0], xy[:, 1])
    bridges.append(dict(id=r['id'], name=r['name'], kind=r['kind'], width_m=max(r['width_m'], 2.4 if r['kind'] in FOOT | TRAIL else r['width_m']),
                        points=[[round(float(x), 3), round(float(y - Y_OFFSET), 3), round(float(z), 3)] for (x, z), y in zip(xy, deck)],
                        ground_y=[round(float(g - Y_OFFSET), 3) for g in ground]))
log(f'broar i zonen: {len(bridges)}')

# ---------- markhöjd för möbler/lyktor (enkel tabell ur gatuprofilerna) ----------
lamps = []
for r, line, s, h in profiles:
    if r['kind'] not in SIDEWALK or not line.intersects(zone): continue
    for d in np.arange(12, line.length - 6, 32.0):
        p = line.interpolate(d); q = line.interpolate(min(line.length, d + 0.5))
        dx, dz = q.x - p.x, q.y - p.y; ln = math.hypot(dx, dz) or 1
        ox, oz = -dz / ln, dx / ln
        side_ = 1 if int(d / 32) % 2 == 0 else -1
        x = p.x + ox * side_ * (r['width_m'] / 2 + 0.9); z = p.y + oz * side_ * (r['width_m'] / 2 + 0.9)
        if not zone.contains(Point(x, z)) or buildings.buffer(0.6).contains(Point(x, z)) or channel.buffer(0.5).contains(Point(x, z)): continue
        y = float(surface_height([x], [z])[0]) + 0.13
        y = float(north_bank.height([x],[z],[y])[0])
        lamps.append([round(x, 3), round(y - Y_OFFSET, 3), round(z, 3), round(-ox * side_, 3), round(-oz * side_, 3)])
log(f'gatlyktor: {len(lamps)}')

# ---------- trappor ----------
stairs = []
for r, line, s_, h_ in profiles:
    if r['id'] in (StallidenGround.MAIN, StallidenGround.LOWER): continue
    if r['kind'] != 'steps' or not line.intersects(zone.buffer(5)): continue
    L = line.length; n = max(2, int(L / 0.35) + 1); ss = np.linspace(0, L, n)
    xy = shapely.get_coordinates(shapely.line_interpolate_point(line, ss))
    hh = np.interp(ss, s_, h_)
    stairs.append(dict(id=r['id'], width_m=max(1.6, r['width_m']), points=[[round(float(x), 3), round(float(y - Y_OFFSET), 3), round(float(z), 3)] for (x, z), y in zip(xy, hh)]))
log(f'trappor: {len(stairs)} st, {sum(len(t["points"]) for t in stairs)} provpunkter')

# ---------- träd: skogsytor ur klasskartan + OSM-skog, jittrat rutnät ----------
rng = np.random.default_rng(29)
gx = np.arange(ZONE[0] - 20, ZONE[2] + 20, 8.5); gz = np.arange(ZONE[1] - 20, ZONE[3] + 20, 8.5)
GX, GZ = np.meshgrid(gx, gz)
TX = GX.ravel() + rng.uniform(-3.5, 3.5, GX.size); TZ = GZ.ravel() + rng.uniform(-3.5, 3.5, GX.size)
forest_w = land_class(TX, TZ)[:, 2]
osm_forest = unary_union([Polygon(f['polygon_xz']).buffer(0) for f in city['forests'] if len(f['polygon_xz']) >= 3])
in_osm = shapely.contains_xy(osm_forest, TX, TZ) if not osm_forest.is_empty else np.zeros(len(TX), bool)
keep = (forest_w > 0.55) | (in_osm & (forest_w > 0.3))
blocked = unary_union([forest_urban, stalliden.coverage, channel, buildings.buffer(2.0), bridge_clear]).buffer(2.5)
keep &= ~shapely.contains_xy(blocked, TX, TZ)
idx = np.nonzero(keep)[0]
if len(idx) > 1800: idx = rng.choice(idx, 1800, replace=False)
TY = raw_height(TX[idx], TZ[idx]) - Y_OFFSET
trees = [[round(float(x), 2), round(float(y), 2), round(float(z), 2), round(float(rng.uniform(1.05, 1.85)), 2), int(rng.integers(0, 3)), round(float(rng.uniform(0, 6.283)), 2)]
         for x, y, z in zip(TX[idx], TY, TZ[idx])]
# One identifiable canopy beside the open park lawn; remove procedural doubles.
px, pz = park['tree_xz']
trees = [t for t in trees if math.hypot(t[0]-px,t[2]-pz) > 5.5
         and not Polygon(park['play_area_xz']).buffer(1).contains(Point(t[0],t[2]))]
trees.append([px, round(float(raw_height(px,pz))-Y_OFFSET,3), pz, 1.35, 1, 1.8])
log(f'träd: {len(trees)}')

# ---------- vägnät för soldaterna (Fas B) + speldata ----------
from common import HERE, V1_ORIGIN
GA = OUTPUT if options.stage_dir else HERE / 'godot/assets'; GA.mkdir(parents=True, exist_ok=True)
nkey = {}; nodes_xyz = []; edges = set()
inner = zone.buffer(-4)


def node_at(x, z, y):
    k = (round(x * 20), round(z * 20))
    if k not in nkey:
        nkey[k] = len(nodes_xyz); nodes_xyz.append([round(float(x), 2), round(float(y), 2), round(float(z), 2)])
    return nkey[k]


def deck_height(br, x, z):
    P = np.array(br['points']); d = np.hypot(P[:, 0] - x, P[:, 2] - z); return float(P[int(np.argmin(d)), 1]) + Y_OFFSET


bridge_by_id = {b['id']: b for b in bridges}
for r in city['roads']:
    if r['tunnel'] or r['kind'] in ('motorway', 'motorway_link', 'trunk', 'trunk_link'): continue
    line = LineString(r['line_xz'])
    if not line.intersects(inner): continue
    c = r['line_xz']; xs_l, zs_l = [c[0][0]], [c[0][1]]
    for (xa, za), (xb, zb) in zip(c, c[1:]):          # originalnoderna behålls (anslutningar mitt på)
        k = max(1, int(math.ceil(math.hypot(xb - xa, zb - za) / 10.0)))
        for i in range(1, k + 1):
            xs_l.append(xa + (xb - xa) * i / k); zs_l.append(za + (zb - za) * i / k)
    xs = np.array(xs_l); zs = np.array(zs_l)
    if r['id'] == StallidenGround.STREET and stalliden.active:
        p = stalliden.connector_end
        coords = list(zip(xs,zs)) + [(p[0],p[1])]
        coords.sort(key=lambda q: line.project(Point(q)))
        xs,zs = np.asarray(coords).T
    if r['id'] == north_bank.profile_id and north_bank.active:
        coords = list(zip(xs,zs)) + [tuple(q) for q in shapely.get_coordinates(north_bank.path_line.segmentize(.5))]
        coords.sort(key=lambda q: line.project(Point(q)))
        xs,zs = np.asarray(coords).T
    if r['id'] == StallidenGround.MAIN and m25.active:
        coords = list(zip(xs,zs)) + [tuple(m25.anchor)]
        coords.sort(key=lambda q: line.project(Point(q)))
        xs,zs = np.asarray(coords).T
    if r['id'] in stalliden.profile_overrides:
        ys = stalliden.road_height(r['id'],xs,zs)
    elif r['bridge'] and r['id'] in bridge_by_id:
        ys = np.array([deck_height(bridge_by_id[r['id']], x, z) for x, z in zip(xs, zs)])
    elif r['kind'] in ('steps', 'path', 'track') or not len(profiles):
        ys = raw_height(xs, zs)
    else:
        ys = surface_height(xs, zs)
    if r['id'] == north_bank.profile_id:
        ys = north_bank.profile_height(xs,zs,ys)
    ids = []
    for x, z, y in zip(xs, zs, ys):
        ids.append(node_at(x, z, y - Y_OFFSET + 0.1) if inner.contains(Point(x, z)) else None)
    for a, b in zip(ids, ids[1:]):
        if a is not None and b is not None and a != b: edges.add((min(a, b), max(a, b)))
if stalliden.active:
    link = LineString([stalliden._bottom, stalliden.connector_end])
    q = shapely.get_coordinates(link.segmentize(.5))
    h = stalliden.height(q[:,0],q[:,1],roten_reference.height(q[:,0],q[:,1]))
    ids = [node_at(x,z,y-Y_OFFSET+.1) for (x,z),y in zip(q,h)]
    for a,b in zip(ids,ids[1:]):
        if a != b: edges.add((min(a,b),max(a,b)))
if m25.active:
    q = shapely.get_coordinates(m25.path_line.segmentize(.5))
    h = m25.height(q[:,0],q[:,1],stalliden.height(q[:,0],q[:,1],raw_height(q[:,0],q[:,1])))
    ids = [node_at(x,z,y-Y_OFFSET+.1) for (x,z),y in zip(q,h)]
    for a,b in zip(ids,ids[1:]):
        if a != b: edges.add((min(a,b),max(a,b)))
nav = dict(note='Vägnät för soldaternas AI (AStar3D). Noder [x,y,z] lokala meter, y = mark + 0,1.', nodes=nodes_xyz, edges=sorted(edges))
(GA / 'nav.json').write_text(json.dumps(nav, separators=(',', ':')))
log(f'vägnät: {len(nodes_xyz)} noder, {len(edges)} kanter')


def v1(x, z): return (x - V1_ORIGIN[0], z - V1_ORIGIN[1])


def gy(x, z): return float(raw_height([x], [z])[0]) - Y_OFFSET


caps = []
for cid, name, (x, z), r_ in [('A', 'Gamla torget', v1(89.4, -106.6), 16), ('B', 'Roten M', v1(208.1, 9.5), 15), ('C', 'Royens trappor', v1(282.1, -101.2), 15)]:
    caps.append(dict(id=cid, name=name, position=[round(x, 2), round(gy(x, z), 2), round(z, 2)], radius=r_))
entries = []
for x, z in [v1(104.7, -65.1), v1(-100, 350), v1(850, 300), v1(-200, -390)]:
    x = min(max(x, ZONE[0] + 8), ZONE[2] - 8); z = min(max(z, ZONE[1] + 8), ZONE[3] - 8)
    entries.append([round(x, 2), round(gy(x, z), 2), round(z, 2)])
sx, sz = v1(447.2, 53.0)
# Spelspåret äger balans; kartspåret äger koordinater. Samma runtimeformat.
rules = json.loads((HERE / 'config/gameplay.json').read_text())
game = dict(note=rules['note'], caps=caps, base_cap=rules['base_cap'],
            player_spawn=[round(sx, 2), round(gy(sx, sz), 2), round(sz, 2)], enemy_entries=entries)
for key in ('occupation', 'reinforcements', 'allies', 'capture', 'player', 'weapon', 'soldier'):
    game[key] = rules[key]
(GA / 'game.json').write_text(json.dumps(game, ensure_ascii=False, indent=1))
log('game.json: zoner ' + ', '.join(c['id'] + '@' + str(c['position']) for c in caps))

site = dict(park_millstone_xz=park['millstone_xz'], meta=dict(note='Markytor för Fas A, genererade av site.py. y = rå höjd − 18 m.', y_offset_m=Y_OFFSET, tile_m=TILE,
                      zone=list(ZONE), backdrop=list(BACKDROP)),
            road_ground_checks=make_checks(city,base_surface_height,Y_OFFSET), terrain=fine, terrain_backdrop=coarse, meshes=meshes, kerbs=kerbs, river_walls=river_walls, bridges=bridges,
            lamps=lamps, trees=trees, stairs=stairs, surfaces=[dict(id=s['id'], kind=s['kind'], plane_raw=[round(float(v), 6) for v in pl]) for s, _, pl in surfaces],
            authored_ground=authored.metadata(), roten_m29=roten.metadata(),
            roten_supports=roten_supports,
            roten_mesh_kinds=roten_mesh_kinds, roten_collision_only=roten_collision_only,
            stalliden_garden=stalliden_garden.metadata(), stalliden_garden_mesh_kinds=stalliden_garden_mesh_kinds,
            m25=m25.metadata(), m25_mesh_kinds=m25_mesh_kinds,
            north_bank=north_bank.metadata(), north_bank_mesh_kinds=north_bank_mesh_kinds,
            north_bank_collision_only=north_bank_collision_only,
            stalliden=stalliden.metadata(), stalliden_mesh_kinds=stalliden_mesh_kinds, stalliden_collision_only=stalliden_collision_only,
            terrain_overrides=terrain_overrides, authored_supports=supports,
            planter_kerbs=planter_kerbs, authored_trees=authored_trees, shrubs=shrubs)
garden_outlines = json.loads((DATA.parent/'reference/gorjelyck/gardens.json').read_text())
site['garden_levels'] = garden_levels(garden_outlines, fine, city['buildings'], meshes)
site['river_flow_profiles'] = [dict(id='river-profile-'+str(i),
    points_xyz=[[round(float(x),4),round(float(y-Y_OFFSET),4),round(float(z),4)]
                for (x,z),y in zip(shapely.get_coordinates(line),heights)])
    for i,(line,stations,heights) in enumerate(river_prof)]
# Carry local elevation changes into vegetation without changing its authored offsets.
for tree in trees + authored_trees:
    fx = (tree[0]-fine['x0'])/fine['step']
    fz = (tree[2]-fine['z0'])/fine['step']
    i, k = math.floor(fx), math.floor(fz)
    if 0 <= i < fine['nx']-1 and 0 <= k < fine['nz']-1:
        u, v = fx-i, fz-k
        adjustment = ((1-u)*house_delta[k,i]+u*house_delta[k,i+1])*(1-v) + ((1-u)*house_delta[k+1,i]+u*house_delta[k+1,i+1])*v
        if adjustment:
            tree[1] = round(float(tree[1]+adjustment),3)
# Audio follows the same channel elevations and tree positions as the visible world.
audio_reaches = []
for profile in site['river_flow_profiles']:
    points = profile['points_xyz']
    if len(points) >= 2:
        audio_reaches.append(points[:-1:3] + [points[-1]])
audio_sites = dict(reaches=audio_reaches, trees=[t[:3] for t in trees + authored_trees])
(GA / 'nature_audio.json').write_text(json.dumps(audio_sites, separators=(',', ':')))
(OUTPUT / 'site.json').write_text(json.dumps(site, separators=(',', ':')))
log(f'site.json {((OUTPUT / "site.json").stat().st_size / 1e6):.1f} MB → {OUTPUT}')
