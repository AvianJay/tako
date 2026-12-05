// The chat page. Conversations and messages are the app's own records, read
// and written through sync, so a chat started here continues on the phone.
// Answers run on the server ("cloud runs"): several chats can run at once,
// and they keep going after this page closes. Without that permission the
// page streams from the gateway itself, one chat at a time.
import { api, confirmDialog, copyText, dialog, field, fill, h, listenUserEvents, mark, newId, requireUser, runError, session, setTaskCount, streamEvents, t, timeShort, toast } from './core.js';
import { sidebar } from './layout.js';
import { renderMarkdown } from './markdown.js';

const PROVIDER_ID = 'tako-den';
const SYSTEM_PROMPT = 'You are Tako, a personal assistant. The user is chatting from the Tako Den web app. Reply in the language the user writes in. Use Markdown when it helps.';

export async function chatPage({ params, root }) {
  const user = await requireUser();
  if (!user) return;
  if (!session.info) session.info = await api('/v1/info').catch(() => null);
  const features = new Set(session.info?.features || []);
  const cloud = features.has('runs') && user.permissions.cloudRuns !== false;

  const db = { conversations: new Map(), messages: new Map() };
  const versions = new Map();
  let seq = 0;
  let current = null;
  /** Active runs by conversation id. */
  const runs = new Map();
  /** The open conversation's run as its event stream shows it. */
  let live = null;
  /** The gateway stream when cloud runs are not available. */
  let direct = null;
  let connectors = [];
  let builtins = [];
  const stop = new AbortController();

  const filter = h('input', { type: 'search', class: 'conv-filter', placeholder: t('searchChats'), 'aria-label': t('searchChats') });
  const list = h('nav', { class: 'conv-list', 'aria-label': t('chats') });
  const log = h('div', { class: 'log', 'aria-live': 'polite' });
  const title = h('h1', { class: 'chat-title' }, t('newChat'));
  const menu = h('button', { class: 'icon ghost', title: t('rename'), 'aria-label': t('rename'), hidden: true }, '⋯');
  const model = h('select', { class: 'model', 'aria-label': t('model') });
  const toolsButton = h('button', { type: 'button', class: 'ghost small tools-button', hidden: !cloud }, '🧰 ', h('span', t('tools')));
  const input = h('textarea', { placeholder: t('messagePlaceholder'), rows: 1, 'aria-label': t('messagePlaceholder') });
  const send = h('button', { type: 'submit', class: 'send' }, t('send'));
  const note = h('p', { class: 'composer-note', hidden: true });
  const composer = h('form', { class: 'composer' }, h('div', { class: 'composer-row' }, input, send), h('div', { class: 'composer-tools' }, toolsButton, note));
  const shell = h('div', { class: 'shell' },
    sidebar(user, h('div', { class: 'side-middle' }, h('div', { class: 'side-filter' }, filter), list), () => open(null)),
    h('main', { class: 'chat' },
      h('header', { class: 'chat-head' },
        h('button', { class: 'icon ghost menu-toggle', 'aria-label': t('chats'), onclick: () => shell.classList.toggle('menu') }, '☰'),
        title, menu, model),
      log, composer));
  fill(root, shell);

  input.addEventListener('input', () => {
    input.style.height = 'auto';
    input.style.height = `${Math.min(input.scrollHeight, 240)}px`;
  });
  input.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      composer.requestSubmit();
    }
  });
  model.addEventListener('change', () => localStorage.setItem('den.model', model.value));
  composer.addEventListener('submit', (e) => {
    e.preventDefault();
    if (busyHere()) stopCurrent();
    else submit();
  });
  filter.addEventListener('input', renderList);
  toolsButton.addEventListener('click', chooseTools);
  menu.addEventListener('click', conversationMenu);

  // --- Sync ----------------------------------------------------------------

  async function pull() {
    for (;;) {
      const page = await api(`/v1/sync/pull?since=${seq}&collections=conversations,messages`, { signal: stop.signal });
      if (page.reset) {
        db.conversations.clear();
        db.messages.clear();
        versions.clear();
        seq = 0;
        continue;
      }
      for (const r of page.changes) {
        versions.set(`${r.collection}/${r.id}`, r.version);
        const map = db[r.collection];
        if (!map) continue;
        if (r.deleted) map.delete(r.id);
        else map.set(r.id, r.data);
      }
      seq = page.seq;
      if (!page.more) break;
    }
    if (current) current = db.conversations.get(current.id) || (direct?.conversation?.id === current.id ? current : null);
  }

  /** Pushes changes, merging conversations changed elsewhere: their other
   *  fields win, this page's leaf and title stay. */
  async function push(changes) {
    const res = await api('/v1/sync/push', {
      method: 'POST',
      body: { changes: changes.map((c) => ({ ...c, baseVersion: versions.get(`${c.collection}/${c.id}`) || 0 })) },
    });
    for (const r of res.results) {
      const key = `${r.collection}/${r.id}`;
      if (r.status === 'ok') versions.set(key, r.version);
      if (r.status === 'conflict') {
        versions.set(key, r.current?.version || 0);
        const mine = changes.find((c) => c.collection === r.collection && c.id === r.id);
        if (mine?.deleted) {
          await push([mine]);
        } else if (mine && r.collection === 'conversations' && r.current?.data) {
          const merged = { ...r.current.data, activeLeafId: mine.data.activeLeafId, title: mine.data.title, updatedAt: mine.data.updatedAt };
          db.conversations.set(r.id, merged);
          if (current?.id === r.id) current = merged;
          await push([{ collection: 'conversations', id: r.id, data: merged }]);
        } else if (mine) {
          await push([mine]);
        }
      }
    }
  }

  let pulling = null;
  function pullSoon() {
    pulling ??= pull().then(() => {
      renderList();
      renderLog();
    }).catch(() => {}).finally(() => (pulling = null));
    return pulling;
  }

  function onRun(run) {
    const before = runs.get(run.conversationId);
    const active = run.status === 'queued' || run.status === 'running';
    if (active) runs.set(run.conversationId, run);
    else if (before?.id === run.id) runs.delete(run.conversationId);
    setTaskCount(runs.size);
    document.title = `${runs.size ? `(${runs.size}) ` : ''}${session.info?.name || t('appName')}`;
    if (!active && before && run.conversationId !== current?.id) {
      const name = db.conversations.get(run.conversationId)?.title || t('untitled');
      const message = run.status === 'error' ? t('runFailed', { title: name, error: runError(run) }) : t('runFinished', { title: name });
      if (run.status !== 'stopped') toast(message, run.status === 'error' ? 'error' : 'info');
    }
    if (run.conversationId === current?.id) {
      if (active && live?.run.id !== run.id) follow(run);
      if (live?.run.id === run.id) live.run = run;
      renderLive();
      updateComposer();
    }
    renderList();
  }

  listenUserEvents({
    signal: stop.signal,
    onReconnect: async () => {
      await pullSoon();
      await loadRuns();
    },
    onEvent: async (name, data) => {
      if (name === 'sync') await pullSoon();
      else if (name === 'models') loadModels();
      else if (name === 'run') onRun(data.run);
      else if (name === 'connectors') loadConnectors();
    },
  });

  async function loadRuns() {
    if (!cloud) return;
    try {
      const { runs: active } = await api('/v1/runs?active=1', { signal: stop.signal });
      runs.clear();
      for (const run of active) runs.set(run.conversationId, run);
      setTaskCount(runs.size);
      const mine = current && runs.get(current.id);
      if (mine && live?.run.id !== mine.id) follow(mine);
      renderList();
      updateComposer();
    } catch {}
  }

  async function loadModels() {
    try {
      const ids = (await api('/v1/models')).data.map((m) => m.id);
      const saved = localStorage.getItem('den.model');
      const wanted = current?.model || saved;
      fill(model, ...ids.map((id) => h('option', { value: id, selected: id === wanted }, id)));
      if (!ids.length) fill(model, h('option', { value: '' }, t('noModels')));
    } catch (e) {
      toast(e.message, 'error');
    }
  }

  async function loadConnectors() {
    if (!cloud) return;
    try {
      [{ connectors }, { tools: builtins }] = await Promise.all([api('/v1/connectors'), api('/v1/tools')]);
    } catch {}
    updateComposer();
  }

  // --- Live runs -------------------------------------------------------------

  /** Follows [run]'s event stream while its conversation is open. */
  function follow(run) {
    live?.abort.abort();
    const abort = new AbortController();
    const state = { run, partial: null, results: new Map(), abort };
    live = state;
    stop.signal.addEventListener('abort', () => abort.abort());
    streamEvents(`/v1/runs/${run.id}/events`, {
      signal: abort.signal,
      onEvent: (name, data) => {
        if (live !== state) return;
        switch (name) {
          case 'snapshot':
            state.run = data.run;
            state.partial = data.partial;
            break;
          case 'delta': {
            if (!state.partial || state.partial.id !== data.messageId) state.partial = { id: data.messageId, role: 'assistant', content: [] };
            const add = (type, text) => {
              const last = state.partial.content.at(-1);
              if (last?.type === type) last.text += text;
              else state.partial.content.push({ type, text });
            };
            if (data.reasoning) add('reasoning', data.reasoning);
            if (data.text) add('text', data.text);
            break;
          }
          case 'tool_result':
            state.results.set(data.toolCallId, data);
            break;
          case 'message': {
            const message = data.message;
            db.messages.set(message.id, message);
            const conversation = db.conversations.get(message.conversationId);
            if (conversation) db.conversations.set(conversation.id, { ...conversation, activeLeafId: message.id });
            if (current?.id === message.conversationId) current = db.conversations.get(current.id) || current;
            if (state.partial?.id === message.id) state.partial = null;
            renderLog();
            return;
          }
          case 'run':
            state.run = data.run;
            break;
          case 'end':
            state.run = data.run;
            onRun(data.run);
            live = null;
            pullSoon();
            renderLog();
            return;
        }
        renderLive();
      },
    }).catch(() => {}).finally(() => {
      // The stream broke while the run goes on: pick it up again.
      if (live === state && !abort.signal.aborted && !stop.signal.aborted) {
        live = null;
        setTimeout(() => {
          const again = current && runs.get(current.id);
          if (again && !live) follow(again);
        }, 2000);
      }
    });
  }

  function busyHere() {
    return !!(current && (runs.has(current.id) || direct?.conversation.id === current.id)) || (!cloud && !!direct);
  }

  async function stopCurrent() {
    if (direct && (!current || direct.conversation.id === current.id)) {
      direct.abort.abort();
      return;
    }
    const run = current && runs.get(current.id);
    if (!run) return;
    send.disabled = true;
    try {
      onRun(await api(`/v1/runs/${run.id}/stop`, { method: 'POST', body: {} }));
    } catch (e) {
      toast(e.message, 'error');
    } finally {
      send.disabled = false;
      updateComposer();
    }
  }

  // --- Choosing tools ----------------------------------------------------------

  function toolChoice() {
    let saved = {};
    try {
      saved = JSON.parse(localStorage.getItem('den.tools') || '{}');
    } catch {}
    return { on: saved.on !== false, off: new Set(saved.off || []) };
  }

  function saveToolChoice(choice) {
    localStorage.setItem('den.tools', JSON.stringify({ on: choice.on, off: [...choice.off] }));
    updateComposer();
  }

  /** Connector ids to offer, or null for "every ready one". */
  function chosenConnectors(choice) {
    const ready = connectors.filter((c) => c.ready);
    if (!choice.off.size) return null;
    return ready.filter((c) => !choice.off.has(c.id)).map((c) => c.id);
  }

  async function chooseTools() {
    await loadConnectors();
    const choice = toolChoice();
    await dialog(t('tools'), (close) => {
      const master = h('input', { type: 'checkbox', checked: choice.on });
      const rows = connectors.map((c) => {
        const box = h('input', { type: 'checkbox', checked: !choice.off.has(c.id), disabled: !c.ready });
        box.addEventListener('change', () => (box.checked ? choice.off.delete(c.id) : choice.off.add(c.id)));
        const state = !c.enabled ? t('disabled') : c.oauth && !c.oauth.connected ? t('notConnected') : c.status?.toolCount != null ? t('toolsCountLabel', { count: c.status.toolCount }) : '';
        return h('label', { class: 'check tool-row' }, box, h('span', h('b', c.displayName), h('small', { class: 'muted' }, ` ${state}`)));
      });
      const body = h('div', { class: 'form', hidden: !choice.on },
        h('h3', t('builtinTools')),
        h('div', { class: 'tool-list' }, builtins.map((b) => h('div', { class: 'tool-row muted' }, b.available ? '✓ ' : '– ', t(`tool_${b.name}`), b.available ? null : h('small', ` (${t('notConfigured')})`)))),
        h('h3', t('connectors')),
        rows.length ? h('div', { class: 'tool-list' }, rows) : h('p', { class: 'muted' }, t('noConnectors')));
      master.addEventListener('change', () => {
        choice.on = master.checked;
        body.hidden = !master.checked;
      });
      return h('div', { class: 'form' },
        h('p', { class: 'help' }, t('toolsHelp')),
        h('label', { class: 'toggle' }, master, h('span', h('b', t('useTools')))),
        body,
        h('div', { class: 'actions' }, h('button', { onclick: () => close() }, t('close'))));
    });
    saveToolChoice(choice);
  }

  // --- Rendering ---------------------------------------------------------------

  const visible = (c) => !c.incognito && !c.automationRuleId;
  function renderList() {
    const query = filter.value.trim().toLowerCase();
    const items = [...db.conversations.values()]
      .filter(visible)
      .filter((c) => !query || (c.title || '').toLowerCase().includes(query))
      .sort((a, b) => String(b.updatedAt || '').localeCompare(String(a.updatedAt || '')));
    fill(list, ...items.map((c) => {
      const run = runs.get(c.id);
      return h('a', {
        href: `/?c=${encodeURIComponent(c.id)}`,
        class: current?.id === c.id ? 'on' : '',
        'aria-current': current?.id === c.id ? 'page' : null,
        onclick: (e) => {
          e.preventDefault();
          open(c.id);
          shell.classList.remove('menu');
        },
      }, h('span', { class: 'conv-title' }, c.title || t('newChat')),
      run ? h('span', { class: `run-dot ${run.status}`, title: t(`st_${run.status}`), 'aria-label': t(`st_${run.status}`) }) : null);
    }));
  }

  function path(conv) {
    const out = [];
    const seen = new Set();
    let id = conv?.activeLeafId;
    // Records come from other devices; a parent loop must not hang the page.
    while (id && !seen.has(id)) {
      seen.add(id);
      const m = db.messages.get(id);
      if (!m) break;
      out.unshift(m);
      id = m.parentId;
    }
    return out;
  }

  function children(conversationId) {
    const map = new Map();
    for (const m of db.messages.values()) {
      if (m.conversationId !== conversationId) continue;
      const key = m.parentId || '';
      if (!map.has(key)) map.set(key, []);
      map.get(key).push(m);
    }
    for (const kids of map.values()) kids.sort((a, b) => String(a.createdAt).localeCompare(String(b.createdAt)));
    return map;
  }

  const textOf = (m) => (m?.content || []).filter((b) => b.type === 'text').map((b) => b.text).join('');
  const reasoningOf = (m) => (m?.content || []).filter((b) => b.type === 'reasoning').map((b) => b.text).join('');

  function open(id) {
    live?.abort.abort();
    live = null;
    current = id ? db.conversations.get(id) || null : null;
    history.replaceState(null, '', current ? `/?c=${encodeURIComponent(current.id)}` : '/');
    if (current?.model && [...model.options].some((o) => o.value === current.model)) model.value = current.model;
    const run = current && runs.get(current.id);
    if (run) follow(run);
    renderList();
    renderLog();
    updateComposer();
    input.focus();
  }

  function updateComposer() {
    const here = busyHere();
    send.textContent = here ? t('stop') : t('send');
    send.classList.toggle('danger', here);
    const run = current && runs.get(current.id);
    note.hidden = !run;
    note.textContent = run ? t('cloudNote') : '';
    const choice = toolChoice();
    const ready = connectors.filter((c) => c.ready && !choice.off.has(c.id)).length;
    toolsButton.lastChild.textContent = !choice.on ? `${t('tools')} · ${t('no')}` : ready ? `${t('tools')} · ${ready}` : t('tools');
    menu.hidden = !current;
  }

  /** Renders a tool call with its result, from the tool message that
   *  answers it or, while running, from the live result. */
  function toolCard(call, result) {
    let args = call.arguments || '{}';
    try {
      args = JSON.stringify(JSON.parse(args), null, 2);
    } catch {}
    const [connector, tool] = call.name.includes('__') ? call.name.split(/__(.*)/s) : [null, call.name];
    const failed = result?.isError;
    const output = result?.content ?? result?.preview;
    return h('details', { class: `tool-card ${failed ? 'failed' : ''} ${result ? '' : 'pending'}` },
      h('summary',
        h('span', { class: 'tool-icon', 'aria-hidden': 'true' }, result ? (failed ? '⚠' : '✓') : '…'),
        h('span', { class: 'tool-name' }, connector ? h('span', { class: 'muted' }, `${connector} · `) : null, tool),
        result ? null : h('span', { class: 'muted small' }, ` ${t('toolRunning')}`)),
      h('div', { class: 'tool-body' },
        h('div', { class: 'tool-label' }, t('toolArguments')),
        h('pre', args),
        output != null ? h('div', { class: 'tool-label' }, t('toolResult')) : null,
        output != null ? h('pre', { class: 'tool-output' }, output.length > 6000 ? `${output.slice(0, 6000)}…` : output) : null));
  }

  function branchNav(message, kids) {
    const siblings = kids.get(message.parentId || '') || [];
    if (siblings.length < 2) return null;
    const index = siblings.findIndex((s) => s.id === message.id);
    const go = (delta) => switchBranch(siblings[(index + delta + siblings.length) % siblings.length], kids);
    return h('span', { class: 'branch' },
      h('button', { class: 'ghost tiny', type: 'button', 'aria-label': t('previous'), onclick: () => go(-1) }, '‹'),
      h('span', { 'aria-label': t('branch', { n: index + 1, total: siblings.length }) }, `${index + 1}/${siblings.length}`),
      h('button', { class: 'ghost tiny', type: 'button', 'aria-label': t('next'), onclick: () => go(1) }, '›'));
  }

  /** Shows the branch through [message]: its newest descendants. */
  async function switchBranch(message, kids) {
    if (busyHere()) return;
    let leaf = message;
    for (;;) {
      const next = kids.get(leaf.id);
      if (!next?.length) break;
      leaf = next.at(-1);
    }
    current = { ...current, activeLeafId: leaf.id };
    db.conversations.set(current.id, current);
    renderLog();
    try {
      await push([{ collection: 'conversations', id: current.id, data: current }]);
    } catch (e) {
      toast(e.message, 'error');
    }
  }

  function bubble(m, next, kids, last) {
    const meta = [];
    if (m.role === 'assistant' && m.model) meta.push(m.model);
    meta.push(timeShort(m.createdAt));
    if (m.usage?.outputTokens) meta.push(t('tokensCount', { count: (m.usage.inputTokens || 0) + m.usage.outputTokens }));
    if (m.role === 'user') {
      const files = (m.content || []).filter((b) => b.type === 'file' || b.type === 'image');
      // Markdown, as the app shows what people write.
      const said = h('div', { class: 'body' });
      renderMarkdown(said, textOf(m));
      return h('article', { class: 'msg user', dataset: { id: m.id } },
        said,
        files.length ? h('div', { class: 'files' }, files.map((f) => h('span', { class: 'badge' }, f.type === 'file' ? `📄 ${f.name}` : '🖼'))) : null,
        h('footer', { class: 'msg-foot' }, branchNav(m, kids),
          h('time', { datetime: m.createdAt }, meta.join(' · ')),
          h('button', { class: 'ghost tiny', type: 'button', onclick: () => editMessage(m) }, t('editMessage'))));
    }
    const results = new Map();
    if (next?.role === 'tool' && next.parentId === m.id) {
      for (const b of next.content || []) if (b.type === 'toolResult') results.set(b.toolCallId, b);
    }
    const calls = (m.content || []).filter((b) => b.type === 'toolCall');
    const reasoning = reasoningOf(m);
    const text = textOf(m);
    const body = h('div', { class: 'body' });
    renderMarkdown(body, text);
    const actions = [];
    if (text) actions.push(h('button', { class: 'ghost tiny', type: 'button', onclick: () => copyText(text) }, t('copy')));
    if (last && !busyHere()) {
      actions.push(h('button', { class: 'ghost tiny', type: 'button', onclick: () => regenerate(m) }, m.status === 'done' ? t('regenerate') : t('retry')));
    }
    return h('article', { class: `msg assistant ${m.status}`, dataset: { id: m.id } },
      reasoning ? h('details', { class: 'reasoning' }, h('summary', t('reasoning')), h('p', reasoning)) : null,
      text ? body : null,
      calls.length ? h('div', { class: 'tools' }, calls.map((c) => toolCard(c, results.get(c.id) || live?.results.get(c.id)))) : null,
      m.error ? h('div', { class: 'error' }, m.error) : m.status === 'stopped' ? h('div', { class: 'muted small' }, t('st_stopped')) : null,
      h('footer', { class: 'msg-foot' }, branchNav(m, kids), h('time', { datetime: m.createdAt }, meta.join(' · ')), actions));
  }

  const liveNode = h('div', { class: 'live' });

  function renderLog() {
    if (current) current = db.conversations.get(current.id) || current;
    title.textContent = current?.title || t('newChat');
    const messages = path(current);
    if (!messages.length && !live && !direct) {
      fill(log, h('div', { class: 'empty' }, mark(), h('p', t('emptyChat'))));
      return;
    }
    const kids = children(current?.id);
    const shown = messages.filter((m) => m.role !== 'tool');
    const lastAssistant = [...shown].reverse().find((m) => m.role === 'assistant');
    const near = log.scrollHeight - log.scrollTop - log.clientHeight < 120;
    fill(log, ...shown.map((m) => bubble(m, messages[messages.indexOf(m) + 1], kids, m === lastAssistant && m === shown.at(-1))), liveNode);
    renderLive();
    if (near || !log.dataset.rendered) log.scrollTop = log.scrollHeight;
    log.dataset.rendered = '1';
  }

  let painted = 0;
  let paintTimer = null;
  /** The answer being written, redrawn at most every 50 ms. */
  function renderLive() {
    const wait = 50 - (Date.now() - painted);
    if (wait > 0) {
      paintTimer ??= setTimeout(() => {
        paintTimer = null;
        renderLive();
      }, wait);
      return;
    }
    painted = Date.now();
    const run = current && (live?.run || runs.get(current.id));
    const partial = direct?.conversation.id === current?.id ? direct.partial : live?.partial;
    if (!run && !partial) {
      fill(liveNode);
      return;
    }
    const status = !run
      ? ''
      : run.status === 'queued'
        ? t('queuedStatus')
        : run.activity === 'tool'
          ? t('toolStatus', { name: run.activeTool || '' })
          : run.activity === 'writing'
            ? t('writingStatus')
            : run.status === 'running'
              ? t('thinkingStatus')
              : '';
    const near = log.scrollHeight - log.scrollTop - log.clientHeight < 120;
    const text = textOf(partial);
    const reasoning = reasoningOf(partial);
    const body = h('div', { class: 'body' });
    if (text) renderMarkdown(body, text);
    fill(liveNode,
      partial && (text || reasoning)
        ? h('article', { class: 'msg assistant streaming' },
          reasoning ? h('details', { class: 'reasoning', open: !text }, h('summary', t('reasoning')), h('p', reasoning)) : null,
          text ? body : null)
        : null,
      status ? h('div', { class: 'run-status' }, h('span', { class: 'dots', 'aria-hidden': 'true' }, h('i'), h('i'), h('i')), status) : null);
    if (near) log.scrollTop = log.scrollHeight;
  }

  // --- Sending -------------------------------------------------------------------

  async function conversationMenu() {
    if (!current) return;
    const conversation = current;
    const action = await dialog(conversation.title || t('newChat'), (close) => {
      const name = h('input', { value: conversation.title || '', required: true, maxlength: 120 });
      const form = h('form', { class: 'form' },
        field(t('chatTitle'), name),
        h('div', { class: 'actions' },
          h('button', { type: 'button', class: 'ghost danger', onclick: () => close('delete') }, t('deleteChat')),
          h('button', { type: 'button', class: 'ghost', onclick: () => close() }, t('cancel')),
          h('button', { type: 'submit' }, t('rename'))));
      form.addEventListener('submit', (e) => {
        e.preventDefault();
        close({ title: name.value.trim() });
      });
      return form;
    });
    if (action === 'delete') {
      if (!(await confirmDialog(t('confirmDeleteChat', { name: conversation.title || t('newChat') })))) return;
      const run = runs.get(conversation.id);
      if (run) await api(`/v1/runs/${run.id}/stop`, { method: 'POST', body: {} }).catch(() => {});
      const messages = [...db.messages.values()].filter((m) => m.conversationId === conversation.id);
      try {
        await push([
          ...messages.map((m) => ({ collection: 'messages', id: m.id, deleted: true })),
          { collection: 'conversations', id: conversation.id, deleted: true },
        ]);
        for (const m of messages) db.messages.delete(m.id);
        db.conversations.delete(conversation.id);
        toast(t('deleted'));
        open(null);
      } catch (e) {
        toast(e.message, 'error');
      }
    } else if (action?.title) {
      current = { ...conversation, title: action.title, updatedAt: new Date().toISOString() };
      db.conversations.set(current.id, current);
      renderList();
      renderLog();
      try {
        await push([{ collection: 'conversations', id: current.id, data: current }]);
      } catch (e) {
        toast(e.message, 'error');
      }
    }
  }

  function editMessage(m) {
    if (busyHere()) return;
    const node = log.querySelector(`[data-id="${CSS.escape(m.id)}"]`);
    if (!node) return;
    const area = h('textarea', { rows: 3 }, textOf(m));
    const form = h('form', { class: 'edit-form' }, area,
      h('div', { class: 'actions' },
        h('button', { type: 'button', class: 'ghost small', onclick: () => renderLog() }, t('cancel')),
        h('button', { type: 'submit', class: 'small' }, t('saveAndSend'))));
    form.addEventListener('submit', (e) => {
      e.preventDefault();
      const text = area.value.trim();
      if (text) ask(text, m.parentId || null);
    });
    fill(node, form);
    area.focus();
  }

  /** Answers the user message before [m] again. */
  function regenerate(m) {
    let user = m;
    const seen = new Set();
    while (user && user.role !== 'user' && !seen.has(user.id)) {
      seen.add(user.id);
      user = db.messages.get(user.parentId);
    }
    if (!user) return;
    answer(user.id);
  }

  function submit() {
    const text = input.value.trim();
    if (!text) return;
    input.value = '';
    input.style.height = 'auto';
    ask(text, current ? current.activeLeafId : null);
  }

  /** Adds a user message after [parentId] (a new chat when there is no
   *  current one) and answers it. */
  async function ask(text, parentId) {
    const chosen = model.value;
    if (!chosen || busyHere()) return;
    const now = new Date().toISOString();
    const offset = -new Date().getTimezoneOffset();
    const isNew = !current;
    if (!current) {
      current = { id: newId(), title: plainTitle(text), createdAt: now, updatedAt: now, systemPrompt: SYSTEM_PROMPT, activeLeafId: null, providerId: PROVIDER_ID, model: chosen, promptConfigKey: null };
      history.replaceState(null, '', `/?c=${encodeURIComponent(current.id)}`);
    }
    const userMessage = { id: newId(), conversationId: current.id, parentId, role: 'user', content: [{ type: 'text', text }], createdAt: now, timezoneOffsetMinutes: offset, providerId: PROVIDER_ID, model: chosen, status: 'done', contextEnvelope: null };
    db.messages.set(userMessage.id, userMessage);
    current = { ...current, activeLeafId: userMessage.id, updatedAt: now, model: chosen };
    db.conversations.set(current.id, current);
    renderList();
    renderLog();
    try {
      await push([{ collection: 'conversations', id: current.id, data: current }, { collection: 'messages', id: userMessage.id, data: userMessage }]);
    } catch (e) {
      toast(e.message, 'error');
      return;
    }
    await answer(userMessage.id, { isNew });
  }

  /** Has the server answer [parentId]; streams from the gateway instead
   *  when cloud runs are not available. */
  async function answer(parentId, { isNew = false } = {}) {
    const conversation = current;
    const chosen = model.value || conversation.model;
    if (cloud) {
      const choice = toolChoice();
      try {
        const run = await api('/v1/runs', {
          method: 'POST',
          body: {
            conversationId: conversation.id,
            parentId,
            model: chosen,
            tools: choice.on,
            ...(choice.on && chosenConnectors(choice) ? { connectors: chosenConnectors(choice) } : {}),
            generateTitle: isNew,
          },
        });
        onRun(run);
        return;
      } catch (e) {
        if (!['runs_disabled', 'forbidden'].includes(e.code)) {
          toast(e.message, 'error');
          return;
        }
      }
    }
    await streamDirect(conversation, parentId, chosen);
  }

  /** The gateway streamed into this page: one chat at a time, no tools. */
  async function streamDirect(conversation, parentId, chosen) {
    const history = [{ role: 'system', content: conversation.systemPrompt || SYSTEM_PROMPT },
      ...path({ activeLeafId: parentId }).filter((m) => m.role !== 'tool' && textOf(m)).map((m) => ({ role: m.role, content: textOf(m) }))];
    const reply = { id: newId(), conversationId: conversation.id, parentId, role: 'assistant', content: [], createdAt: new Date().toISOString(), timezoneOffsetMinutes: -new Date().getTimezoneOffset(), providerId: PROVIDER_ID, model: chosen, status: 'streaming', contextEnvelope: null };
    direct = { conversation, partial: reply, abort: new AbortController() };
    updateComposer();
    renderLog();
    let out = '';
    let thinking = '';
    let usage;
    try {
      const res = await api('/v1/chat/completions', { method: 'POST', raw: true, signal: direct.abort.signal, body: { model: chosen, stream: true, stream_options: { include_usage: true }, messages: history } });
      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      let buffer = '';
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        const lines = buffer.split('\n');
        buffer = lines.pop();
        for (const line of lines) {
          if (!line.startsWith('data:')) continue;
          const data = line.slice(5).trim();
          if (data === '[DONE]') continue;
          try {
            const chunk = JSON.parse(data);
            const delta = chunk.choices?.[0]?.delta || {};
            if (delta.content) out += delta.content;
            if (delta.reasoning_content || delta.reasoning) thinking += delta.reasoning_content || delta.reasoning;
            if (chunk.usage) usage = chunk.usage;
          } catch {}
        }
        reply.content = [...(thinking ? [{ type: 'reasoning', text: thinking }] : []), { type: 'text', text: out }];
        renderLive();
      }
      reply.status = 'done';
    } catch (e) {
      reply.status = e.name === 'AbortError' ? 'stopped' : 'error';
      if (e.name !== 'AbortError') reply.error = e.message;
    }
    reply.content = [...(thinking ? [{ type: 'reasoning', text: thinking }] : []), ...(out ? [{ type: 'text', text: out }] : [])];
    if (usage) reply.usage = { inputTokens: usage.prompt_tokens, outputTokens: usage.completion_tokens, totalTokens: usage.total_tokens };
    db.messages.set(reply.id, reply);
    const updated = { ...(db.conversations.get(conversation.id) || conversation), activeLeafId: reply.id, updatedAt: new Date().toISOString() };
    db.conversations.set(updated.id, updated);
    if (current?.id === updated.id) current = updated;
    direct = null;
    updateComposer();
    renderList();
    renderLog();
    try {
      await push([{ collection: 'messages', id: reply.id, data: reply }, { collection: 'conversations', id: updated.id, data: updated }]);
    } catch (e) {
      toast(e.message, 'error');
    }
  }

  await pull();
  await loadModels();
  await loadRuns();
  loadConnectors();
  open(params.get('c'));
  return () => {
    stop.abort();
    live?.abort.abort();
    direct?.abort.abort();
    clearTimeout(paintTimer);
    document.title = session.info?.name || t('appName');
  };
}

/** The first line of a message without Markdown markers, for a title. */
function plainTitle(text) {
  const line = text.split('\n').find((l) => l.trim()) || text;
  return line.replace(/^\s*(#{1,6}|[-*+>]|\d+\.)\s+/, '').replace(/(\*\*|__|`|~~)/g, '').replace(/\[([^\]]+)\]\([^)]*\)/g, '$1').trim().slice(0, 40);
}

export { renderMarkdown };
