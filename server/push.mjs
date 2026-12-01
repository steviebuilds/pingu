// Apple push notifications: a token-auth APNs sender over node:http2 and the rules for
// when the server pushes (see API.md, "Push notifications").
import { createPrivateKey, sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { connect } from 'node:http2';
import { expandHome } from './accounts.mjs';
import { isAlarm, isChildThread } from './runner.mjs';
import { openQuestionsOf, truncate } from './watch.mjs';

const log = (...args) => console.log('pingu:', ...args);
const TOKEN_TTL_MS = 50 * 60 * 1000;
const ENV_HOST = { production: 'production', development: 'sandbox' };
const tail = (token) => `…${String(token).slice(-6)}`;

// Markdown to one plain line, cut at a word boundary.
export function plainText(markdown, max = 180) {
  const text = String(markdown ?? '')
    .replace(/^\s*```.*$/gm, ' ')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^\s{0,3}#{1,6}\s+/gm, '')
    .replace(/^\s*>\s?/gm, '')
    .replace(/^\s*[-*+]\s+/gm, '')
    .replace(/^\s*\|?[\s:|-]*-[\s:|-]*\|?\s*$/gm, ' ')
    .replace(/\|/g, ' ')
    .replace(/\*\*|__|~~|`/g, '')
    .replace(/(^|[\s(])[*_]([^*_\s][^*_]*?)[*_](?=[\s).,!?:;]|$)/g, '$1$2')
    .replace(/<[^>]+>/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (text.length <= max) return text;
  const cut = text.slice(0, max - 1);
  const space = cut.lastIndexOf(' ');
  return `${(space > max * 0.6 ? cut.slice(0, space) : cut).replace(/[\s.,;:]+$/, '')}…`;
}

// A question card as the push carries it: no context, title cut to 300 and option text to 200 characters
// (whole characters: an emoji is never split), reason only on the recommended option.
export const pushQuestion = (card) => ({
  id: card.id,
  title: truncate(card.title, 300),
  options: (card.options ?? []).map((o, i) => ({
    index: o.index ?? i,
    text: truncate(o.text, 200),
    recommended: o.recommended === true,
    ...(o.recommended === true && o.reason ? { reason: truncate(o.reason, 200) } : {}),
  })),
});

// APNs refuses payloads over 4096 bytes, and multi-byte text (CJK, emoji) can add up even within the character
// limits. Shortens, in this order, until the payload is under PUSH_SOFT_BYTES: option reasons are dropped, option
// text cut to 80 characters, the question title to 120, the alert subtitle to 60, the alert title to 60 (alarm
// threads use the thread title), the alert body to 120, option text to 30. If it is still over PUSH_HARD_BYTES (4096)
// the question is dropped altogether (q, qCount, mutable-content and category), so the alert still goes out as plain text.
const PUSH_SOFT_BYTES = 3900;
const PUSH_HARD_BYTES = 4096;
export function fitPayload(payload) {
  const size = () => Buffer.byteLength(JSON.stringify(payload));
  const { alert } = payload.aps;
  const steps = [
    () => payload.q.options.forEach((o) => delete o.reason),
    () => payload.q.options.forEach((o) => (o.text = truncate(o.text, 80))),
    () => (payload.q.title = truncate(payload.q.title, 120)),
    () => (alert.subtitle = truncate(alert.subtitle, 60)),
    () => (alert.title = truncate(alert.title, 60)),
    () => (alert.body = truncate(alert.body, 120)),
    () => payload.q.options.forEach((o) => (o.text = truncate(o.text, 30))),
  ];
  for (const step of steps) {
    if (size() <= PUSH_SOFT_BYTES) break;
    step();
  }
  if (size() > PUSH_HARD_BYTES) {
    delete payload.q;
    delete payload.qCount;
    delete payload.aps['mutable-content'];
    delete payload.aps.category;
  }
  return payload;
}

export class Apns {
  constructor({ keyPath, keyId, teamId, hosts }) {
    this.keyPath = keyPath ? expandHome(keyPath) : '';
    Object.assign(this, { keyId, teamId, hosts });
    this.sessions = new Map();
    this.key = undefined; // undefined = not loaded yet, null = not configured
    this.jwt = null;
  }

  // Loads the key once. Logs "APNs not configured" once when anything is missing.
  get ready() {
    if (this.key === undefined) {
      this.key = null;
      if (!this.keyPath || !this.keyId || !this.teamId) {
        log('APNs not configured (set PINGU_APNS_KEY_PATH, PINGU_APNS_KEY_ID, PINGU_APNS_TEAM_ID); push is off');
      } else {
        try {
          this.key = createPrivateKey(readFileSync(this.keyPath));
          log('APNs ready');
        } catch {
          log('APNs not configured: the key file is missing or unreadable; push is off');
        }
      }
    }
    return Boolean(this.key);
  }

  // ES256 provider token, reused for 50 minutes (Apple allows 20-60).
  token(force = false) {
    if (!force && this.jwt && Date.now() - this.jwt.at < TOKEN_TTL_MS) return this.jwt.value;
    const part = (obj) => Buffer.from(JSON.stringify(obj)).toString('base64url');
    const unsigned = `${part({ alg: 'ES256', kid: this.keyId })}.${part({ iss: this.teamId, iat: Math.floor(Date.now() / 1000) })}`;
    const signature = sign('sha256', Buffer.from(unsigned), { key: this.key, dsaEncoding: 'ieee-p1363' }).toString('base64url');
    this.jwt = { value: `${unsigned}.${signature}`, at: Date.now() };
    return this.jwt.value;
  }

  session(origin) {
    const existing = this.sessions.get(origin);
    if (existing && !existing.closed && !existing.destroyed) return existing;
    const session = connect(origin);
    const forget = () => this.sessions.get(origin) === session && this.sessions.delete(origin);
    session.on('error', forget);
    session.on('goaway', forget);
    session.on('close', forget);
    session.setTimeout(10 * 60_000, () => session.close());
    this.sessions.set(origin, session);
    return session;
  }

  post(origin, path, headers, body) {
    return new Promise((resolve) => {
      let done = false;
      const finish = (status, data = '') => {
        if (done) return;
        done = true;
        let reason;
        try {
          reason = JSON.parse(data).reason;
        } catch {}
        resolve({ status, reason });
      };
      let req;
      try {
        req = this.session(origin).request({ ':method': 'POST', ':path': path, 'content-type': 'application/json', ...headers });
      } catch (error) {
        return finish(0, JSON.stringify({ reason: error.code ?? error.message }));
      }
      let status = 0;
      let data = '';
      req.setEncoding('utf8');
      req.on('response', (h) => (status = h[':status']));
      req.on('data', (chunk) => (data += chunk));
      req.on('end', () => finish(status, data));
      req.on('error', (error) => finish(0, JSON.stringify({ reason: error.code ?? 'NetworkError' })));
      req.on('close', () => finish(status || 0, data || JSON.stringify({ reason: 'StreamClosed' })));
      req.setTimeout(15_000, () => req.close());
      req.end(body);
    });
  }

  // Sends one notification. Tries the device's known environment first, then the other one
  // on BadDeviceToken. Returns { status, reason, environment } (environment = where it worked).
  async send(device, payload, { collapseId, badgeOnly = false } = {}) {
    const order = device.environment === 'development' ? ['development', 'production'] : ['production', 'development'];
    const body = JSON.stringify(payload);
    let result;
    for (const environment of order) {
      const headers = {
        'apns-topic': device.bundleId,
        'apns-push-type': 'alert',
        'apns-priority': badgeOnly ? '5' : '10',
        // Badge-only updates aren't stored for offline devices, so they can't displace a stored alert.
        'apns-expiration': badgeOnly ? '0' : String(Math.floor(Date.now() / 1000) + 24 * 3600),
        ...(collapseId ? { 'apns-collapse-id': collapseId } : {}),
      };
      const origin = this.hosts[ENV_HOST[environment]];
      const path = `/3/device/${device.token}`;
      result = await this.post(origin, path, { ...headers, authorization: `bearer ${this.token()}` }, body);
      if (result.status === 403 && result.reason === 'ExpiredProviderToken') {
        result = await this.post(origin, path, { ...headers, authorization: `bearer ${this.token(true)}` }, body);
      }
      result.environment = environment;
      if (!(result.status === 400 && result.reason === 'BadDeviceToken')) break;
    }
    return result;
  }

  close() {
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
  }
}

export class Notifier {
  constructor({ config, store, bus, loadBots }) {
    Object.assign(this, { store, bus, loadBots });
    this.apns = new Apns(config.apns ?? {});
    this.pushDelayMs = config.pushDelayMs ?? 3000;
    this.badgeDelayMs = config.badgeDelayMs ?? 2000;
    this.presenceTtlMs = config.presenceTtlMs ?? 150_000;
    this.quietReplyMs = config.quietReplyMs ?? 600_000;
    this.lastBadge = null; // unknown until the first push, so the startup badge always goes out
    this.pendingAlerts = new Set();
    this.timers = new Set();
    this.badgeTimer = null;
    this.closed = false;
    void this.apns.ready; // logs "APNs not configured" once at startup if it isn't
    bus.on('run.ended', (event) => this.onRunEnded(event));
    bus.on('thread.updated', () => this.scheduleBadge());
    bus.on('thread.deleted', ({ id }) => {
      store.clearHeld(id);
      this.scheduleBadge();
    });
    this.presenceTimer = setInterval(() => this.releaseHeld().catch((error) => log('push: release failed', error.message)), config.presenceCheckMs ?? 15_000);
    this.presenceTimer.unref();
    this.scheduleBadge();
  }

  // True when any Mac app said "active" within presenceTtlMs.
  macPresent() {
    const cutoff = Date.now() - this.presenceTtlMs;
    return this.store.listDevices().some((d) => d.platform === 'macos' && d.presence === 'active' && Date.parse(d.presenceAt) > cutoff);
  }

  // Records a Mac's presence. Returns false when the token isn't a registered macos device.
  setPresence(token, state) {
    const device = this.store.getDevice(token);
    if (device?.platform !== 'macos') return false;
    this.store.setDevicePresence(token, state);
    if (device.presence !== state) log(`presence: macos ${tail(token)} ${state}`);
    if (state === 'away') this.releaseHeld().catch((error) => log('push: release failed', error.message));
    return true;
  }

  later(ms, fn) {
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      if (!this.closed) fn();
    }, ms);
    this.timers.add(timer);
  }

  onRunEnded({ threadId, outcome }) {
    if (outcome.deleted || outcome.stopped || outcome.noReply || outcome.quiet) return;
    this.pendingAlerts.add(threadId);
    // A short wait lets an app that has the thread open mark it read first.
    this.later(this.pushDelayMs, () => {
      this.pendingAlerts.delete(threadId);
      this.sendAlert(threadId, outcome.reply).catch((error) => log('push failed', error.message));
    });
  }

  // Display name read fresh from bots.json, so renames show up in the next push.
  botName(id) {
    return this.loadBots()[id]?.name ?? id;
  }

  quietReplyAge(thread, reply) {
    if (isAlarm(thread) || /^\s*FAILED:/.test(reply ?? '') || /CUSTOMERS BROKEN/.test(`${thread.title ?? ''}\n${reply ?? ''}`)) return null;
    const wrote = this.store.lastOwnerMessageAt(thread.id);
    const age = wrote ? Date.now() - Date.parse(wrote) : Infinity;
    return age < this.quietReplyMs ? Math.max(0, Math.floor(age / 60_000)) : null;
  }

  // `body` is the reply text. When the thread has open question cards it becomes "<qid>: <title>" and the payload
  // carries the first question (`q`) and the count (`qCount`) for the iPhone's notification extension and the
  // watch (API.md, "Apple Watch"). `bot` is the thread's bot id, so a tapped alert opens the right watch page. The
  // held-summary push builds its own payload, without `q` or `bot`.
  alertPayload(thread, body) {
    const name = this.botName(thread.bot);
    const alarm = isAlarm(thread);
    const open = thread.openQuestions > 0 ? openQuestionsOf(this.store, thread.id) : [];
    const q = open.length ? pushQuestion(open[0]) : null;
    if (q) body = `${q.id}: ${q.title}${open.length > 1 ? ` (+${open.length - 1} more)` : ''}`;
    const payload = {
      aps: {
        alert: alarm
          ? { title: thread.title.toUpperCase(), subtitle: `${name.toUpperCase()} NEEDS YOU`, body: body.toUpperCase() }
          : { title: `${name} needs you`, subtitle: thread.title, body },
        sound: 'default',
        badge: this.store.inboxCount(),
        'thread-id': thread.id,
        ...(alarm ? { 'interruption-level': 'time-sensitive' } : {}),
        ...(q ? { 'mutable-content': 1, category: 'pingu.q' } : {}),
      },
      threadId: thread.id,
      bot: thread.bot,
      ...(q ? { q, qCount: open.length } : {}),
    };
    return q ? fitPayload(payload) : payload;
  }

  async sendAlert(threadId, reply) {
    const thread = this.store.getThread(threadId);
    if (!thread || thread.archived || !thread.needsYou || isChildThread(thread)) return this.scheduleBadge();
    const quietAge = this.quietReplyAge(thread, reply || thread.preview);
    if (quietAge !== null) {
      this.store.clearHeld(threadId);
      const badge = this.store.inboxCount();
      this.lastBadge = badge;
      log(`push: quiet ${threadId} -> all, badge only (owner wrote ${quietAge} min ago)`);
      return this.broadcast({ aps: { badge } }, { badgeOnly: true });
    }
    const payload = this.alertPayload(thread, plainText(reply || thread.preview));
    this.lastBadge = payload.aps.badge;
    const devices = this.store.listDevices();
    // Going to everyone now, so any held row for this thread (from before the Mac lapsed) is stale.
    if (isAlarm(thread)) {
      this.store.clearHeld(threadId);
      log(`push: alarm ${threadId} -> all (${devices.length} devices)`);
      this.store.updateThread(threadId, { lastAlertAt: new Date().toISOString() });
      return this.broadcast(payload, { collapseId: threadId });
    }
    if (!this.macPresent()) {
      this.store.clearHeld(threadId);
      log(`push: alert ${threadId} -> all (${devices.length} devices)`);
      const results = await this.broadcast(payload, { collapseId: threadId });
      // The Mac just lapsed: other held alerts needn't wait for the next check.
      void this.releaseHeld().catch((error) => log('push: release failed', error.message));
      return results;
    }
    // A Mac is in use: it gets the alert, the iPhone only a badge, and the alert waits in held_alerts.
    this.store.holdAlert(threadId);
    log(`push: alert ${threadId} -> macos (${devices.filter((d) => d.platform === 'macos').length}), ios held (mac present)`);
    const macResults = await this.broadcast(payload, { collapseId: threadId }, { platform: 'macos' });
    if (this.apns.ready && !macResults.some((r) => r.status === 200)) {
      // The Mac didn't take the alert, so the iPhone must not wait for it. If a release already took the row, it handled the thread.
      if (this.store.heldAlerts().some((h) => h.threadId === threadId)) {
        this.store.clearHeld(threadId);
        log(`push: mac alert failed; sent ${threadId} to ios`);
        return this.broadcast(payload, { collapseId: threadId }, { platform: 'ios' });
      }
      return macResults;
    }
    await this.broadcast({ aps: { badge: payload.aps.badge } }, { badgeOnly: true }, { platform: 'ios' });
    return macResults;
  }

  async releaseHeld() {
    if (this.closed || this.macPresent()) return;
    const held = this.store.heldAlerts();
    if (!held.length) return;
    this.store.clearAllHeld();
    const open = held
      .map((row) => this.store.getThread(row.threadId))
      .filter((t) => t && t.needsYou && t.unread && !t.archived && !isChildThread(t));
    const threads = open.filter((t) => this.quietReplyAge(t, t.preview) === null);
    const dropped = held.length - threads.length;
    const quiet = open.length - threads.length;
    const droppedNote = `${dropped - quiet ? `${dropped - quiet} dealt with on mac` : ''}${dropped - quiet && quiet ? ', ' : ''}${quiet ? `${quiet} quiet, owner wrote recently` : ''}`;
    if (!threads.length) return log(`push: dropped ${held.length} held alert(s) (${droppedNote})`);
    log(`push: released ${threads.length} held alert(s) to ios (mac away)${dropped ? `, dropped ${dropped} (${droppedNote})` : ''}`);
    const badge = this.store.inboxCount();
    this.lastBadge = badge;
    if (threads.length === 1) {
      const [thread] = threads;
      return this.broadcast(this.alertPayload(thread, plainText(thread.preview)), { collapseId: thread.id }, { platform: 'ios' });
    }
    const list = threads.map((t) => `${this.botName(t.bot)}: ${t.title}`).join(' · ');
    const payload = {
      aps: { alert: { title: `${threads.length} threads need you`, body: plainText(list) }, sound: 'default', badge, 'thread-id': 'pingu-held' },
      threadId: threads[0].id,
    };
    return this.broadcast(payload, { collapseId: 'pingu-held' }, { platform: 'ios' });
  }

  scheduleBadge() {
    if (this.badgeTimer || this.closed) return;
    this.badgeTimer = setTimeout(() => {
      this.badgeTimer = null;
      if (this.closed) return;
      if (this.pendingAlerts.size) return this.scheduleBadge(); // the alert carries the badge
      const badge = this.store.inboxCount();
      if (badge === this.lastBadge) return;
      this.lastBadge = badge;
      this.broadcast({ aps: { badge } }, { badgeOnly: true }).catch((error) => log('badge push failed', error.message));
    }, this.badgeDelayMs);
  }

  // Sends to every registered device; forgets devices APNs says are gone and remembers
  // which environment a token belongs to. Returns per-device results. { platform } limits it to ios or macos.
  async broadcast(payload, options = {}, { platform } = {}) {
    const devices = this.store.listDevices().filter((d) => !platform || d.platform === platform);
    if (!devices.length || !this.apns.ready) return [];
    return Promise.all(
      devices.map(async (device) => {
        const result = await this.apns.send(device, payload, options);
        if (this.closed) return result;
        if (result.status === 200 && result.environment !== device.environment) this.store.setDeviceEnvironment(device.token, result.environment);
        if (result.status === 410) {
          this.store.deleteDevice(device.token);
          log(`push: ${device.platform} device ${tail(device.token)} is unregistered; removed`);
        } else if (result.status !== 200) {
          log(`push: ${device.platform} device ${tail(device.token)} got ${result.status} ${result.reason ?? ''}`.trim());
        }
        return { token: tail(device.token), platform: device.platform, bundleId: device.bundleId, ...result };
      }),
    );
  }

  // Local-only test push (POST /api/push/test). With a bot id the title is that bot's current name.
  test({ title = 'Pingu', body = 'Push notifications are working', bot } = {}) {
    if (bot !== undefined) title = this.botName(bot);
    if (!this.apns.ready) return Promise.resolve({ configured: false, results: [] });
    return this.broadcast({ aps: { alert: { title, body }, sound: 'default', badge: this.store.inboxCount() } }).then((results) => ({ configured: true, results }));
  }

  close() {
    this.closed = true;
    clearTimeout(this.badgeTimer);
    clearInterval(this.presenceTimer);
    for (const timer of this.timers) clearTimeout(timer);
    this.apns.close();
  }
}
