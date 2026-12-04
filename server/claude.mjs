// Runs the real `claude` CLI and turns its stream-json output into events.
import { spawn } from 'node:child_process';
import { relative } from 'node:path';

// Credentials or nesting markers that must not leak into bot runs: bots use the
// subscription login in their CLAUDE_CONFIG_DIR and nothing else.
const STRIP_ENV = ['ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_OAUTH_TOKEN', 'CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR', 'CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT', 'CLAUDE_CONFIG_DIR'];

export function cleanEnv(base, extra) {
  const env = { ...base };
  for (const key of STRIP_ENV) delete env[key];
  return { ...env, ...extra };
}

// One user turn as a line for `--input-format stream-json`.
// `uuid` tags the message; with --replay-user-messages the CLI echoes it back when it reads the message.
export function userLine(text, uuid) {
  return `${JSON.stringify({ type: 'user', ...(uuid ? { uuid } : {}), message: { role: 'user', content: [{ type: 'text', text }] } })}\n`;
}

// A setup-token seat's token reaches the CLI over an inherited descriptor, never the environment. claude 2.1.299 (checked in
// the binary): with CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR=<n> and descriptor <n> a socket, it reads the token up to the
// first newline, closes the descriptor and deletes the variable, so the bot's Bash tool and other child processes inherit
// neither (CLAUDE_CODE_OAUTH_TOKEN would sit in their environment: the CLI scrubs it from subprocesses only when
// CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1, which needs bubblewrap). Node's 'pipe' stdio is a socketpair on Linux, so a fourth
// 'pipe' entry is that socket (child fd 3). The token is written once and the stream ended; it is never kept or logged.
export const TOKEN_FD = 3;
const TOKEN_TEXT = /sk-ant-oat[A-Za-z0-9_-]*/g;
const STDERR_RAW_KEEP = 6000; // more than the 4000 kept: redaction shrinks the text, and a cut token (500 characters at most) is dropped below
// A token whole or cut at the front of the kept tail (its prefix lost) leaves no fragment: redact the whole ones, and when the
// tail was cut drop a leading run of token characters (the possible rest of one).
export function redactTokens(text, cut = false) {
  const redacted = text.replace(TOKEN_TEXT, '<token>');
  return cut ? redacted.replace(/^[A-Za-z0-9_-]*/, '') : redacted;
}

