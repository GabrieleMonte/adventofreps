"""The photo mosaic of Advent of Reps Wrapped: every photo of the month in one 1080 x 1920 JPEG,
which the group's story shows full screen.

The photos are about 1 MB each, too many to load on a phone, so they are fetched here once
(cached in --cache), cut to squares and tiled in a grid of 9 columns and 16 rows, in an
order that spreads the athletes and the days over the grid. When there are fewer photos
than squares, the grid starts again from the first.

The repository is public and git keeps every file forever, so the mosaic is not committed:
it goes to the photos bucket, next to the photos it is made of (wrapped/mosaic-<hash>.jpg),
and only its path is written to <out>/mosaic.json for the page.

    python3 -m jobs.wrapped.mosaic --out docs/assets/wrapped --cache /tmp/aor-photos

Prints one JSON summary to stdout. Needs ffmpeg.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import logging
import random
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from jobs import common
from jobs.radio import radio

COLUMNS = 9
ROWS = 16
TILE = 120                                 # pixels: 9 x 120 = 1080, 16 x 120 = 1920
JPEG_QUALITY = 5                           # ffmpeg -q:v, 2 (best) to 31
ORDER_SEED = 2026                          # the same order every run

log = logging.getLogger('aor.wrapped.mosaic')


def photo_url(path: str) -> str:
    config = common.read_site_config()
    return f"{config['supabaseUrl'].rstrip('/')}/storage/v1/object/public/photos/{path}"


def fetch(path: str, cache: Path) -> Path | None:
    """The photo at `path` in the photos bucket, from the cache or downloaded into it."""
    local = cache / path.replace('/', '_')

    if local.is_file() and local.stat().st_size > 0:
        return local

    response = common.http_request('GET', photo_url(path), timeout=60)

    if response.status_code != 200 or not response.content:
        log.warning('photo %s: HTTP %s', path, response.status_code)
        return None

    local.write_bytes(response.content)
    return local


def upload(image: Path) -> str:
    """Put the mosaic in the photos bucket under a name made from its content; returns the
    path. The same mosaic again is already there, which is fine."""
    config = common.read_site_config()
    digest = hashlib.sha256(image.read_bytes()).hexdigest()[:12]
    path = f'wrapped/mosaic-{digest}.jpg'
    url = f"{config['supabaseUrl'].rstrip('/')}/storage/v1/object/photos/{path}"
    key = config['supabaseKey']
    headers = {'apikey': key, 'Content-Type': 'image/jpeg'}

    if key.startswith(common.LEGACY_JWT_PREFIX):
        headers['Authorization'] = f'Bearer {key}'

    response = common.http_request('POST', url, headers=headers, data=image.read_bytes(),
                                   timeout=120)

    if response.status_code >= 300 and 'already exists' not in response.text.lower() \
            and 'duplicate' not in response.text.lower():
        raise RuntimeError(f'Upload failed: HTTP {response.status_code}: {response.text[:300]}')

    return path


def spread(photos: list[dict]) -> list[dict]:
    """The photos in an order where neighbours are rarely the same athlete or day: shuffled
    with a fixed seed, then dealt from each athlete in turn."""
    rng = random.Random(ORDER_SEED)
    by_athlete = {}

    for photo in photos:
        by_athlete.setdefault(photo['public_id'], []).append(photo)

    piles = list(by_athlete.values())

    for pile in piles:
        rng.shuffle(pile)

    rng.shuffle(piles)
    order = []

    while any(piles):
        for pile in piles:
            if pile:
                order.append(pile.pop())

    return order


def build(out_dir: Path, cache: Path) -> dict:
    board = radio.database().rpc('leaderboard', {})
    photos = spread([p for p in board['photos'] if p.get('photo_path')])

    if not photos:
        raise RuntimeError('No photos to make a mosaic of.')

    cache.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)
    files = [f for f in (fetch(p['photo_path'], cache) for p in photos) if f]
    ffmpeg = radio.ffmpeg_exe()
    square = (f'scale={TILE}:{TILE}:force_original_aspect_ratio=increase,'
              f'crop={TILE}:{TILE},setsar=1')

    with tempfile.TemporaryDirectory() as work:
        tiles = Path(work)

        for index in range(COLUMNS * ROWS):
            source = files[index % len(files)]
            command = [ffmpeg, '-v', 'error', '-y', '-i', str(source), '-vf', square,
                       '-frames:v', '1', str(tiles / f'{index:03d}.png')]

            if subprocess.run(command, capture_output=True, text=True).returncode != 0:
                shutil.copy(tiles / f'{max(index - 1, 0):03d}.png', tiles / f'{index:03d}.png')

        out = cache / 'mosaic.jpg'
        command = [ffmpeg, '-v', 'error', '-y', '-framerate', '1', '-i', str(tiles / '%03d.png'),
                   '-vf', f'tile={COLUMNS}x{ROWS}', '-frames:v', '1', '-q:v', str(JPEG_QUALITY),
                   str(out)]
        result = subprocess.run(command, capture_output=True, text=True)

        if result.returncode != 0:
            raise RuntimeError(f'ffmpeg could not tile the mosaic: {result.stderr[-300:]}')

    path = upload(out)
    summary = {'path': path, 'photos': len(files), 'tiles': COLUMNS * ROWS,
               'bytes': out.stat().st_size}
    (out_dir / 'mosaic.json').write_text(json.dumps(summary, indent=1) + '\n', encoding='utf-8')
    return summary


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog='python3 -m jobs.wrapped.mosaic')
    parser.add_argument('--out', default='docs/assets/wrapped')
    parser.add_argument('--cache', default=str(Path(tempfile.gettempdir()) / 'aor-photos'))
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format='%(message)s')
    print(json.dumps(build(Path(args.out), Path(args.cache))))
    return 0


if __name__ == '__main__':
    sys.exit(main())
