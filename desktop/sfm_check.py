"""Checks and repairs a COLMAP reconstruction of a rig capture.

A reconstruction can report "94 % registered, 1.1 px" and still be wrong: rooms
that look alike get folded onto each other. The Insta360 path and the capture
times of the GoPros give that away, so they are compared here before a training
run of many hours starts.
"""
import os
import shutil
import struct
from pathlib import Path

import numpy as np

_OBS = np.dtype([('x', '<f8'), ('y', '<f8'), ('p', '<i8')])
NEAR, HEIGHT, TOO_FAR, JUMP = .8, .5, 9., 1.5  # metres


def _images(data):
    """(id, name, pose, start, observations offset, count) for images.bin."""
    o = 8
    for _ in range(struct.unpack_from('<Q', data)[0]):
        start = o
        h = struct.unpack_from('<i7di', data, o)
        end = data.index(b'\0', o + 64)
        name = data[o + 64:end].decode().replace('\\', '/')
        count = struct.unpack_from('<Q', data, end + 1)[0]
        o = end + 9 + 24 * count
        yield h[0], name, h[1:8], start, end + 9, count


def positions(model):
    """{image name: camera position} of a sparse model folder."""
    out = {}
    for _, name, (w, x, y, z, *t), *_ in _images((Path(model) / 'images.bin').read_bytes()):
        r = np.array([
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]])
        out[name] = -r.T @ np.array(t)
    return out


def is_metric(model):
    f = Path(model) / 'gauge.txt'
    return f.exists() and 'metric 1' in f.read_text()


def path_of(pos, times, prefix):
    """(times, positions) of one sequence in time order."""
    names = sorted((n for n in pos if n.startswith(prefix + '/') and n in times),
                   key=times.get)
    return (np.array([times[n] for n in names]),
            np.array([pos[n] for n in names]).reshape(-1, 3))


def jumps(t, x):
    """Places where the path moves faster than anyone walks."""
    if len(t) < 2:
        return []
    step, dt = np.linalg.norm(np.diff(x, axis=0), axis=1), np.diff(t)
    # Registered frames may be seconds apart: 3 m/s is real movement.
    return [(float(t[i]), float(step[i])) for i in
            np.where(step > np.maximum(JUMP, 3 * dt))[0]]


def along(t, path_t, path_x):
    return np.stack([np.interp(t, path_t, path_x[:, k]) for k in range(3)], 1)


def compare(pos, times, prefix, path_t, path_x, search=300):
    """How well one GoPro follows the Insta360 path. Finds the clock offset
    between the two cameras first. None when there is nothing to compare."""
    names = [n for n in pos if n.startswith(prefix + '/') and n in times]
    if len(names) < 8 or len(path_t) < 8:
        return None
    t, q = np.array([times[n] for n in names]), np.array([pos[n] for n in names])
    best = (-1, 0.)
    for step, width in ((.5, search), (.1, 1.)):
        centre = best[1]
        for off in np.arange(centre - width, centre + width + step / 2, step):
            at = t + off
            inside = (at >= path_t[0]) & (at <= path_t[-1])
            d = np.linalg.norm((q - along(at, path_t, path_x))[:, :2], axis=1)
            hits = int((d[inside] < .5).sum())
            if hits > best[0]:
                best = (hits, float(off))
    at = t + best[1]
    inside = (at >= path_t[0] - .5) & (at <= path_t[-1] + .5)
    diff = along(at, path_t, path_x) - q
    flat = np.linalg.norm(diff[:, :2], axis=1)
    close = inside & (flat < .5)
    height = np.median(diff[close, 2]) if close.any() else 0.
    good = inside & (flat < NEAR) & (abs(diff[:, 2] - height) < HEIGHT)
    return {'offset': best[1], 'names': names, 'good': good, 'inside': inside,
            # Without a clear share of hits the offset itself is a guess.
            'sure': bool(good.sum() >= max(8, .25 * inside.sum()))}


def filter_matches(source, target, expected):
    """Drops image pairs whose cameras were more than TOO_FAR apart.
    [expected]: {image name: position}; pairs of other images stay."""
    b = Path(source).read_bytes()
    n, o, names = struct.unpack_from('<I', b, 8)[0], 12, []
    for _ in range(n):
        size = struct.unpack_from('<I', b, o)[0]
        names.append(b[o + 4:o + 4 + size].decode().replace('\\', '/'))
        o += 8 + size
    by_stem = {os.path.splitext(k)[0]: v for k, v in expected.items()}
    where = [expected.get(x, by_stem.get(x)) for x in names]
    head, count = o, struct.unpack_from('<I', b, o)[0]
    o += 4
    keep, dropped = [], 0
    for _ in range(count):
        i, j, kind, inliers = struct.unpack_from('<4I', b, o)
        end = o + 16 + 8 * inliers
        if i >= n or j >= n or kind > 64 or end > len(b):
            raise ValueError('matches.bin has an unknown layout')
        a, c = where[i], where[j]
        if a is not None and c is not None and np.linalg.norm((a - c)[:2]) > TOO_FAR:
            dropped += 1
        else:
            keep.append(b[o:end])
        o = end
    Path(target).write_bytes(b[:head] + struct.pack('<I', len(keep)) + b''.join(keep) + b[o:])
    return dropped


def remove_images(model, target, bad):
    """Copy of [model] without the images in [bad]; photos stay on disk."""
    model, target, bad = Path(model), Path(target), set(bad)
    target.mkdir(parents=True, exist_ok=True)
    b = (model / 'images.bin').read_bytes()
    rows = [r for r in _images(b) if r[1] not in bad]
    ids = np.array([r[0] for r in rows])
    p = (model / 'points3D.bin').read_bytes()
    o, points, alive = 8, [], []
    for _ in range(struct.unpack_from('<Q', p)[0]):
        size = struct.unpack_from('<Q', p, o + 43)[0]
        track = np.frombuffer(p, '<i4', 2 * size, o + 51).reshape(-1, 2)
        track = track[np.isin(track[:, 0], ids)]
        if len(np.unique(track[:, 0])) >= 2:
            alive.append(struct.unpack_from('<Q', p, o)[0])
            points.append(p[o:o + 43] + struct.pack('<Q', len(track)) + track.tobytes())
        o += 51 + 8 * size
    alive, out = np.array(alive, dtype=np.int64), []
    for _, _, _, start, obs, count in rows:
        a = np.frombuffer(b, _OBS, count, obs).copy()
        a['p'][~np.isin(a['p'], alive)] = -1
        out.append(b[start:obs] + a.tobytes())
    (target / 'images.bin').write_bytes(struct.pack('<Q', len(out)) + b''.join(out))
    (target / 'points3D.bin').write_bytes(struct.pack('<Q', len(points)) + b''.join(points))
    for f in model.iterdir():
        if f.is_file() and f.name not in ('images.bin', 'points3D.bin'):
            shutil.copy(f, target / f.name)
    return len(rows), len(points)