// Spawns claude in its own process group. onEvent gets each parsed JSON line.
// With `live`, the prompt goes in as the first stream-json user line and stdin stays open:
// write(text) adds another user message (false once input has ended) and endInput() sends EOF.
// Returns { done: Promise<{code, signal, result, stderr, timedOut, killed}>, kill(), write(), endInput() }.
// oauthToken (a setup-token seat's token) is handed over the inherited descriptor TOKEN_FD, see above; never put in env.
export function startClaude({ bin, args, cwd, env, prompt, uuid, live = false, timeoutMs, onEvent, oauthToken }) {
  const withToken = typeof oauthToken === 'string' && oauthToken.length > 0;
  const childEnv = withToken ? { ...env, CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR: String(TOKEN_FD) } : env;
  const stdio = [prompt === null ? 'ignore' : 'pipe', 'pipe', 'pipe', ...(withToken ? ['pipe'] : [])]; // prompt null: stdin is /dev/null (the prompt is in args)
  const child = spawn(bin, args, { cwd, env: childEnv, detached: true, stdio });
  if (withToken) {
    child.stdio[TOKEN_FD].on('error', () => {});
    child.stdio[TOKEN_FD].end(`${oauthToken}\n`);
  }
  let result;
  let stderr = '';
  let stderrCut = false; // the raw tail starts mid-text
  let buffer = '';
  let timedOut = false;
  let killed = false;
  let killTimer;

  const killGroup = () => {
    if (child.exitCode !== null || child.signalCode !== null) return;
    try {
      process.kill(-child.pid, 'SIGTERM');
    } catch {}
    killTimer = setTimeout(() => {
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch {}
    }, 5000);
    killTimer.unref();
  };

  const handleLine = (line) => {
    if (!line.trim()) return;
    let event;
    try {
      event = JSON.parse(line);
    } catch {
      return;
    }
    if (event.type === 'result') result = event;
    try {
      onEvent?.(event);
    } catch (error) {
      console.error('pingu: stream handler error', error);
    }
  };

  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    buffer += chunk;
    let index;
    while ((index = buffer.indexOf('\n')) >= 0) {
      handleLine(buffer.slice(0, index));
      buffer = buffer.slice(index + 1);
    }
  });
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    stderr += chunk;
    if (stderr.length > STDERR_RAW_KEEP) {
      stderr = stderr.slice(-STDERR_RAW_KEEP);
      stderrCut = true;
    } // raw: a token split across chunks is only whole here, redacted once in settle()
  });
  child.stdin?.on('error', () => {});
  let inputOpen = live && prompt !== null;
  if (prompt === null) {
    // nothing to write
  } else if (live) child.stdin.write(userLine(prompt, uuid));
  else child.stdin.end(prompt);

  const timer = setTimeout(() => {
    timedOut = true;
    killGroup();
  }, timeoutMs);

  const done = new Promise((resolve) => {
    let settled = false;
    const settle = (code, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      clearTimeout(killTimer);
      if (buffer) handleLine(buffer);
      // Leftovers in the group (background shells) go too.
      if (child.pid) {
        try {
          process.kill(-child.pid, 'SIGKILL');
        } catch {}
      }
      resolve({ code, signal, result, stderr: redactTokens(stderr, stderrCut).trim().slice(-4000), timedOut, killed });
    };
    child.on('error', (error) => {
      stderr += `\n${error.message}`;
      if (!child.pid) settle(-1, null); // failed to spawn: no 'close' is coming
    });
    child.on('close', settle);
  });

  return {
    pid: child.pid,
    done,
    kill() {
      killed = true;
      killGroup();
    },
    write(text, uuid) {
      if (!inputOpen || child.exitCode !== null || child.signalCode !== null || !child.stdin.writable) return false;
      child.stdin.write(userLine(text, uuid));
      return true;
    },
    endInput() {
      if (!inputOpen) return;
      inputOpen = false;
      child.stdin.end();
    },
  };
}

const short = (text, n = 120) => {
  const line = String(text ?? '').replace(/\s+/g, ' ').trim();
  return line.length > n ? `${line.slice(0, n - 1)}…` : line;
};

export function summarizeTool(name, input = {}, cwd = '') {
  const path = (p) => {
    if (!p) return '';
    const rel = cwd ? relative(cwd, p) : p;
    return rel && !rel.startsWith('..') ? rel : p;
  };
  switch (name) {
    case 'Bash':
      return `Bash: ${short(input.command)}`;
    case 'Read':
    case 'Write':
    case 'Edit':
    case 'MultiEdit':
      return `${name} ${path(input.file_path)}`;
    case 'NotebookEdit':
      return `NotebookEdit ${path(input.notebook_path)}`;
    case 'Glob':
    case 'Grep':
      return `${name}: ${short(input.pattern)}${input.path ? ` in ${path(input.path)}` : ''}`;
    case 'Agent':
    case 'Task':
      return `Agent: ${short(input.description ?? input.prompt)}`;
    case 'WebFetch':
      return `WebFetch: ${short(input.url)}`;
    case 'WebSearch':
      return `WebSearch: ${short(input.query)}`;
    case 'Skill':
      return `Skill: ${short(input.skill ?? input.command)}`;
    case 'TodoWrite':
      return 'Updated the to-do list';
    default: {
      const label = name.startsWith('mcp__') ? name.slice(5).replace('__', ': ') : name;
      const first = Object.values(input).find((v) => typeof v === 'string' && v.trim());
      return first ? `${label} ${short(first, 80)}` : label;
    }
  }
}

