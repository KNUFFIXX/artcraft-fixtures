#!/usr/bin/env python3
"""Build a small synthetic AV1 MP4 whose frame durations (90 kHz) follow a given list.

Usage: make_vfr_fixture.py DURATIONS.txt OUT.mp4   (one duration in 1/90000 s per line)

1. ffmpeg encodes len(list) frames of testsrc2 320x180 to AV1 (libaom-av1) at constant
   30 fps into MP4 with a 90 kHz track timescale (all durations 3000, mdat before moov).
   (Reused if OUT.mp4.cfr.mp4 already exists.)
2. The stts box is rewritten with the given durations (run-length coded); mvhd, tkhd,
   mdhd and elst durations are updated. mdat is untouched, so chunk offsets stay valid.
No camera footage is used: the picture is ffmpeg testsrc2, the durations come from the list.
"""
import struct, subprocess, sys, os

CONTAINERS = {b'moov', b'trak', b'mdia', b'minf', b'stbl', b'edts'}

def parse(buf, off, end):
    out = []
    while off < end:
        size, typ = struct.unpack('>I4s', buf[off:off+8])
        hdr = 8
        if size == 1:
            size = struct.unpack('>Q', buf[off+8:off+16])[0]; hdr = 16
        elif size == 0:
            size = end - off
        body = buf[off+hdr:off+size]
        if typ in CONTAINERS:
            out.append([typ, parse(buf, off+hdr, off+size)])
        else:
            out.append([typ, bytearray(body)])
        off += size
    return out

def build(boxes):
    b = bytearray()
    for typ, body in boxes:
        payload = build(body) if isinstance(body, list) else bytes(body)
        b += struct.pack('>I4s', 8 + len(payload), typ) + payload
    return b

def find(boxes, typ):
    for t, body in boxes:
        if t == typ:
            yield body
        if isinstance(body, list):
            yield from find(body, typ)

def set_dur(body, v, ver_off_32, ver_off_64):
    ver = body[0]
    if ver == 1:
        struct.pack_into('>Q', body, ver_off_64, v)
    else:
        struct.pack_into('>I', body, ver_off_32, v)

def main(dur_file, out):
    durs = [int(x) for x in open(dur_file) if x.strip()]
    n = len(durs)
    tmp = out + '.cfr.mp4'
    if not os.path.exists(tmp):
      subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi',
                    '-i', f'testsrc2=size=320x180:rate=30', '-frames:v', str(n),
                    '-c:v', 'libaom-av1', '-cpu-used', '8', '-row-mt', '1', '-b:v', '150k',
                    '-g', '60', '-pix_fmt', 'yuv420p', '-video_track_timescale', '90000',
                    '-an', tmp], check=True)
    buf = open(tmp, 'rb').read()
    top = parse(buf, 0, len(buf))
    order = [t for t, _ in top]
    assert order.index(b'mdat') < order.index(b'moov'), order
    moov = next(find(top, b'moov'))
    mdhd = next(find(moov, b'mdhd'))
    ts = struct.unpack('>I', mdhd[12:16] if mdhd[0] == 0 else mdhd[20:24])[0]
    assert ts == 90000, ts
    mvhd = next(find(moov, b'mvhd'))
    mts = struct.unpack('>I', mvhd[12:16] if mvhd[0] == 0 else mvhd[20:24])[0]
    stts = next(find(moov, b'stts'))
    old_n = sum(struct.unpack('>I', stts[8+8*i:12+8*i])[0] for i in range(struct.unpack('>I', stts[4:8])[0]))
    assert old_n == n, (old_n, n)
    runs = []
    for d in durs:
        if runs and runs[-1][1] == d:
            runs[-1][0] += 1
        else:
            runs.append([1, d])
    new = bytearray(stts[:4]) + struct.pack('>I', len(runs))
    for c, d in runs:
        new += struct.pack('>II', c, d)
    stts[:] = new
    total = sum(durs)
    set_dur(mdhd, total, 16, 24)
    mtotal = -(-total * mts // ts)  # round up: the edit list must not cut the last frame
    set_dur(mvhd, mtotal, 16, 24)
    set_dur(next(find(moov, b'tkhd')), mtotal, 20, 28)
    for elst in find(moov, b'elst'):
        cnt = struct.unpack('>I', elst[4:8])[0]
        if cnt == 1:
            set_dur(elst, mtotal, 8, 8)
    with open(out, 'wb') as f:
        for typ, body in top:
            payload = build(body) if isinstance(body, list) else bytes(body)
            f.write(struct.pack('>I4s', 8 + len(payload), typ) + payload)
    print(out, 'frames', n, 'runs', len(runs), 'total', total)

if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
