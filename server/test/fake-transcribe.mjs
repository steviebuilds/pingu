#!/usr/bin/env node
// Stand-in for scripts/asr/transcribe.sh in tests: `fake-transcribe.mjs <audioPath>`. What it does comes from the
// audio file's text (tests write words, not audio):
//   TEXT:<words_with_underscores>   the transcript (default "hello world")
//   RAW:<text>                      like TEXT but underscores are kept
//   DUR:<seconds>                   durationSec in the output (default 42.1)
//   SLEEP:<ms>                      wait first (default 100)
//   GATE:<file>                     wait until <file> exists
//   --warm  (the only argument) record a line in $FAKE_TRANSCRIBE_WARM and exit
//   FAIL                            print "boom" on stderr and exit 1
//   BADJSON                         print something that is not JSON
// Each run appends `start <ms>` / `end <ms>` to $FAKE_TRANSCRIBE_LOG, so tests can check jobs never overlap.
import { appendFileSync, existsSync, readFileSync } from 'node:fs';

// `--warm` (model pre-load): leaves a line in $FAKE_TRANSCRIBE_WARM and exits.
if (process.argv[2] === '--warm') {
  if (process.env.FAKE_TRANSCRIBE_WARM) appendFileSync(process.env.FAKE_TRANSCRIBE_WARM, `warm autostart=${process.env.PINGU_ASR_AUTOSTART}\n`);
  process.exit(0);
}
const content = readFileSync(process.argv[2], 'utf8');
const note = (what, extra = '') => process.env.FAKE_TRANSCRIBE_LOG && appendFileSync(process.env.FAKE_TRANSCRIBE_LOG, `${what} ${Date.now()} ${extra}\n`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const started = Date.now();

note('start', `autostart=${process.env.PINGU_ASR_AUTOSTART}`);
await sleep(Number(content.match(/SLEEP:(\d+)/)?.[1] ?? 100));
const gate = content.match(/GATE:(\S+)/)?.[1];
while (gate && !existsSync(gate)) await sleep(20);
note('end');
if (content.includes('FAIL')) {
  console.error('boom');
  process.exit(1);
}
if (content.includes('BADJSON')) {
  console.log('not json');
} else {
  const text = content.match(/RAW:(\S+)/)?.[1] ?? (content.match(/TEXT:(\S+)/)?.[1] ?? 'hello_world').replace(/_/g, ' ');
  console.log(JSON.stringify({ text, durationSec: Number(content.match(/DUR:([\d.]+)/)?.[1] ?? 42.1), elapsedMs: Date.now() - started }));
}
