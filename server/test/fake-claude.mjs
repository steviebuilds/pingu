#!/usr/bin/env node
// Stand-in for the claude CLI in tests. Speaks the same stream-json shape and keeps a
// transcript in $CLAUDE_CONFIG_DIR like the real CLI. Behaviour comes from the prompt:
//   SAY:<text>          reply with exactly <text> (rest of the prompt, or up to an END_SAY marker)
//   NARRATE             write a line of text before the tool call (an in-between assistant message)
//   SLEEP:<ms>          wait before replying
//   CHILD_PID:<file>    start a grandchild `sleep 60`, write its pid to <file>
//   LIMIT_ON:<dirname>  fail with a usage-limit error when the config dir's basename matches
//   AUTH_FAIL_ON:<dirname>  fail with the CLI's expired-login error when the config dir's basename matches
//   CRASH               fail with a plain error
//   STDERR:<text>       print <text> (underscores are spaces) on stderr before anything else
//   DIE_MIDTURN         exit with no result after the tool call and SLEEP (a process that dies mid-turn)
//   GATE:<file>         after the tool call, wait until <file> exists (a deterministic long turn for tests)
//   INTERIM             (stream-json) first emit a result for a reply that is not final ("Started subagents,
//                       waiting."), then carry on and emit the real result: what the real CLI does when stdin is open
//   BGTASK / BGDONE     (stream-json) announce a running background task (system background_tasks_changed with one
//                       task) / that none are running any more, before the reply. The task is a local_bash shell unless
//                       BG_TYPE:local_agent is in the prompt (BG_ANNOUNCE too; BG_WAIT / BG_CEILING default to local_agent,
//                       BG_TYPE:local_bash makes them a shell). Only subagents (local_agent) hold a run open.
//   BG_WAIT:<ms>        announce a running background task (description BG_DESC:<words_with_underscores>, default "Probe task"; type
//                       local_agent), reply (the "WAITING" turn), and <ms> later, between turns, run the CLI's notification turn: tasks
//                       [] then `system init` and a result with origin task-notification whose text is BG_REPLY:<words_with_underscores>
//                       (default "GOT SUBAGENT_FINISHED"; BG_REPLY:NO_REPLY is literal). With stdin closed (text mode) it waits and runs that turn before exiting.
//                       BG_QUIET: only the empty task list, no notification turn (the process then idles until stdin closes;
//                       BG_NOISE: ...printing a non-turn event every 50 ms meanwhile)
//   BG_CEILING:<ms>     announce a background task as BG_WAIT does, reply, and <ms> later print the CLI's ceiling line to stderr
//                       ("Background tasks still running ... stopping them."), emit an empty task list and exit 0
//                       (BG_CEILING_ALWAYS: every later turn of the session does the same, taking the settings from the first prompt)
//   STRAY_REPLAY        (stream-json) also emit a replay for a message we never wrote (slash command, model-switch note)
//   IGNORE_ME           (stream-json, not the first message) the line is read and logged but never replayed or answered
//   CTX:<tokens>        record in the transcript a model call that carried <tokens> of context (usage, like the real CLI)
//   CTX_AGO:<minutes>   ...made that many minutes ago (default now)
//   COMPACT_BREAKS      a later `/compact` on this session fails
//   COMPACT_SLOW        ...takes 3 s
//   HANG                emit nothing more after the tool call and never exit (a stalled run: the watchdog kills it)
//   HANG_ALWAYS         ...and every later turn of this session hangs as well (a continuation that stalls too)
//   WAITLOOP            after the tool call, keep emitting `sleep 60` Bash calls and their results every 50 ms, never reply
//                       (WAITLOOP_ALWAYS: every later turn of the session does the same)
//                       (WAITCHANGE: each result differs from the last; WAITLOOP_MS:<ms>: stop after <ms> and reply)
//   HELPERS:<mode>~<desc>~<gatefile>,...   (stream-json) start helpers the way the real CLI reports them, in order: mode bg = a
//                       background Agent (tool_use, background_tasks_changed, task_started, "launched" tool_result), mode fg = a foreground
//                       Agent that is done (task_notification, tool_result) once <gatefile> exists. After the reply, each bg helper ends
//                       (task_updated, task_notification, a shorter task list) once its gate file exists, and when the last one has ended the
//                       notification turn (text BG_REPLY:<words_with_underscores>, default "GOT SUBAGENT FINISHED") follows. HELPER_FAIL: fg ends is_error
//   BG_ANNOUNCE         announce a running background task (system background_tasks_changed) after the tool call
//   LIMIT_TEXT_ON:<dir> when the config dir's basename matches: print "You've hit your session limit · resets 9pm (UTC)" as
//                       main-thread assistant text, then hang (SUBAGENT_WORK:<ms>: show subagent progress for <ms> instead, then carry on)
//                       (the notice has the CLI's synthetic shape: model <synthetic>, error rate_limit, isApiErrorMessage;
//                       LIMIT_RESULT: also print an is_error result with the same notice before hanging)
//   NARRATE_RATE_LIMIT:<ms>  say "Hit the GitHub API rate limit; waiting two minutes" as ordinary text, call `sleep 120`, stay silent <ms>
//   HANG_AFTER_RESULT  (stream-json) after the reply's result, stay alive and never exit
//   STEADY:<ms>         emit a real (non-wait) tool call and result every 50 ms for <ms>, then reply
//   BG_FILE:<ms>        stay silent on stdout for <ms> while appending to a background task output file every 50 ms
//                       (under $PINGU_TASKS_TMP/<project>/<session>/tasks/), then reply
//   HOOK_FIX:<words_with_underscores>   a Stop hook rejects the reply: after it, emit the CLI's "Stop hook feedback" user event
//                       (a reply-check one) and send <words> as a second reply, which is the result
//                       (NO_REPLY and NEEDS_OWNER stay literal; ERROR ends the turn with an error result; EMPTY with an empty result and no second reply)
//   FAST_OK             with --settings fastMode true, report fast mode on and usage.speed fast
//                       (otherwise fast mode is reported off: extra_usage_disabled, like today's accounts)
//
// A title-generation call (--model claude-haiku-5-5 and "Write a title for this conversation" in the
// prompt) never touches a transcript and prints the title as a json result. Markers in the first message:
//   TITLE_SAYS:<words_with_underscores>   the title to return (default "Fixing the signup bug")
//   TITLE_DELAY:<ms>                      wait before answering
//   TITLE_SLOW                            wait 10 s (past any test timeout)
//   TITLE_FAIL                            fail with an error result
//   TITLE_REFUSE                          answer with a refusal
// The prompt `/compact` (as the whole stdin prompt) on --resume writes a compact boundary to the transcript (3000 tokens
// after) and prints it as a system compact_boundary event, like the real CLI, then an empty result.
// Every call is appended to $FAKE_CLAUDE_LOG as JSON.
//
// With --input-format stream-json (live input) it acts like the real CLI: stdin carries one JSON user line
// per message, each turn emits `system init`, assistant/stream events and a `result`, and the process keeps
// running until stdin reaches EOF. Lines that wait are merged into one turn (one text block each). The
// prompt markers above work per message. A message that arrives during a turn:
//   INTERJECT in the turn's prompt   is read at the tool boundary (before the reply) and answered in the SAME
//                                    turn: its SAY text is appended to the reply, one result for both
//   otherwise                        waits and runs as the next turn (what the real CLI does once the model
//                                    has stopped calling tools)
// With --replay-user-messages each message read is echoed as {"type":"user","isReplay":true,...} like the real
// CLI (the uuid of the line is echoed back; one replay covering several merged lines carries the last one's uuid).
// After an error result (limit, CRASH) the process keeps reading stdin until EOF, like the real CLI; each turn after the
// first starts 100 ms late, the way a model call takes time.
// The log gets a `received` entry per stdin line, a `turn` entry per turn; `end` is written once at exit.
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync, closeSync, existsSync, fstatSync, mkdirSync, readFileSync, readSync, rmSync, writeFileSync } from 'node:fs';
import { basename, join } from 'node:path';

