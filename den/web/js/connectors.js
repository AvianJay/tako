// Connectors (remote MCP servers), shared by the user's settings (their own
// connectors and the shared ones they may use) and the admin page (shared
// connectors). [base] is `/v1/me/connectors` or `/v1/admin/connectors`.
import { api, busy, confirmDialog, dialog, field, fill, h, hasString, t, time, toast, toggle } from './core.js';
import { badge, table } from './layout.js';

/** Shows the result of an OAuth connection the browser came back from, and
 *  removes it from the address. */
export function connectorReturn(params) {
  if (!params.has('connector') && !params.has('connectorError')) return;
  const error = params.get('connectorError');
  if (error) toast(t('connectorFailed', { error: hasString(`err_${error}`) ? t(`err_${error}`) : error }), 'error');
  else if (params.get('connected')) toast(t('connected'));
  params.delete('connector');
  params.delete('connected');
  params.delete('connectorError');
  const rest = params.toString();
  history.replaceState(null, '', `${location.pathname}${rest ? `?${rest}` : ''}`);
}

function statusBadges(c) {
  return [
    c.enabled ? null : badge(t('disabled')),
    c.oauth ? (c.oauth.connected ? badge(t('connected'), 'ok') : badge(t('notConnected'), 'warn')) : null,
    c.status?.ok === false ? badge(t('connectorFailed', { error: '' }).replace(/[:：]\s*$/, ''), 'warn') : null,
    c.status?.toolCount != null ? badge(t('toolsCountLabel', { count: c.status.toolCount })) : null,
  ];
}

function statusLine(c) {
  if (!c.status) return null;
  const parts = [];
  if (c.status.serverName) parts.push(c.status.serverName);
  if (c.status.protocol) parts.push(t('protocolLabel', { version: c.status.protocol }));
  parts.push(t('lastCheck', { time: time(c.status.checkedAt) }));
  return h('div', { class: c.status.ok ? 'muted small' : 'error small' }, c.status.ok ? parts.join(' · ') : c.status.error);
}

async function connect(c, button) {
  await busy(button, async () => {
    const { url } = await api(`/v1/connectors/${c.id}/oauth/start`, { method: 'POST', body: { return: location.pathname + location.search } });
    location.href = url;
  });
}

async function disconnect(c, button, after) {
  await busy(button, async () => {
    await api(`/v1/connectors/${c.id}/oauth`, { method: 'DELETE' });
    await after();
  });
}

async function test(base, c, button, after) {
  await busy(button, async () => {
    const r = await api(`${base}/${c.id}/test`, { method: 'POST', body: {} });
    if (r.ok) toast(t('connectorOk', { name: r.serverName || c.displayName, count: r.tools }));
    else toast(t('connectorFailed', { error: r.error }), 'error');
    await after();
  });
}

/** The tool list; [base] given, unchecked tools can be turned off. */
async function tools(c, base, after) {
  let list;
  try {
    ({ tools: list } = await api(`/v1/connectors/${c.id}/tools?refresh=1`));
  } catch (e) {
    toast(e.message, 'error');
    return;
  }
  const disabled = new Set(c.disabledTools || []);
  const saved = await dialog(`${c.displayName} · ${t('manageTools')}`, (close) => {
    const rows = list.map((tool) => {
      const box = h('input', { type: 'checkbox', checked: !disabled.has(tool.name), disabled: !base });
      box.addEventListener('change', () => (box.checked ? disabled.delete(tool.name) : disabled.add(tool.name)));
      return h('label', { class: 'check tool-row' }, box, h('span',
        h('b', tool.title || tool.name), ' ', tool.readOnly ? badge(t('readOnlyTool'), 'ok') : badge(t('writesTool')),
        h('div', { class: 'muted small mono' }, tool.modelName),
        tool.description ? h('div', { class: 'muted small' }, tool.description.length > 300 ? `${tool.description.slice(0, 300)}…` : tool.description) : null));
    });
    return h('div', { class: 'form' },
      base ? h('p', { class: 'help' }, t('toolsDialogHelp')) : null,
      h('div', { class: 'tool-list scroll' }, rows.length ? rows : h('p', { class: 'muted' }, t('none'))),
      h('div', { class: 'actions' },
        h('button', { class: 'ghost', onclick: () => close(false) }, base ? t('cancel') : t('close')),
        base ? h('button', { onclick: () => close(true) }, t('save')) : null));
  }, { wide: true });
  if (!saved || !base) return;
  try {
    await api(`${base}/${c.id}`, { method: 'PATCH', body: { disabledTools: [...disabled] } });
    toast(t('saved'));
    await after();
  } catch (e) {
    toast(e.message, 'error');
  }
}