// Turns stream-json events into Pingu messages through callbacks:
//   textStart() -> id, textDelta(id, text), textComplete(id, text), activity(name, summary)
// Only top-level events count; subagent traffic (parent_tool_use_id set) is skipped.
export class StreamTranslator {
  constructor({ cwd, onTextStart, onTextDelta, onTextComplete, onActivity, onRateLimit, onReplyRejected }) {
    Object.assign(this, { cwd, onTextStart, onTextDelta, onTextComplete, onActivity, onRateLimit, onReplyRejected });
    this.open = null; // { id, text } for the text block being streamed
    this.buffer = ''; // leading whitespace not yet shown
    this.last = null; // { id, text } for the latest assistant text with no tool use after it
    this.activityIds = []; // ids of the activity messages this turn produced (see resetTurn)
    this.assistantIds = []; // ids of the assistant messages this turn opened, in-between text included
    this.rejected = null;
    this.replyCheckNotes = [];
    this.rateLimit = null; // rate_limit_info when the CLI reports a rejection
    this.synthetic = ''; // CLI-generated error text (e.g. usage limit), never shown as a reply
    this.fastMode = null; // { state, reason } from the init event
  }

  handle(event) {
    // The plan gauge is per account, so a subagent's rate_limit_event counts too.
    if (event.type === 'rate_limit_event' && event.rate_limit_info) this.onRateLimit?.(event.rate_limit_info);
    if (event.parent_tool_use_id) return;
    if (event.type === 'system' && event.subtype === 'init' && event.fast_mode_state !== undefined) {
      this.fastMode = { state: event.fast_mode_state, reason: event.fast_mode_disabled_reason ?? null };
      return;
    }
    if (event.type === 'rate_limit_event') {
      if (event.rate_limit_info?.status === 'rejected') this.rateLimit = event.rate_limit_info;
      return;
    }
    if (event.type === 'stream_event') {
      const e = event.event ?? {};
      if (e.type === 'content_block_start' && e.content_block?.type === 'text') this.buffer = '';
      if (e.type === 'content_block_delta' && e.delta?.type === 'text_delta') this.delta(e.delta.text ?? '');
      return;
    }
    if (event.type === 'user' && !event.isReplay) {
      const content = event.message?.content;
      const text = typeof content === 'string' ? content : Array.isArray(content) ? content.filter((b) => b?.type === 'text').map((b) => b.text).join('\n') : '';
      if (text.startsWith('Stop hook feedback:') && text.includes('reply-check:')) {
        this.finishOpen();
        this.onReplyRejected?.(this.last?.id, text, this.last?.text);
        this.last = null;
      }
      return;
    }
    if (event.type === 'assistant') {
      const message = event.message ?? {};
      const blocks = Array.isArray(message.content) ? message.content : [];
      if (message.model === '<synthetic>' || event.error) {
        this.synthetic = blocks.filter((b) => b.type === 'text').map((b) => b.text).join('\n') || String(event.error ?? '');
        this.discardOpen();
        return;
      }
      for (const block of blocks) {
        if (block.type === 'text') this.complete(block.text ?? '');
        if (block.type === 'tool_use') {
          this.finishOpen();
          this.last = null;
          this.onActivity(block.name, summarizeTool(block.name, block.input, this.cwd));
        }
      }
    }
  }

  delta(text) {
    if (!this.open) {
      this.buffer += text;
      if (!this.buffer.trim()) return;
      this.open = { id: this.onTextStart(), text: '' };
      text = this.buffer.replace(/^\s+/, '');
      this.buffer = '';
    }
    this.open.text += text;
    this.onTextDelta(this.open.id, text);
  }

  complete(text) {
    this.buffer = '';
    if (!this.open) {
      if (!text.trim()) return;
      this.open = { id: this.onTextStart(), text: '' };
    }
    const id = this.open.id;
    this.open = null;
    this.last = { id, text: text.trim() };
    this.onTextComplete(id, text.trim());
  }

  // Closes a block that never got its full `assistant` event (run killed mid-stream).
  finishOpen() {
    if (!this.open) return;
    const { id, text } = this.open;
    this.open = null;
    this.last = { id, text: text.trim() };
    this.onTextComplete(id, text.trim());
  }

  // Between turns of one long-lived process: close any open block and forget the last reply's state.
  resetTurn() {
    this.finishOpen();
    this.last = null;
    this.rateLimit = null;
    this.synthetic = '';
    this.activityIds = [];
    this.assistantIds = [];
    this.rejected = null;
    this.replyCheckNotes = [];
  }

  discardOpen() {
    this.finishOpen();
    this.last = null;
  }

  liveText(id) {
    return this.open?.id === id ? this.open.text : undefined;
  }
}