const start = Date.now(); // process start, before waiting for any input
const args = process.argv.slice(2);
const opt = (flag) => {
  const i = args.indexOf(flag);
  return i >= 0 ? args[i + 1] : undefined;
};
const configDir = process.env.CLAUDE_CONFIG_DIR;
const sessionId = opt('--session-id') ?? opt('--resume');
const transcript = join(configDir, 'projects', process.cwd().replace(/[^a-zA-Z0-9]/g, '-'), `${sessionId}.jsonl`);
const out = (event) => process.stdout.write(`${JSON.stringify({ session_id: sessionId, ...event })}\n`);
const log = (entry) => process.env.FAKE_CLAUDE_LOG && appendFileSync(process.env.FAKE_CLAUDE_LOG, `${JSON.stringify(entry)}\n`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let fastOn = false;
let fastState = { fast_mode_state: 'off', fast_mode_disabled_reason: 'extra_usage_disabled' };
function fastFields() {
  return { ...fastState, usage: { input_tokens: 1, output_tokens: 1, speed: fastOn ? 'fast' : 'standard' } };
}
const result = (fields) => out({ type: 'result', subtype: fields.is_error ? 'error' : 'success', duration_ms: 5, total_cost_usd: 0.001, is_error: false, ...fastFields(), ...fields });

// Input: all of stdin as one prompt, or (stream-json) user lines that wait in `waiting` until a turn takes them.
// The runner's clock block at the top of a message is logged as `clock` and kept out of the text the markers and
// the tests' prompt checks see.
const CLOCK_BLOCK = /^(Clock: [^\n]*)\n\n---\n\n/;
const unclock = (raw) => {
  const m = raw.match(CLOCK_BLOCK);
  return m ? { text: raw.slice(m[0].length), clock: m[1] } : { text: raw, clock: null };
};
const streamMode = opt('--input-format') === 'stream-json';
const replay = args.includes('--replay-user-messages');
const waiting = [];
let eof = false;
let wake;
let turnsStarted = 0;
if (streamMode) {
  let buffer = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (chunk) => {
    buffer += chunk;
    let i;
    while ((i = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, i);
      buffer = buffer.slice(i + 1);
      if (!line.trim()) continue;
      let event;
      try {
        event = JSON.parse(line);
      } catch {
        process.stderr.write('Error parsing streaming input line (type=unknown): SyntaxError\n');
        process.exit(1);
      }
      const content = event.message?.content;
      const { text, clock } = unclock(typeof content === 'string' ? content : content.map((b) => b.text).join(''));
      log({ event: 'received', text, clock, uuid: event.uuid, at: Date.now() });
      if (text.includes('IGNORE_ME') && turnsStarted > 0) continue;
      waiting.push({ text, clock, uuid: event.uuid });
    }
    wake?.();
  });
  process.stdin.on('end', () => {
    eof = true;
    wake?.();
  });
}
// The next turn's messages (everything waiting; the first turn takes just one, as the real CLI starts on the
// first line it reads), or null at EOF. A background task's notification turn (BG_WAIT) comes after waiting messages,
// and at EOF the process still waits for the task, as the real CLI does with no wait ceiling.
let notice = null;
let noticeScheduled = false;
let noticeTimer = null;
async function nextTurn(first = false) {
  while (!waiting.length && !notice && !(eof && !noticeScheduled)) await new Promise((r) => (wake = r));
  if (waiting.length) return waiting.splice(0, first ? 1 : waiting.length);
  if (notice) {
    const due = notice;
    notice = null;
    return [due];
  }
  return null;
}
const replayEvent = (items) => out({ type: 'user', message: { role: 'user', content: items.map((i) => ({ type: 'text', text: i.text })) }, uuid: items.at(-1).uuid, isReplay: true, parent_tool_use_id: null });