/** Connectors the user manages: their own, or (admin) the shared ones. */
export function connectorList(base, { admin = false, users = [] } = {}) {
  const host = h('div', { class: 'connectors' });
  async function load() {
    const { connectors } = await api(base);
    fill(host,
      table([t('providerDisplay'), t('connectorUrl'), t('status'), ''], connectors.map((c) => [
        h('div', h('b', c.displayName), h('div', { class: 'muted mono' }, `${c.name}__…`)),
        h('div', h('span', { class: 'mono wrap' }, c.url), h('div', { class: 'muted small' }, t(`auth_${c.auth}`))),
        h('div', statusBadges(c), statusLine(c)),
        actions(c),
      ])),
      h('div', { class: 'actions start' }, h('button', { onclick: () => edit(null) }, t('addConnector'))));
  }

  function actions(c) {
    const testButton = h('button', { class: 'ghost small' }, t('test'));
    testButton.addEventListener('click', () => test(base, c, testButton, load));
    const toolsButton = h('button', { class: 'ghost small', onclick: () => tools(c, base, load) }, t('manageTools'));
    const remove = h('button', { class: 'ghost small danger' }, t('delete'));
    remove.addEventListener('click', async () => {
      if (!(await confirmDialog(t('confirmDelete', { name: c.displayName })))) return;
      await busy(remove, async () => {
        await api(`${base}/${c.id}`, { method: 'DELETE' });
        toast(t('deleted'));
        await load();
      });
    });
    let oauth = null;
    if (c.oauth) {
      oauth = h('button', { class: c.oauth.connected ? 'ghost small' : 'small' }, c.oauth.connected ? t('disconnect') : t('connect'));
      oauth.addEventListener('click', () => (c.oauth.connected ? disconnect(c, oauth, load) : connect(c, oauth)));
    }
    return h('div', { class: 'row-actions' }, oauth, testButton, toolsButton,
      h('button', { class: 'ghost small', onclick: () => edit(c) }, t('edit')), remove);
  }

  async function edit(c) {
    const saved = await dialog(c ? t('edit') : t('addConnector'), (close) => {
      const name = h('input', { value: c?.name || '', required: true, pattern: '[a-z0-9][a-z0-9_\\-]{0,31}', autocomplete: 'off', spellcheck: false });
      const display = h('input', { value: c?.displayName || '' });
      const url = h('input', { type: 'url', value: c?.url || '', required: true, placeholder: 'https://mcp.example.com/mcp' });
      const auth = h('select', ['none', 'bearer', 'headers', 'oauth'].map((k) => h('option', { value: k }, t(`auth_${k}`))));
      auth.value = c?.auth || 'none';
      const token = h('input', { type: 'password', autocomplete: 'new-password', placeholder: c?.hasToken ? t('tokenKeep') : '' });
      const headers = h('textarea', { rows: 3, spellcheck: false, placeholder: c?.headerNames?.length ? c.headerNames.map((n) => `${n}: …`).join('\n') : 'X-Api-Key: …' });
      const clientId = h('input', { value: c?.oauthClientId || '', autocomplete: 'off', spellcheck: false });
      const clientSecret = h('input', { type: 'password', autocomplete: 'new-password' });
      const scopes = h('input', { value: c?.oauthScopes || '', spellcheck: false });
      const enabled = toggle(t('enabled'), c ? c.enabled : true);
      const tokenField = field(t('token'), token);
      const headersField = field(t('headersField'), headers, t('headersHelp'));
      const oauthFields = h('details', { class: 'advanced' }, h('summary', t('oauthAdvanced')),
        field(t('clientId'), clientId, t('oauthClientIdHelp')),
        field(t('clientSecret'), clientSecret),
        field(t('scopes'), scopes, t('oauthScopesHelp')));
      const sync = () => {
        tokenField.hidden = auth.value !== 'bearer';
        headersField.hidden = auth.value !== 'headers';
        oauthFields.hidden = auth.value !== 'oauth';
      };
      auth.addEventListener('change', sync);
      sync();
      const allUsers = h('select', h('option', { value: 'all' }, t('accessAll')), h('option', { value: 'some' }, t('accessSelected')));
      allUsers.value = c && c.access && !c.access.allUsers ? 'some' : 'all';
      const picks = users.filter((u) => u.role !== 'admin').map((u) => {
        const box = h('input', { type: 'checkbox', value: u.id, checked: !!c?.access?.userIds?.includes(u.id) });
        return { box, el: h('label', { class: 'check' }, box, u.displayName || u.username) };
      });
      const picker = h('div', { class: 'checks', hidden: allUsers.value === 'all' }, picks.map((x) => x.el));
      allUsers.addEventListener('change', () => (picker.hidden = allUsers.value === 'all'));
      const error = h('p', { class: 'error', hidden: true });
      const submit = h('button', { type: 'submit' }, t('save'));
      const form = h('form', { class: 'form' },
        field(t('connectorName'), name, t('connectorNameHelp')),
        field(t('providerDisplay'), display),
        field(t('connectorUrl'), url, t('connectorUrlHelp')),
        field(t('authKind'), auth),
        tokenField, headersField, oauthFields,
        enabled.el,
        admin ? field(t('access'), allUsers) : null,
        admin ? picker : null,
        error,
        h('div', { class: 'actions' }, h('button', { type: 'button', class: 'ghost', onclick: () => close(false) }, t('cancel')), submit));
      form.addEventListener('submit', (e) => {
        e.preventDefault();
        busy(submit, async () => {
          const id = name.value.trim();
          const body = {
            name: id,
            displayName: display.value.trim() || id,
            url: url.value.trim(),
            auth: auth.value,
            enabled: enabled.input.checked,
          };
          if (auth.value === 'bearer' && (token.value || !c?.hasToken)) body.token = token.value.trim();
          if (auth.value === 'headers' && headers.value.trim()) {
            body.headers = {};
            if (headers.value.trim() !== '-') {
              for (const line of headers.value.split('\n')) {
                const at = line.indexOf(':');
                if (at > 0) body.headers[line.slice(0, at).trim()] = line.slice(at + 1).trim();
              }
            }
          }
          if (auth.value === 'oauth') {
            body.oauthClientId = clientId.value.trim() || null;
            body.oauthScopes = scopes.value.trim() || null;
            if (clientSecret.value) body.oauthClientSecret = clientSecret.value;
          }
          if (admin) body.access = { allUsers: allUsers.value === 'all', userIds: picks.filter((x) => x.box.checked).map((x) => x.box.value) };
          try {
            const saved = await api(c ? `${base}/${c.id}` : base, { method: c ? 'PATCH' : 'POST', body });
            close(saved);
          } catch (err) {
            error.hidden = false;
            error.textContent = err.message;
          }
        });
      });
      return form;
    }, { wide: true });
    if (saved) {
      toast(t('saved'));
      await load();
      // A new connector is checked at once, and OAuth ones offer to connect.
      if (!c && saved.auth !== 'oauth') {
        const r = await api(`${base}/${saved.id}/test`, { method: 'POST', body: {} }).catch(() => null);
        if (r?.ok) toast(t('connectorOk', { name: r.serverName || saved.displayName, count: r.tools }));
        else if (r) toast(t('connectorFailed', { error: r.error }), 'error');
        await load();
      }
    }
  }

  load().catch((e) => fill(host, h('p', { class: 'error' }, e.message)));
  return host;
}

/** Shared connectors the user may use, with OAuth connection buttons. */
export function availableConnectors() {
  const host = h('div', { class: 'connectors' });
  async function load() {
    const { connectors } = await api('/v1/connectors');
    const shared = connectors.filter((c) => c.source === 'admin');
    if (!shared.length) {
      fill(host, h('p', { class: 'muted' }, t('none')));
      return;
    }
    fill(host, table([t('providerDisplay'), t('status'), ''], shared.map((c) => {
      let oauth = null;
      if (c.oauth) {
        oauth = h('button', { class: c.oauth.connected ? 'ghost small' : 'small' }, c.oauth.connected ? t('disconnect') : t('connect'));
        oauth.addEventListener('click', () => (c.oauth.connected ? disconnect(c, oauth, load) : connect(c, oauth)));
      }
      return [
        h('div', h('b', c.displayName), h('div', { class: 'muted mono' }, `${c.name}__…`)),
        h('div', statusBadges(c)),
        h('div', { class: 'row-actions' }, oauth, h('button', { class: 'ghost small', onclick: () => tools(c, null, load) }, t('manageTools'))),
      ];
    })));
  }
  load().catch((e) => fill(host, h('p', { class: 'error' }, e.message)));
  return host;
}
