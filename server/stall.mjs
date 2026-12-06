// Pure helpers for the run watchdog (see Runner.checkStalls): progress clocks fed by the claude stream, external
// progress signals on disk, and the wording of the watchdog's messages. No model, no store, no timers.
import { readdirSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { isLimitText, projectDir } from './accounts.mjs';
import { identity } from './config.mjs';

const UNIT_SECONDS = { '': 1, s: 1, m: 60, h: 3600, d: 86400 };
const SLEEP = /(?:^|[\s;&|(])sleep\s+(\d+(?:\.\d+)?)([smhd]?)(?![a-z])/g;
const LOOP_KEYWORD = /(?:^|[;&|(\n])\s*(?:until|while|for)\b/;

// Is this Bash command a wait: it sleeps 30 s or more in total, or it is an until/while/for loop that sleeps?
export function isWaitCommand(command) {
  const text = String(command ?? '');
  let seconds = 0;
  for (const match of text.matchAll(SLEEP)) seconds += Number(match[1]) * UNIT_SECONDS[match[2]];
  if (seconds >= 30) return true;
  return LOOP_KEYWORD.test(text) && /\bsleep\b/.test(text);
}

export function newWatch(now, extra = {}) {
  return { lastStreamAt: now, lastWorkAt: now, waitSince: null, waitIds: new Set(), lastWaitOutput: '', limitAt: null, limitText: '', ...extra };
}

const work = (w, now) => {
  w.lastWorkAt = now;
  w.waitSince = null;
  w.limitAt = null;
};

const textOf = (content) => (typeof content === 'string' ? content : Array.isArray(content) ? content.map((b) => (typeof b?.text === 'string' ? b.text : '')).join('') : '');

// A real limit notice is one short line; a long text that merely mentions limits is not.
const LIMIT_TEXT_MAX = 400;

export function observe(w, event, now = Date.now()) {
  w.lastStreamAt = now;
  if (event.parent_tool_use_id) return work(w, now); // a subagent is doing something
  if (event.type === 'result') {
    // An error result that is the limit notice sets or keeps the flag; any other result is work.
    const text = typeof event.result === 'string' ? event.result : '';
    if (event.is_error && text.length <= LIMIT_TEXT_MAX && isLimitText(text)) {
      w.limitAt = w.limitAt ?? now;
      w.limitText = text;
      return;
    }
    return work(w, now);
  }
  if (event.type === 'assistant') {
    const blocks = Array.isArray(event.message?.content) ? event.message.content : [];
    observeAssistant(w, blocks, now);
    // Only the CLI's own notice counts (the test StreamTranslator uses): a bot narrating "hit the API rate limit,
    // waiting two minutes" is ordinary text. Only a text-only message: one that also calls a tool shows the model carrying on.
    const own = event.message?.model === '<synthetic>' || event.error || event.isApiErrorMessage;
    const limit = !own || blocks.some((b) => b.type === 'tool_use') ? null : blocks.find((b) => b.type === 'text' && typeof b.text === 'string' && b.text.length <= LIMIT_TEXT_MAX && isLimitText(b.text));
    if (limit) {
      w.limitAt = now;
      w.limitText = limit.text;
    }
    return;
  }
  if (event.type === 'user' && !event.isReplay) {
    const blocks = Array.isArray(event.message?.content) ? event.message.content : [];
    for (const b of blocks) {
      if (b.type !== 'tool_result') continue;
      if (!w.waitIds.has(b.tool_use_id)) {
        work(w, now);
        continue;
      }
      // A wait call's output that changed since the last wait call (a build log, CI status) is progress; the same or
      // an empty output is not.
      const output = textOf(b.content).trim();
      if (output && output !== w.lastWaitOutput) work(w, now);
      w.lastWaitOutput = output;
    }
  }
}

function observeAssistant(w, blocks, now) {
  const tools = blocks.filter((b) => b.type === 'tool_use');
  if (!tools.length) {
    // Text or thinking: work, except between wait calls (a model waiting in a loop narrates every round).
    if (w.waitSince === null) work(w, now);
    return;
  }
  let real = false;
  for (const tool of tools) {
    if (tool.name === 'Bash' && isWaitCommand(tool.input?.command)) {
      w.waitIds.add(tool.id);
      w.waitSince ??= now;
    } else {
      real = true;
    }
  }
  if (real) work(w, now);
}

// The newest mtime (ms) among the session's subagent transcripts and background task outputs; 0 when there are none.
// Never throws: a missing directory or a vanished file is just no signal.
export function externalProgressAt({ configDir, cwd, sessionId, tasksTmpDir }) {
  let newest = 0;
  const slug = cwd.replace(/[^a-zA-Z0-9]/g, '-');
  const places = [
    [join(projectDir(configDir, cwd), sessionId, 'subagents'), (name) => name.startsWith('agent-') && name.endsWith('.jsonl')],
    [join(tasksTmpDir, slug, sessionId, 'tasks'), () => true],
  ];
  for (const [dir, wanted] of places) {
    let names;
    try {
      names = readdirSync(dir).filter(wanted).slice(0, 500);
    } catch {
      continue;
    }
    for (const name of names) {
      try {
        newest = Math.max(newest, statSync(join(dir, name)).mtimeMs); // follows symlinks
      } catch {}
    }
  }
  return newest;
}

export function ownerTime(date, where) {
  const { tz, city } = where?.tz ? where : identity();
  const format = (timeZone) => new Intl.DateTimeFormat('en-GB', { timeZone, hour: '2-digit', minute: '2-digit', hour12: false }).format(new Date(date));
  let time;
  try {
    time = format(tz);
  } catch {
    time = format('UTC');
  }
  return `${time} ${city || tz}`;
}

const firstLine = (text) => String(text ?? '').split('\n').find((line) => line.trim())?.trim().slice(0, 200) ?? '';

export const durationText = (ms) => (ms >= 3600_000 ? `${ms / 3600_000} hour` : ms >= 60_000 ? `${Math.round(ms / 60_000)} minute` : `${Math.max(1, Math.round(ms / 1000))} second`);

// What happened, in two sizes: `short` for the activity line, `what` for "Your last run <what>".
// kind: silent | wait-loop | timeout | exit | bg-killed | error.
export function describe(kind, { minutes, detail, limitMs } = {}) {
  switch (kind) {
    case 'silent':
      return { short: `no progress for ${minutes} min`, what: `made no progress for ${minutes} minutes` };
    case 'wait-loop':
      return { short: `only waiting in sleep loops for ${minutes} min`, what: `did nothing but wait in sleep loops for ${minutes} minutes` };
    case 'timeout':
      return { short: `hit the ${durationText(limitMs)} limit`, what: `hit the ${durationText(limitMs)} time limit` };
    case 'exit':
      return { short: 'the process exited mid-turn', what: 'ended mid-turn without finishing' };
    case 'bg-killed':
      return { short: 'its background tasks were stopped when the run ended', what: 'ended while its background tasks were still running, and the CLI stopped them' };
    default: {
      const why = firstLine(detail);
      return { short: `failed${why ? `: ${why}` : ''}`, what: `failed${why ? ` (${why})` : ''}` };
    }
  }
}

// The message that starts the one automatic continuation.
// bg-killed: the CLI stopped the run's background tasks at the end of the run (`tasks`: their descriptions).
export const continueText = ({ what, lastActivity, kind, tasks }) =>
  kind === 'bg-killed'
    ? `Your background tasks died when your run ended: ${tasks?.length ? tasks.join('; ') : 'unknown'}. Relaunch them in the background (run_in_background: true) from the worktree state, then end the turn or do other work: the completion notification wakes you. Check what was already done before repeating anything with side effects.`
    : `Your last run ${what}. Last activity: ${lastActivity}. The Pingu watchdog stopped it and started this continuation. Check what is already done before repeating anything with side effects, save progress as you go, and don't sleep-wait (no sleep/poll loops; launch subagents in the background and end the turn or do other work, the completion notification wakes you). Carry on, or if something is blocking you, report what it is and finish.`;

// The failure text when the continuation went wrong as well (or, for an ephemeral run, the first time).
export const giveUpText = ({ what, lastActivity, threadId, again }) =>
  `Stopped by the watchdog: ${what}${again ? ' again after one automatic continuation' : ''}. Last activity: ${lastActivity}. Thread ${threadId}.`;