// `claude auth login` (run under script(1), so stdin and stdout are a pty): prints a fake OSC-8 authorize link and the
// code prompt, reads one line, and exits 0 for the code "good" (which also revives the config dir) and 1 otherwise.
if (args[0] === 'auth' && args[1] === 'login') {
  const emailAt = args.indexOf('--email');
  log({ event: 'auth-login', configDir: basename(configDir), email: emailAt >= 0 ? args[emailAt + 1] : null, start });
  if (process.env.FAKE_LOGIN_NO_URL) {
    process.stdout.write('Something went wrong before any link.\n');
    process.exit(1);
  }
  process.stdout.write('Opening browser to sign in...\n\x1b]8;;https://claude.com/cai/oauth/authorize?code=true&client_id=fake&state=fake-state\x07If the browser did not open, visit this link\x1b]8;;\x07\nPaste code here if prompted > ');
  process.stdin.setEncoding('utf8');
  let typed = '';
  process.stdin.on('data', (chunk) => {
    typed += chunk;
    const i = typed.search(/[\r\n]/);
    if (i < 0) return;
    const code = typed.slice(0, i).trim();
    log({ event: 'auth-code', configDir: basename(configDir), good: code === 'good' });
    if (code === 'good') {
      rmSync(join(configDir, 'DEAD_LOGIN'), { force: true });
      // A fresh interactive login moves the refresh token's expiry 28 days out (only when the test made a credentials file).
      if (existsSync(join(configDir, '.credentials.json'))) writeFileSync(join(configDir, '.credentials.json'), JSON.stringify({ claudeAiOauth: { refreshTokenExpiresAt: Date.now() + 28 * 86_400_000 } }));
      process.stdout.write('\nLogin successful.\n');
      process.exit(0);
    }
    process.stdout.write('\nOAuth error: invalid code\n');
    process.exit(1);
  });
  await new Promise(() => {}); // until a line arrives or the server kills the process group
}

// A setup-token, like the real CLI (2.1.299): CLAUDE_CODE_OAUTH_TOKEN wins; else CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR=<n>
// names an inherited socket whose first line is the token, which is read, the descriptor closed and the variable deleted. Only
// the source, whether the descriptor was a socket and a short hash of the token are ever logged, never the value.
// A token containing REVOKED is rejected by the "API" (401); any other token makes the call work even for a DEAD_LOGIN dir.
let token = null;
let tokenSource = 'none';
let fdWasSocket = null;
if (process.env.CLAUDE_CODE_OAUTH_TOKEN) {
  token = process.env.CLAUDE_CODE_OAUTH_TOKEN;
  tokenSource = 'env';
} else if (process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR) {
  const fd = Number(process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR);
  fdWasSocket = fstatSync(fd).isSocket();
  let text = '';
  const buf = Buffer.alloc(4096);
  for (;;) {
    const n = readSync(fd, buf, 0, buf.length, null);
    if (n === 0) break;
    text += buf.subarray(0, n).toString('utf8');
    if (text.includes('\n')) break;
  }
  closeSync(fd);
  delete process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR;
  token = text.split('\n')[0].trim() || null;
  tokenSource = token ? 'fd' : 'none';
}
const authInfo = { source: tokenSource, fdWasSocket, tokenHash: token ? createHash('sha256').update(token).digest('hex').slice(0, 10) : null, envFdLeft: process.env.CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR ?? null };
const tokenRevoked = Boolean(token) && token.includes('REVOKED');
// The login is dead unless a working token overrides it.
const loginDead = tokenRevoked || (!token && existsSync(join(configDir, 'DEAD_LOGIN')));

