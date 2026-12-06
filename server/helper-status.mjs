const AGENT_TOOLS = new Set(['Agent', 'Task']);
const KINDS = { local_agent: 'agent', local_bash: 'shell' };
const FAILED = new Set(['failed', 'killed', 'stopped', 'error', 'cancelled', 'canceled']);

const cut = (text, n = 60) => {
  const line = String(text ?? '').replace(/\s+/g, ' ').trim();
  return line.length > n ? `${line.slice(0, n - 1)}…` : line;
};

export class HelperTracker {
  constructor({ onChange = () => {}, now = () => new Date().toISOString() } = {}) {
    this.items = [];
    this.onChange = onChange;
    this.now = now;
  }

  get active() {
    return this.items.length > 0;
  }

  snapshot(waiting = false) {
    if (!this.items.length) return null;
    return { waiting: Boolean(waiting), items: this.items.map(({ id, description, kind, background, state, startedAt, endedAt }) => ({ id, description, kind, background, state, startedAt, endedAt })) };
  }

  handle(event) {
    if (event.parent_tool_use_id) return;
    let changed = false;
    if (event.owned_by_subagent) return;
    if (event.type === 'assistant') changed = this.onAssistant(event);
    else if (event.type === 'user' && !event.isReplay) changed = this.onUser(event);
    else if (event.type === 'system') changed = this.onSystem(event);
    if (changed) this.onChange();
  }

  find(id, taskId) {
    return (id && this.items.find((i) => i.id === id)) || (taskId && this.items.find((i) => i.taskId === taskId)) || undefined;
  }

  abandon() {
    let changed = false;
    for (const item of this.items) changed = this.finish(item, true) || changed;
    if (changed) this.onChange();
  }

  add(item) {
    this.items.push({ state: 'running', startedAt: this.now(), endedAt: null, taskId: null, ...item });
  }

  finish(item, failed) {
    if (item.state !== 'running') return false;
    item.state = failed ? 'failed' : 'done';
    item.endedAt = this.now();
    return true;
  }

  onAssistant(event) {
    let changed = false;
    const blocks = Array.isArray(event.message?.content) ? event.message.content : [];
    for (const block of blocks) {
      if (block?.type !== 'tool_use' || !block.id || this.find(block.id)) continue;
      const input = block.input ?? {};
      if (AGENT_TOOLS.has(block.name)) {
        this.add({ id: block.id, description: cut(input.description || input.prompt) || 'subagent', kind: 'agent', background: input.run_in_background === true });
        changed = true;
      } else if (block.name === 'Bash' && input.run_in_background === true) {
        this.add({ id: block.id, description: cut(input.description || input.command) || 'shell', kind: 'shell', background: true });
        changed = true;
      }
    }
    return changed;
  }

  onUser(event) {
    const blocks = Array.isArray(event.message?.content) ? event.message.content : [];
    let changed = false;
    for (const block of blocks) {
      if (block?.type !== 'tool_result') continue;
      const item = this.find(block.tool_use_id);
      if (!item || item.state !== 'running') continue;
      if (!item.background) changed = this.finish(item, block.is_error === true) || changed;
      else if (block.is_error === true) changed = this.finish(item, true) || changed;
    }
    return changed;
  }

  onSystem(event) {
    if (event.subtype === 'task_started') return this.onTaskStarted(event);
    if (event.subtype === 'task_notification') return this.onTaskEnd(event, event.status);
    if (event.subtype === 'task_updated') return this.onTaskEnd(event, event.patch?.status);
    if (event.subtype === 'background_tasks_changed') return this.onTaskList(event);
    return false;
  }

  onTaskStarted(event) {
    const kind = KINDS[event.task_type];
    if (!kind || event.owned_by_subagent || event.parent_task_id || event.ambient) return false;
    if (kind === 'shell' && event.is_backgrounded === false) return false;
    let changed = false;
    let item = event.tool_use_id ? this.items.find((i) => i.id === event.tool_use_id) : undefined;
    if (!item) {
      this.add({ id: event.tool_use_id || event.task_id, description: cut(event.description) || kind, kind, background: event.is_backgrounded !== false });
      item = this.items.at(-1);
      changed = true;
    }
    for (const other of this.items) if (other !== item && other.taskId === event.task_id) other.taskId = null;
    item.taskId = event.task_id;
    if (typeof event.is_backgrounded === 'boolean' && item.background !== event.is_backgrounded) {
      item.background = event.is_backgrounded;
      changed = true;
    }
    return changed;
  }

  onTaskEnd(event, status) {
    const item = this.find(event.tool_use_id, event.task_id);
    if (!item) return false;
    let changed = false;
    if (event.patch?.is_backgrounded === true && !item.background) {
      item.background = true;
      changed = true;
    }
    if (status && status !== 'running' && status !== 'pending') changed = this.finish(item, FAILED.has(String(status).toLowerCase())) || changed;
    return changed;
  }

  onTaskList(event) {
    const tasks = Array.isArray(event.tasks) ? event.tasks : [];
    const listed = new Set(tasks.filter((t) => t && typeof t === 'object' && t.task_id).map((t) => t.task_id));
    let changed = false;
    for (const item of this.items) {
      if (item.state === 'running' && item.background && item.taskId && !listed.has(item.taskId)) changed = this.finish(item, false) || changed;
    }
    return changed;
  }
}
