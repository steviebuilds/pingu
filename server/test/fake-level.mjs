#!/usr/bin/env node
// Stand-in for scripts/asr/level.sh in tests: `fake-level.mjs <in> <out>`. What it does comes from the input
// file's text (tests write words, not audio):
//   LEVEL:<lufs>:<gainDb>   print {"lufs":<lufs>,"gainDb":<gainDb>} (default LEVEL:-45.6:22.6); with a gain above 0
//                           it writes <out> as a copy of the input, as the real script writes the levelled copy
//   LOUDER:<words>          the copy says "TEXT:<words>" instead
//   SLEEP:<ms>              wait first (default 0)
//   LEVELERR                print "level boom" on stderr and exit 1
//   LEVELBAD                print something that is not JSON
// Each run appends `level-start <ms>` / `level-end <ms>` to $FAKE_TRANSCRIBE_LOG, next to the transcriber's lines.
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';

const [file, out] = process.argv.slice(2);
const content = readFileSync(file, 'utf8');
const note = (what) => process.env.FAKE_TRANSCRIBE_LOG && appendFileSync(process.env.FAKE_TRANSCRIBE_LOG, `${what} ${Date.now()}\n`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

note('level-start');
await sleep(Number(content.match(/SLEEP:(\d+)/)?.[1] ?? 0));
note('level-end');
if (content.includes('LEVELERR')) {
  console.error('level boom');
  process.exit(1);
}
if (content.includes('LEVELBAD')) {
  console.log('not json');
} else {
  const [, lufs = '-45.6', gainDb = '22.6'] = content.match(/LEVEL:(-?[\d.]+):([\d.]+)/) ?? [];
  const louder = content.match(/LOUDER:(\S+)/)?.[1];
  if (Number(gainDb) > 0) writeFileSync(out, louder ? `TEXT:${louder}` : content);
  console.log(JSON.stringify({ lufs: Number(lufs), gainDb: Number(gainDb) }));
}
