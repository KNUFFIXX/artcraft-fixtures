# make_mp3_info_fixture.py - synthetic SoundCraft fixture: an MP3 cut by stream copy, whose Info tag carries no end padding.
# Needs ffmpeg (tested with 7.1.1) and the Python 3 standard library. Usage: python make_mp3_info_fixture.py <outdir>
#  mp3_cut_no_padding.mp3  first 10 s of a 12 s, 440 Hz sine (44.1 kHz stereo, 192 kbit/s, libmp3lame), cut with -c:a copy:
#                          384 MPEG frames; the Info tag says encoder delay 576 and end padding 0.
#                          A decoder yields 384 x 1152 - 576 - 529 = 441,263 frames (ffmpeg and SoundCraft's own import agree).
import os, sys, subprocess, shutil
FFM = shutil.which('ffmpeg')
out = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
BE = ['-map_metadata', '-1', '-fflags', '+bitexact', '-flags:a', '+bitexact']
def ff(args):
    subprocess.run([FFM, '-v', 'error', '-nostdin', '-y'] + args, check=True)
p = lambda n: os.path.join(out, n)
tmp = p('_tmp_full.mp3')
ff(['-f', 'lavfi', '-i', 'sine=f=440:sample_rate=44100:duration=12', '-ac', '2', '-c:a', 'libmp3lame', '-b:a', '192k'] + BE + [tmp])
ff(['-i', tmp, '-c:a', 'copy', '-t', '10'] + BE + [p('mp3_cut_no_padding.mp3')])
os.remove(tmp)
print('ok')
