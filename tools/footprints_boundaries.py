#!/usr/bin/env python3
"""Build the boundary-line file the Footprints map draws (country, province and city borders).

Inputs (download them yourself, the app does not):
  * Natural Earth 1:50m countries, public domain:
      https://raw.githubusercontent.com/nvkelso/natural-earth-vector/master/geojson/ne_50m_admin_0_countries.geojson
  * Aliyun DataV GeoAtlas, China:
      https://geo.datav.aliyun.com/areas_v3/bound/100000_full.json   (provinces)
      https://geo.datav.aliyun.com/areas_v3/bound/<code>_full.json   (the cities of one province, e.g. 510000)
      https://geo.datav.aliyun.com/areas_v3/bound/<code>.json        (optional: one city, e.g. 341100, for a
                                                                     closer fit of the filled areas; ~370 files)

  * Optional, for filled areas outside China: geoBoundaries district outlines (ADM2), one file per
    country (www.geoboundaries.org; each file names its licence, most are public domain or CC BY):
      https://www.geoboundaries.org/api/current/gbOpen/<ISO3>/ADM2/   (its simplifiedGeometryGeoJSON link)
    For a city-state, the country file (ADM0) instead. Put them in one folder and pass it
    with --districts.

Usage:
  python3 tools/footprints_boundaries.py NE_COUNTRIES.geojson DATAV_FOLDER [OUTPUT] [--districts FOLDER]

OUTPUT defaults to ~/Library/Application Support/MacBook Desktop Widget/boundaries.json:
  {"country": [[lon, lat, lon, lat, ...], ...], "province": [...], "city": [...]}
and areas.json beside it, the filled areas for the map's Areas mode:
  [{"k": "city", "n": name, "p": [[ring, hole, ...], ...]}, ...]
Only borders between two areas are kept (no coastlines: Apple Maps draws those), joined into lines,
simplified (Douglas-Peucker) and rounded to 0.001 degrees. Country borders come from Natural Earth;
China's province and city borders from DataV.
"""
import glob
import json
import os
import sys

CITY_STATES = {"SGP", "MCO", "VAT", "SMR", "LIE", "AND", "MLT", "BHR"}            # filled whole from Natural Earth unless --districts has a finer outline
                                 # (Hong Kong and Macau come whole from DataV)
TOLERANCE = {"country": 0.02, "province": 0.005, "city": 0.004}   # degrees


def simplify(points, tol):
    """Douglas-Peucker on a list of (lon, lat), iterative."""
    if len(points) < 4:
        return points
    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        a, b = stack.pop()
        ax, ay = points[a]
        bx, by = points[b]
        dx, dy = bx - ax, by - ay
        norm = (dx * dx + dy * dy) ** 0.5
        best, idx = 0.0, -1
        for i in range(a + 1, b):
            px, py = points[i]
            d = abs(dy * px - dx * py + bx * ay - by * ax) / norm if norm else ((px - ax) ** 2 + (py - ay) ** 2) ** 0.5
            if d > best:
                best, idx = d, i
        if idx >= 0 and best > tol:
            keep[idx] = True
            stack += [(a, idx), (idx, b)]
    return [p for p, k in zip(points, keep) if k]


def rings(geometry):
    if not geometry:
        return []
    t, c = geometry["type"], geometry["coordinates"]
    if t == "Polygon":
        return c
    if t == "MultiPolygon":
        return [r for poly in c for r in poly]
    return []


def shared_borders(features, tol):
    """Only the borders between two areas: an edge counts when two different areas both have it, so
    coastlines (an edge of one area only) are left out; Apple Maps draws those itself. The shared edges are
    joined into lines, then simplified."""
    owners = {}
    for fid, geometry in features:
        for ring in rings(geometry):
            pts = [(round(p[0], 5), round(p[1], 5)) for p in ring]
            for a, b in zip(pts, pts[1:]):
                if a != b:
                    owners.setdefault((a, b) if a < b else (b, a), set()).add(fid)
    edges = [e for e, who in owners.items() if len(who) >= 2]
    nbrs = {}
    for a, b in edges:
        nbrs.setdefault(a, []).append(b)
        nbrs.setdefault(b, []).append(a)
    used, lines = set(), []

    def walk(start, nxt):
        line = [start, nxt]
        used.add((start, nxt) if start < nxt else (nxt, start))
        prev, cur = start, nxt
        while len(nbrs[cur]) == 2:
            n = nbrs[cur][0] if nbrs[cur][1] == prev else nbrs[cur][1]
            key = (cur, n) if cur < n else (n, cur)
            if key in used:
                break
            used.add(key)
            line.append(n)
            prev, cur = cur, n
        return line

    for node in nbrs:                      # lines between junctions and ends first, then closed loops
        if len(nbrs[node]) != 2:
            for n in nbrs[node]:
                if ((node, n) if node < n else (n, node)) not in used:
                    lines.append(walk(node, n))
    for node in nbrs:
        for n in nbrs[node]:
            if ((node, n) if node < n else (n, node)) not in used:
                lines.append(walk(node, n))
    return [[round(v, 3) for p in simplify(l, tol) for v in p] for l in lines if len(l) >= 2]


