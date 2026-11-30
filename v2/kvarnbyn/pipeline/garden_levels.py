"""Decorative lawn terraces. Lawn outlines come from the neighbourhood study;
the divisions between levels are an interpretation of the game's ground model."""
import math

import numpy as np
import shapely
from shapely.geometry import LineString, Polygon
from shapely.ops import split, unary_union
from shapely.geometry.polygon import orient


def polygons(shape):
    return [p for p in shapely.get_parts(shape) if p.geom_type == 'Polygon' and p.area > .04]


def levels(outlines, terrain, buildings, meshes):
    nx, nz, step = terrain['nx'], terrain['nz'], terrain['step']
    heights = np.asarray(terrain['heights']).reshape(nz, nx)
    def ground(x, z):
        fx, fz = (x-terrain['x0'])/step, (z-terrain['z0'])/step
        i, k = math.floor(fx), math.floor(fz)
        u, v = fx-i, fz-k
        return ((1-u)*heights[k,i]+u*heights[k,i+1])*(1-v) + ((1-u)*heights[k+1,i]+u*heights[k+1,i+1])*v

    extent = unary_union([Polygon(r) for r in outlines.values()]).envelope.buffer(2)
    xmin, zmin, xmax, zmax = extent.bounds
    reserved = [Polygon(b.get('build_footprint_xz', b['footprint_xz'])).buffer(.65) for b in buildings]
    for kind in ('asphalt','street_edges','street_gravel_edges','street_setts','walkway','trail','paving'):
        for triangles in meshes.get(kind, {}).values():
            for tri in triangles:
                if any(xmin<x<xmax and zmin<z<zmax for x,y,z in tri):
                    reserved.append(Polygon([(x,z) for x,y,z in tri]).buffer(.45))
    exclusion = unary_union(reserved)
    result = []
    for name, ring in outlines.items():
        for lawn in polygons(Polygon(ring).difference(exclusion)):
            # Cut the lawn across its fall. Each strip gets one level grass surface.
            points = np.array(lawn.exterior.coords[:-1])
            grade = np.linalg.lstsq(np.column_stack((points, np.ones(len(points)))),
                                    [ground(*p) for p in points], rcond=None)[0][:2]
            fall = grade / max(.0001, np.linalg.norm(grade))
            across = np.array([-fall[1],fall[0]])
            low, high = (points@fall).min(), (points@fall).max()
            count = max(1, math.ceil((high-low)*np.linalg.norm(grade)/.43))
            strips = [lawn]
            for along in np.linspace(low, high, count+1)[1:-1]:
                point = fall*along + across*(lawn.centroid.x*across[0]+lawn.centroid.y*across[1])
                line = LineString([point-across*40, point+across*40])
                strips = [part for strip in strips for part in polygons(split(strip,line))]
            for strip in strips:
                if strip.area < .8:
                    continue
                boundary = shapely.segmentize(strip, .8)
                samples = list(boundary.exterior.coords)
                x0,z0,x1,z1 = strip.bounds
                samples += [(x,z) for x in np.arange(x0,x1,1.) for z in np.arange(z0,z1,1.) if shapely.contains_xy(strip,x,z)]
                top = round(max(ground(*p) for p in samples)+.10,3)
                inner = strip.buffer(-.12, join_style='mitre')
                def triangles(shape):
                    return [list(orient(t,sign=-1).exterior.coords)[:3] for poly in polygons(shape)
                            for t in shapely.get_parts(shapely.constrained_delaunay_triangles(poly))]
                sides = [list(orient(boundary,sign=-1).exterior.coords)]
                sides.extend(list(r.coords) for r in orient(boundary,sign=-1).interiors)
                result.append(dict(garden=name, top=top, grass=triangles(inner),
                                   cap=triangles(strip.difference(inner)), sides=sides))
    return result


def grade_house_ground(x, z, heights, buildings, pads, protected):
    """Shape the terrain itself near selected foundations, keeping paths and
    the outer edges of yards tied into the original hillside."""
    original = heights.copy()
    weights = np.zeros_like(heights)
    targets = np.zeros_like(heights)
    influence = np.zeros_like(heights)
    for building in buildings:
        width = pads.get(building['id'])
        if width is None:
            continue
        footprint = Polygon(building.get('build_footprint_xz', building['footprint_xz']))
        bounds = footprint.buffer(width + 4).bounds
        indices = np.flatnonzero((x >= bounds[0]) & (x <= bounds[2]) &
                                 (z >= bounds[1]) & (z <= bounds[3]))
        points = shapely.points(x[indices], z[indices])
        d = shapely.distance(points, footprint)
        t = np.clip((width + 4 - d) / 4, 0, 1)
        strength = t*t*(3-2*t)
        # A shallow fall near the foundation, followed by a blended grass bank.
        level = building['base_height_raw_m'] - .13 - .015*d
        proximity = strength / (1+d)**2
        weights[indices] += proximity
        targets[indices] += proximity*level
        influence[indices] = np.maximum(influence[indices], strength)
    active = weights > 0
    clearance = shapely.distance(shapely.points(x[active], z[active]), protected)
    tie = np.clip((clearance - 1.5)/3, 0, 1)
    change = np.clip(targets[active]/weights[active] - original[active], -1.6, 1.6)
    heights[active] += change * influence[active] * tie*tie*(3-2*tie)
    return heights - original
