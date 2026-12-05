// Tasks: the chats the server is answering, and those it answered lately.
// They keep going without this page; it follows them live.
import { api, fill, h, listenUserEvents, navigate, number, requireUser, routeLink, runError, session, setTaskCount, t, time, toast } from './core.js';
import { badge, page, section } from './layout.js';

export async function tasksPage({ root }) {
  const user = await requireUser();
  if (!user) return;
  if (!session.info) session.info = await api('/v1/info').catch(() => null);
  const stop = new AbortController();
  const active = h('div', { class: 'task-list' });
  const recent = h('div', { class: 'task-list' });
  page(root, user, t('tasks'),
    h('p', { class: 'help page-help' }, t('tasksHelp')),
    section(t('activeTasks'), null, active),
    section(t('recentTasks'), null, recent));

  const runs = new Map();
  const titles = new Map();

  async function load() {
    const [{ runs: list }, conversations] = await Promise.all([
      api('/v1/runs?limit=100', { signal: stop.signal }),
      titlesFor(),
    ]);
    runs.clear();
    for (const run of list) runs.set(run.id, run);
    for (const [id, title] of conversations) titles.set(id, title);
    render();
  }

  /** Conversation titles, read from sync: a run's own title is the one it
   *  started with. */
  async function titlesFor() {
    const out = new Map();
    let since = 0;
    for (;;) {
      const page = await api(`/v1/sync/pull?since=${since}&collections=conversations&limit=1000`, { signal: stop.signal });
      for (const r of page.changes) if (!r.deleted && r.data?.title) out.set(r.id, r.data.title);
      since = page.seq;
      if (!page.more) break;
    }
    return out;
  }

  function render() {
    const all = [...runs.values()].sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)));
    const going = all.filter((r) => r.status === 'queued' || r.status === 'running');
    const done = all.filter((r) => !going.includes(r));
    setTaskCount(going.length);
    fill(active, going.length ? going.map(row) : h('p', { class: 'muted' }, t('noTasks')));
    fill(recent, done.length ? done.map(row) : h('p', { class: 'muted' }, t('noTasks')));
  }

  function row(run) {
    const name = titles.get(run.conversationId) || run.title || t('untitled');
    const kind = { running: 'accent', queued: '', done: 'ok', stopped: '', error: 'warn' }[run.status];
    const started = run.startedAt ? new Date(run.startedAt) : null;
    const ended = run.finishedAt ? new Date(run.finishedAt) : null;
    const seconds = started ? Math.max(0, Math.round(((ended || new Date()) - started) / 1000)) : null;
    const facts = [
      run.model,
      run.steps ? t('stepsCount', { count: run.steps }) : null,
      run.toolCalls ? t('toolCallsCount', { count: run.toolCalls }) : null,
      run.usage?.inputTokens || run.usage?.outputTokens ? t('tokensCount', { count: number((run.usage.inputTokens || 0) + (run.usage.outputTokens || 0)) }) : null,
      seconds != null ? t('duration', { s: number(seconds) }) : null,
      time(run.createdAt),
    ].filter(Boolean);
    const activity = run.status === 'running'
      ? run.activity === 'tool' ? t('toolStatus', { name: run.activeTool || '' }) : run.activity === 'writing' ? t('writingStatus') : t('thinkingStatus')
      : run.status === 'queued' ? t('queuedStatus') : null;
    const stopButton = run.status === 'queued' || run.status === 'running'
      ? h('button', { class: 'ghost small danger', onclick: async (e) => {
        e.currentTarget.disabled = true;
        try {
          const stopped = await api(`/v1/runs/${run.id}/stop`, { method: 'POST', body: {} });
          runs.set(stopped.id, stopped);
          render();
        } catch (err) {
          toast(err.message, 'error');
        }
      } }, t('stop'))
      : null;
    return h('article', { class: `task ${run.status}` },
      h('div', { class: 'task-main' },
        h('div', { class: 'task-title' },
          routeLink(`/?c=${encodeURIComponent(run.conversationId)}`, name), ' ', badge(t(`st_${run.status}`), kind)),
        activity ? h('div', { class: 'task-activity' }, h('span', { class: 'dots', 'aria-hidden': 'true' }, h('i'), h('i'), h('i')), activity) : null,
        run.error ? h('div', { class: 'error small' }, runError(run)) : null,
        h('div', { class: 'muted small mono-ish' }, facts.join(' · '))),
      h('div', { class: 'row-actions' },
        h('button', { class: 'ghost small', onclick: () => navigate(`/?c=${encodeURIComponent(run.conversationId)}`) }, t('open')),
        stopButton));
  }

  listenUserEvents({
    signal: stop.signal,
    onReconnect: load,
    onEvent: (name, data) => {
      if (name === 'run') {
        runs.set(data.run.id, data.run);
        render();
      }
    },
  });
  // Durations of running tasks move on.
  const ticker = setInterval(() => {
    if ([...runs.values()].some((r) => r.status === 'running')) render();
  }, 5000);
  await load();
  return () => {
    stop.abort();
    clearInterval(ticker);
  };
}