// A dead login (the test creates DEAD_LOGIN in the config dir) fails every call of a one-shot process with the CLI's text.
const DEAD_TEXT = 'Failed to authenticate: OAuth session expired and could not be refreshed';
if (!streamMode && loginDead) {
  log({ event: 'auth-fail', configDir: basename(configDir), auth: authInfo });
  result({ is_error: true, result: DEAD_TEXT });
  process.exit(1);
}

const firstItems = streamMode ? await nextTurn(true) : [unclock(readFileSync(0, 'utf8'))];
if (!firstItems) process.exit(0);
const prompt = firstItems.map((i) => i.text).join('\n');
log({ event: 'start', args, configDir: basename(configDir), prompt, clock: firstItems[0].clock, start, cwd: process.cwd(), auth: authInfo, env: { CLAUDE_CODE_DISABLE_CLAUDE_MDS: process.env.CLAUDE_CODE_DISABLE_CLAUDE_MDS, CLAUDE_CODE_DISABLE_AUTO_MEMORY: process.env.CLAUDE_CODE_DISABLE_AUTO_MEMORY, PINGU_BOT: process.env.PINGU_BOT, PINGU_DATA_DIR: process.env.PINGU_DATA_DIR, PINGU_ENGINE_DIR: process.env.PINGU_ENGINE_DIR, PATH: process.env.PATH, PINGU_THREAD_ID: process.env.PINGU_THREAD_ID, PINGU_STATE_DIR: process.env.PINGU_STATE_DIR, PINGU_REPLY_CONTEXT: process.env.PINGU_REPLY_CONTEXT, ANTHROPIC_API_KEY: process.env.ANTHROPIC_API_KEY, CLAUDE_CODE_AUTO_COMPACT_WINDOW: process.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW, CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: process.env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS: process.env.CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS } });

if (opt('--model') === 'claude-haiku-5-5' && prompt.includes('Write a title for this conversation')) {
  if (prompt.includes('TITLE_FAIL')) {
    result({ is_error: true, result: 'title call broke' });
    process.exit(1);
  }
  await sleep(prompt.includes('TITLE_SLOW') ? 10_000 : Number(prompt.match(/TITLE_DELAY:(\d+)/)?.[1] ?? 0));
  const says = prompt.match(/TITLE_SAYS:(\S+)/)?.[1].replace(/_/g, ' ');
  result({ result: prompt.includes('TITLE_REFUSE') ? "I'm sorry, I can't help with that." : (says ?? 'Fixing the signup bug') });
  log({ event: 'end', title: true, configDir: basename(configDir), end: Date.now(), start });
  process.exit(0);
}

if (opt('--resume') && !existsSync(transcript)) {
  result({ is_error: true, result: `No conversation found with session ID: ${sessionId}` });
  process.exit(1);
}
if (opt('--session-id') && existsSync(transcript)) {
  process.stderr.write(`Error: Session ID ${sessionId} is already in use.\n`);
  process.exit(1);
}
mkdirSync(join(transcript, '..'), { recursive: true });

if (!streamMode && prompt.trim() === '/compact') {
  const before = readFileSync(transcript, 'utf8');
  if (before.includes('COMPACT_BREAKS')) {
    result({ is_error: true, result: 'Compaction failed' });
    process.exit(1);
  }
  if (before.includes('COMPACT_SLOW')) await sleep(3000);
  const compactMetadata = { trigger: 'manual', preTokens: 90_000, postTokens: 3000 };
  appendFileSync(transcript, `${JSON.stringify({ type: 'system', subtype: 'compact_boundary', compactMetadata, timestamp: new Date().toISOString() })}\n`);
  out({ type: 'system', subtype: 'compact_boundary', compact_metadata: { trigger: 'manual', pre_tokens: 90_000, post_tokens: 3000 } });
  result({ result: '' });
  log({ event: 'end', compact: true, configDir: basename(configDir), end: Date.now(), start });
  process.exit(0);
}

const sayOf = (text) => text.match(/SAY:([\s\S]*?)(?:END_SAY|$)/)?.[1].trim() ?? 'Hello world';