def polygons(geometry):
    if not geometry:
        return []
    t, c = geometry["type"], geometry["coordinates"]
    return [c] if t == "Polygon" else c if t == "MultiPolygon" else []


def area(kind, name, geometry, tol):
    """One filled area: its polygons, each a list of rings (outer first, then holes), simplified."""
    polys = []
    for poly in polygons(geometry):
        rings = [[round(v, 4) for p in simplify([tuple(q[:2]) for q in r], tol) for v in p] for r in poly]
        rings = [r for r in rings if len(r) >= 8]                 # 4 points or more
        if rings:
            polys.append(rings)
    return {"k": kind, "n": name, "p": polys} if polys else None


def main():
    args, districts = sys.argv[1:], None
    if "--districts" in args:
        i = args.index("--districts")
        districts = args[i + 1]
        del args[i:i + 2]
    if len(args) < 2:
        sys.exit(__doc__)
    ne, datav = args[0], args[1]
    dest = args[2] if len(args) > 2 else os.path.expanduser(
        "~/Library/Application Support/MacBook Desktop Widget/boundaries.json")

    countries = [(f["properties"].get("ADM0_A3"), f["geometry"]) for f in json.load(open(ne))["features"]]
    provinces = [(f["properties"].get("adcode"), f["geometry"])
                 for f in json.load(open(os.path.join(datav, "100000_full.json")))["features"]
                 if f["properties"].get("level") == "province"]
    cities = []
    for path in sorted(glob.glob(os.path.join(datav, "[1-9]?0000_full.json"))):
        within = [(f["properties"].get("adcode"), f["geometry"]) for f in json.load(open(path))["features"]]
        cities += shared_borders(within, TOLERANCE["city"])      # borders between the cities of one province
    # Filled areas for the map's Areas mode: each city of China (prefecture level; Beijing, Tianjin,
    # Shanghai, Chongqing, Hong Kong, Macau and Taiwan whole).
    def finest(code, geometry):
        """A city's own file (<adcode>.json, about 3x finer) if it was downloaded, else the given outline."""
        own = os.path.join(datav, f"{code}.json")
        if os.path.exists(own):
            return json.load(open(own))["features"][0]["geometry"]
        return geometry

    areas, covered = [], set()
    for path in sorted(glob.glob(os.path.join(datav, "[1-9][1-9]0000_full.json"))):
        covered.add(os.path.basename(path)[:2])
        for f in json.load(open(path))["features"]:
            areas.append(area("city", f["properties"].get("name"), finest(f["properties"].get("adcode"), f["geometry"]), 0))   # full detail: the fill edge sits on Apple's border
    for f in json.load(open(os.path.join(datav, "100000_full.json")))["features"]:
        code = str(f["properties"].get("adcode", ""))
        if f["properties"].get("level") == "province" and code[:2] not in covered:
            areas.append(area("city", f["properties"].get("name"), finest(f["properties"].get("adcode"), f["geometry"]), 0))   # full detail: the fill edge sits on Apple's border
    # Elsewhere: districts from geoBoundaries, and city-states whole.
    for path in sorted(glob.glob(os.path.join(districts, "*.geojson"))) if districts else []:
        for f in json.load(open(path))["features"]:
            areas.append(area("city", f["properties"].get("shapeName"), f["geometry"], 0.001))
    for f in json.load(open(ne))["features"]:
        if f["properties"].get("ADM0_A3") in CITY_STATES and not any(a and a["n"] == f["properties"].get("NAME") for a in areas):
            areas.append(area("city", f["properties"].get("NAME"), f["geometry"], 0))
    areas = [a for a in areas if a]
    adest = os.path.join(os.path.dirname(dest), "areas.json")

    out = {"country": shared_borders(countries, TOLERANCE["country"]),
           "province": shared_borders(provinces, TOLERANCE["province"]),
           "city": cities}

    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "w") as fh:
        json.dump(out, fh, separators=(",", ":"))
    n = {k: (len(v), sum(len(r) // 2 for r in v)) for k, v in out.items()}
    print(f"{dest}: {os.path.getsize(dest) / 1e6:.1f} MB; lines / points: {n}")
    with open(adest, "w") as fh:
        json.dump(areas, fh, separators=(",", ":"), ensure_ascii=False)
    print(f"{adest}: {os.path.getsize(adest) / 1e6:.1f} MB; {len(areas)} areas")


if __name__ == "__main__":
    main()
