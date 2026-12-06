import { execFile } from 'node:child_process';
import { statSync, rmSync } from 'node:fs';

const PROBE_TIMEOUT_MS = 15_000;
const POSTER_TIMEOUT_MS = 30_000;
const POSTER_LONG_SIDE = 640;

const run = (bin, args, timeout) =>
  new Promise((resolve, reject) => {
    execFile(bin, args, { timeout, maxBuffer: 8 * 1024 * 1024, windowsHide: true }, (error, stdout) => (error ? reject(error) : resolve(stdout)));
  });

const positive = (value) => {
  const n = Number(value);
  return Number.isFinite(n) && n > 0 ? n : undefined;
};

const rotation = (stream) => {
  const fromMatrix = stream.side_data_list?.find((d) => d.rotation !== undefined)?.rotation;
  const degrees = Number(fromMatrix ?? stream.tags?.rotate ?? 0);
  return Number.isFinite(degrees) ? Math.abs(Math.round(degrees)) % 180 : 0;
};

export async function probeVideo(path, bin = 'ffprobe') {
  try {
    const out = JSON.parse(await run(bin, ['-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', path], PROBE_TIMEOUT_MS));
    const stream = (out.streams ?? []).find((s) => s.codec_type === 'video' && !s.disposition?.attached_pic) ?? (out.streams ?? []).find((s) => s.codec_type === 'video');
    if (!stream) return null;
    const turned = rotation(stream) === 90;
    const width = positive(turned ? stream.height : stream.width);
    const height = positive(turned ? stream.width : stream.height);
    const duration = positive(out.format?.duration) ?? positive(stream.duration);
    return {
      ...(duration ? { durationSec: Math.round(duration * 100) / 100 } : {}),
      ...(width && height ? { width, height } : {}),
      ...(typeof stream.codec_name === 'string' && stream.codec_name ? { codec: stream.codec_name } : {}),
    };
  } catch {
    return null;
  }
}

const scale = `scale='if(gt(iw,ih),${POSTER_LONG_SIDE},-2)':'if(gt(iw,ih),-2,${POSTER_LONG_SIDE})'`;

const grab = async (bin, path, out, at) => {
  await run(bin, ['-v', 'error', '-y', '-ss', String(at), '-i', path, '-frames:v', '1', '-vf', scale, '-q:v', '3', out], POSTER_TIMEOUT_MS);
  return statSync(out).size > 0;
};

export async function makePoster(path, out, { bin = 'ffmpeg', durationSec } = {}) {
  const attempts = durationSec && durationSec <= 1 ? [0] : [1, 0];
  for (const at of attempts) {
    try {
      if (await grab(bin, path, out, at)) return true;
    } catch {}
    rmSync(out, { force: true });
  }
  return false;
}