// The CLI's turn on a background task's end: no tasks left, a new turn, a result with an `origin`.
function notificationTurn(text, index) {
  const top = { parent_tool_use_id: null };
  out({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
  out({ type: 'system', subtype: 'init', cwd: process.cwd(), model: opt('--model'), ...fastState });
  out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text }] }, ...top });
  result({ result: text, total_cost_usd: 0.001 * (index + 1), origin: { kind: 'task-notification', producer: 'session-task', runId: 'bg1' } });
}

// One turn for these messages. Returns false when the process should exit.
async function runTurn(items, index) {
  if (streamMode && turnsStarted > 0) await sleep(100);
  turnsStarted++;
  if (items[0].notification) {
    notificationTurn(items[0].text, index);
    return true;
  }
  const texts = items.map((i) => i.text);
  const prompt = texts.join('\n');
  fastOn = JSON.parse(opt('--settings') ?? '{}').fastMode === true && prompt.includes('FAST_OK');
  fastState = { fast_mode_state: fastOn ? 'on' : 'off', fast_mode_disabled_reason: fastOn ? null : 'extra_usage_disabled' };
  if (streamMode) log({ event: 'turn', index, prompt, texts, at: Date.now() });
  appendFileSync(transcript, `${JSON.stringify({ type: 'user', prompt })}\n`);
  const ctxTokens = prompt.match(/CTX:(\d+)/)?.[1];
  if (ctxTokens) {
    const timestamp = new Date(Date.now() - Number(prompt.match(/CTX_AGO:(\d+)/)?.[1] ?? 0) * 60_000).toISOString();
    appendFileSync(transcript, `${JSON.stringify({ type: 'assistant', timestamp, message: { model: opt('--model'), usage: { input_tokens: 10, cache_read_input_tokens: Number(ctxTokens) - 10, cache_creation_input_tokens: 0 } } })}\n`);
  }
  out({ type: 'system', subtype: 'init', cwd: process.cwd(), model: opt('--model'), ...fastState });
  if (streamMode && replay) {
    if (prompt.includes('STRAY_REPLAY')) out({ type: 'user', message: { role: 'user', content: [{ type: 'text', text: 'note' }] }, uuid: 'not-ours', isReplay: true, parent_tool_use_id: null });
    replayEvent(items);
  }

  // GAUGE:<utilisation>: report the plan gauge (an allowed rate_limit_event) like the real CLI does.
  const gauge = prompt.match(/GAUGE:([\d.]+)/)?.[1];
  if (gauge) {
    const resetsAt = Math.floor(Date.now() / 1000) + 3600;
    out({ type: 'rate_limit_event', rate_limit_info: { status: 'allowed', resetsAt, rateLimitType: 'five_hour', unifiedWindows: { five_hour: { utilization: Number(gauge), resetsAt } } } });
  }
  const limitOn = prompt.match(/LIMIT_ON:(\S+)/)?.[1];
  if (limitOn && limitOn === basename(configDir)) {
    out({ type: 'rate_limit_event', rate_limit_info: { status: 'rejected', resetsAt: Math.floor(Date.now() / 1000) + 3600, rateLimitType: 'five_hour' } });
    out({ type: 'assistant', message: { model: '<synthetic>', role: 'assistant', content: [{ type: 'text', text: "You've hit your limit · resets 5pm" }] }, parent_tool_use_id: null });
    result({ is_error: true, result: "You've hit your limit · resets 5pm", api_error_status: 429 });
    if (!streamMode) log({ event: 'end', configDir: basename(configDir), end: Date.now(), start });
    return streamMode;
  }
  const stderrText = prompt.match(/STDERR:(\S+)/)?.[1]; // a line on stderr (underscores are spaces), e.g. from an MCP server
  if (stderrText) process.stderr.write(`${stderrText.replace(/_/g, ' ')}\n`);
  const authOn = prompt.match(/AUTH_FAIL_ON:(\S+)/)?.[1];
  if ((authOn && authOn === basename(configDir)) || loginDead) {
    const text = DEAD_TEXT;
    out({ type: 'assistant', message: { model: '<synthetic>', role: 'assistant', content: [{ type: 'text', text }] }, parent_tool_use_id: null });
    result({ is_error: true, result: text });
    if (!streamMode) log({ event: 'end', configDir: basename(configDir), end: Date.now(), start });
    return streamMode;
  }
  if (prompt.includes('CRASH')) {
    // (with BG_WAIT: a subagent is running when the turn fails)
    if (/BG_WAIT:/.test(prompt)) out({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'bg1', task_type: 'local_agent', description: (prompt.match(/BG_DESC:(\S+)/)?.[1] ?? 'Probe_task').replace(/_/g, ' ') }] });
    await sleep(Number(prompt.match(/SLEEP:(\d+)/)?.[1] ?? 0)); // (messages written meanwhile stay unread)
    result({ is_error: true, result: 'Something broke' });
    return streamMode;
  }

  const pidFile = prompt.match(/CHILD_PID:(\S+)/)?.[1];
  if (pidFile) {
    const child = spawn('sleep', ['60'], { stdio: 'ignore' });
    writeFileSync(pidFile, String(child.pid));
  }
  const wait = Number(prompt.match(/SLEEP:(\d+)/)?.[1] ?? 0);

  // A tool call, then the reply streamed in two deltas.
  const top = { parent_tool_use_id: null };
  if (prompt.includes('NARRATE')) {
    // Text before the tool call: becomes its own assistant message in the app.
    const note = 'Reading the reports.';
    out({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }, ...top });
    out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: note } }, ...top });
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: note }] }, ...top });
    out({ type: 'stream_event', event: { type: 'content_block_stop', index: 0 }, ...top });
  }
  out({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'tool_use', name: 'Bash', input: {} } }, ...top });
  out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'tool_use', id: 't1', name: 'Bash', input: { command: 'ls -la', description: 'List' } }] }, ...top });
  out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 't1', content: 'ok' }] }, ...top });
  // Subagent chatter must be ignored.
  out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'SUBAGENT' } }, parent_tool_use_id: 't1' });
  const history = existsSync(transcript) ? readFileSync(transcript, 'utf8') : '';
  const bgTypeOf = (text, fallback) => text.match(/BG_TYPE:(local_agent|local_bash)/)?.[1] ?? fallback;
  if (prompt.includes('BG_ANNOUNCE')) out({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'bg1', task_type: bgTypeOf(prompt, 'local_bash') }] });
  // BG_WAIT / BG_CEILING: a background task the process keeps running after its reply (see the header).
  const bgSource = history.includes('BG_CEILING_ALWAYS') ? history : prompt;
  const bgWait = prompt.match(/BG_WAIT:(\d+)/)?.[1];
  const bgCeiling = bgSource.match(/BG_CEILING:(\d+)/)?.[1];
  const bgDesc = (bgSource.match(/BG_DESC:(\S+)/)?.[1] ?? 'Probe_task').replace(/_/g, ' ');
  const bgType = bgTypeOf(bgSource, 'local_agent');
  if (bgWait !== undefined || bgCeiling !== undefined) out({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'bg1', task_type: bgType, description: bgDesc }] });
  const helperDefs = (prompt.match(/HELPERS:(\S+)/)?.[1] ?? '')
    .split(',')
    .filter(Boolean)
    .map((part, n) => {
      const [mode, desc, gate] = part.split('~');
      return { mode, desc: desc.replace(/_/g, ' '), gate, id: `toolu_h${n}`, task: `task_h${n}`, ended: false };
    });
  const helperTask = (h) => ({ task_id: h.task, run_id: `run-${h.task}`, task_type: 'local_agent', subagent_type: 'general-purpose', description: h.desc, start_time: Date.now() });
  const helperList = () => out({ type: 'system', subtype: 'background_tasks_changed', tasks: helperDefs.filter((d) => d.mode === 'bg' && d.started && !d.ended).map(helperTask) });
  for (const h of helperDefs) {
    const bg = h.mode === 'bg';
    h.started = true;
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'tool_use', id: h.id, name: 'Agent', input: { description: h.desc, prompt: 'work', run_in_background: bg }, caller: { type: 'direct' } }] }, ...top });
    if (bg) helperList();
    out({ type: 'system', subtype: 'task_started', task_id: h.task, run_id: `run-${h.task}`, tool_use_id: h.id, description: h.desc, subagent_type: 'general-purpose', is_backgrounded: bg, spawn_depth: 1, task_type: 'local_agent', prompt: 'work' });
    out({ type: 'user', message: { role: 'user', content: [{ type: 'text', text: 'work' }] }, parent_tool_use_id: h.id, agent_id: h.task });
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: 'subagent chatter' }] }, parent_tool_use_id: h.id });
    out({ type: 'system', subtype: 'task_started', task_id: `${h.task}_sub`, tool_use_id: `${h.id}_sub`, description: 'inner shell', is_backgrounded: false, owned_by_subagent: true, parent_task_id: h.task, task_type: 'local_bash' });
    if (bg) {
      out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: h.id, content: [{ type: 'text', text: `Async agent launched successfully.\nagentId: ${h.task}` }] }] }, parent_tool_use_id: null });
    } else {
      while (!existsSync(h.gate)) await sleep(10);
      const failed = prompt.includes('HELPER_FAIL');
      out({ type: 'system', subtype: 'task_notification', task_id: h.task, tool_use_id: h.id, status: failed ? 'failed' : 'completed', summary: 'ok' });
      out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: h.id, content: [{ type: 'text', text: 'report' }], ...(failed ? { is_error: true } : {}) }] }, parent_tool_use_id: null });
    }
  }
  const narrated = Number(prompt.match(/NARRATE_RATE_LIMIT:(\d+)/)?.[1] ?? 0);
  if (narrated) {
    // The bot itself says it hit an API rate limit (ordinary assistant text, not the CLI's notice) and waits.
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: 'Hit the GitHub API rate limit; waiting two minutes' }] }, ...top });
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'tool_use', id: 'nr1', name: 'Bash', input: { command: 'sleep 120', description: 'Wait' } }] }, ...top });
    await sleep(narrated);
  }
  const limitText = prompt.match(/LIMIT_TEXT_ON:(\S+)/)?.[1];
  if (limitText && limitText === basename(configDir)) {
    // The CLI printed its limit notice as ordinary assistant text, then hung with background work holding it open.
    out({ type: 'assistant', message: { model: '<synthetic>', role: 'assistant', content: [{ type: 'text', text: "You've hit your session limit · resets 9pm (UTC)" }] }, error: 'rate_limit', isApiErrorMessage: true, ...top });
    if (prompt.includes('LIMIT_RESULT')) {
      // ...and the turn's own result is an error carrying the same notice; the process stays alive after it.
      result({ is_error: true, result: "You've hit your session limit · resets 9pm (UTC)", api_error_status: 429 });
    }
    const subagent = Number(prompt.match(/SUBAGENT_WORK:(\d+)/)?.[1] ?? 0);
    if (!subagent) {
      setInterval(() => {}, 1000);
      await new Promise(() => {});
    }
    for (const until = Date.now() + subagent; Date.now() < until; await sleep(50)) {
      out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'working' } }, parent_tool_use_id: 't1' });
    }
  }
  if (/\bHANG(_ALWAYS)?\b/.test(prompt) || history.includes('HANG_ALWAYS')) {
    setInterval(() => {}, 1000); // alive and silent
    await new Promise(() => {});
  }
  if (/\bWAITLOOP(_ALWAYS)?\b/.test(prompt) || history.includes('WAITLOOP_ALWAYS')) {
    const changing = prompt.includes('WAITCHANGE'); // each wait call's output differs from the last one's: a build log that moves
    const limit = Number(prompt.match(/WAITLOOP_MS:(\d+)/)?.[1] ?? 0); // 0: forever
    for (let n = 1, until = Date.now() + limit; !limit || Date.now() < until; n++) {
      out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'tool_use', id: `w${n}`, name: 'Bash', input: { command: 'sleep 60', description: 'Wait' } }] }, ...top });
      out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: `w${n}`, content: changing ? `step ${n} of the build` : 'ok' }] }, ...top });
      await sleep(50);
    }
  }
  const steady = Number(prompt.match(/STEADY:(\d+)/)?.[1] ?? 0);
  for (let n = 1, until = Date.now() + steady; Date.now() < until; n++) {
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'tool_use', id: `s${n}`, name: 'Read', input: { file_path: '/tmp/x' } }] }, ...top });
    out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: `s${n}`, content: 'ok' }] }, ...top });
    await sleep(50);
  }
  const bgFile = Number(prompt.match(/BG_FILE:(\d+)/)?.[1] ?? 0);
  if (bgFile) {
    const dir = join(process.env.PINGU_TASKS_TMP, process.cwd().replace(/[^a-zA-Z0-9]/g, '-'), sessionId, 'tasks');
    mkdirSync(dir, { recursive: true });
    for (const until = Date.now() + bgFile; Date.now() < until; await sleep(50)) appendFileSync(join(dir, 'build.output'), 'still building\n');
  }
  if (wait) await sleep(wait);
  const gate = prompt.replace(/^Report from [^\n]*\n/gm, '').match(/GATE:(\S+)/)?.[1];
  while (gate && !existsSync(gate)) await sleep(10);
  if (prompt.includes('DIE_MIDTURN')) process.exit(2);
  if (prompt.includes('BGTASK')) out({ type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'bg1', task_type: bgTypeOf(prompt, 'local_bash') }] });
  if (prompt.includes('BGDONE')) {
    out({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
    if (noticeScheduled) { clearTimeout(noticeTimer); noticeScheduled = false; wake?.(); } // the task ended with no notification turn
  }

  if (streamMode && prompt.includes('INTERIM') && !eof) {
    const interim = 'Started subagents, waiting for them.';
    out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: interim }] }, ...top });
    result({ result: interim, total_cost_usd: 0.001 * (index + 1) });
    await sleep(150);
  }
  const replies = texts.map(sayOf);
  if (streamMode && prompt.includes('INTERJECT') && waiting.length) {
    // The tool boundary: pick up whatever arrived meanwhile and answer it in this turn.
    const picked = waiting.splice(0);
    if (replay) replayEvent(picked);
    replies.push(...picked.map((i) => sayOf(i.text)));
  }
  const reply = replies.join('\n');
  const final = prompt.match(/FINAL:(.*?) SAY:/)?.[1]; // the result's text when it differs from what streamed
  const half = Math.ceil(reply.length / 2);
  out({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }, ...top });
  out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: reply.slice(0, half) } }, ...top });
  await sleep(20);
  out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: reply.slice(half) } }, ...top });
  out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: reply }] }, ...top });
  out({ type: 'stream_event', event: { type: 'content_block_stop', index: 0 }, ...top });
  const hookWord = prompt.match(/HOOK_FIX:(\S+)/)?.[1];
  const hookEnd = hookWord === 'ERROR' || hookWord === 'EMPTY' ? hookWord : undefined;
  const fixed = hookWord === undefined || hookEnd ? undefined : ['NO_REPLY', 'NEEDS_OWNER'].includes(hookWord) ? hookWord : hookWord.replace(/_/g, ' ');
  if (hookWord) {
    out({ type: 'user', message: { role: 'user', content: [{ type: 'text', text: 'Stop hook feedback:\nreply-check: fix before this run ends (no-reply-mixed, utc-time):\n- fix it' }] }, parent_tool_use_id: null, isSynthetic: true });
    if (fixed) {
      out({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }, ...top });
      out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: fixed } }, ...top });
      out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: fixed }] }, ...top });
      out({ type: 'stream_event', event: { type: 'content_block_stop', index: 0 }, ...top });
    }
  }
  if (hookEnd === 'ERROR') result({ is_error: true, result: 'Something broke' });
  else if (hookEnd === 'EMPTY') result({ result: '', total_cost_usd: 0.001 * (index + 1) });
  else result({ result: fixed ?? final ?? reply, total_cost_usd: 0.001 * (index + 1) }); // cumulative for the process, like the real CLI
  // BG_SUBAGENT_CHATTER: a running subagent speaks after the reply (the real CLI streams these with parent_tool_use_id set)
  if (bgWait !== undefined && prompt.includes('BG_SUBAGENT_CHATTER')) out({ type: 'assistant', message: { model: opt('--model'), role: 'assistant', content: [{ type: 'text', text: 'subagent working' }] }, parent_tool_use_id: 't1' });
  if (bgWait !== undefined) {
    const bgReply = prompt.match(/BG_REPLY:(\S+)/)?.[1] ?? 'GOT_SUBAGENT_FINISHED';
    const text = bgReply === 'NO_REPLY' ? bgReply : bgReply.replace(/_/g, ' '); // NO_REPLY stays literal
    if (!streamMode) {
      await sleep(Number(bgWait));
      notificationTurn(text, index);
    } else {
      noticeScheduled = true;
      noticeTimer = setTimeout(() => {
        noticeScheduled = false;
        if (prompt.includes('BG_QUIET')) {
          out({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
          // BG_NOISE: events that are not a turn (the real CLI prints these between turns) keep coming
          if (prompt.includes('BG_NOISE')) setInterval(() => out({ type: 'rate_limit_event', rate_limit_info: { status: 'allowed' } }), 50).unref();
        }
        else notice = { notification: true, text };
        wake?.();
      }, Number(bgWait));
    }
  }
  const bgHelpers = helperDefs.filter((h) => h.mode === 'bg');
  if (bgHelpers.length) {
    noticeScheduled = true;
    const text = (prompt.match(/BG_REPLY:(\S+)/)?.[1] ?? 'GOT_SUBAGENT_FINISHED').replace(/_/g, ' ');
    const watcher = setInterval(() => {
      for (const h of bgHelpers) {
        if (h.ended || !existsSync(h.gate)) continue;
        h.ended = true;
        out({ type: 'system', subtype: 'task_updated', task_id: h.task, patch: { status: 'completed', end_time: Date.now() } });
        out({ type: 'system', subtype: 'task_notification', task_id: h.task, tool_use_id: h.id, status: 'completed', summary: 'done' });
        helperList();
      }
      if (bgHelpers.every((h) => h.ended)) {
        clearInterval(watcher);
        noticeScheduled = false;
        notice = { notification: true, text };
        wake?.();
      }
    }, 20);
  }
  if (bgCeiling !== undefined) {
    setTimeout(() => {
      process.stderr.write(`Background tasks still running 20s after the last turn (${bgType === 'local_agent' ? 'subagent' : 'shell'} "${bgDesc}"); stopping them. Set CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0 to wait indefinitely.\n`);
      out({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
      log({ event: 'end', configDir: basename(configDir), end: Date.now(), start, ceiling: true });
      process.exit(0);
    }, Number(bgCeiling));
  }
  if (/\bHANG_AFTER_RESULT\b/.test(prompt)) {
    setInterval(() => {}, 1000); // the result is out, but the process stays up (background work): never exits by itself
    await new Promise(() => {});
  }
  return true;
}

let turns = 0;
for (let items = firstItems; items; items = streamMode ? await nextTurn() : null) {
  if (!(await runTurn(items, turns++))) process.exit(1);
}
log({ event: 'end', configDir: basename(configDir), end: Date.now(), start });
