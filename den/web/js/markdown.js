// A safe Markdown subset for replies: fenced code with a copy button,
// headings, nested lists and task lists, quotes, tables, rules, bold,
// italics, strikethrough, inline code and http(s) links. Only DOM nodes are
// built, never HTML strings.
import { copyText, fill, h, t } from './core.js';

const BLOCK_START = /^(```|~~~|#{1,6}\s|>|\s*([-*+]|\d+[.)])\s|\s*\|.*\|\s*$|(\*\s*){3,}$|(-\s*){3,}$|(_\s*){3,}$)/;

export function renderMarkdown(target, source) {
  fill(target, ...blocks(String(source || '').replace(/\r\n?/g, '\n').split('\n')));
}

function blocks(lines) {
  const out = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const fence = /^\s*(```|~~~)\s*([\w+#.-]*)/.exec(line);
    if (fence) {
      const code = [];
      i++;
      while (i < lines.length && !new RegExp(`^\\s*${fence[1]}\\s*$`).test(lines[i])) code.push(lines[i++]);
      i++;
      out.push(codeBlock(code.join('\n'), fence[2]));
      continue;
    }
    const heading = /^(#{1,6})\s+(.*?)\s*#*\s*$/.exec(line);
    if (heading) {
      out.push(h(`h${Math.min(heading[1].length + 2, 6)}`, inline(heading[2])));
      i++;
      continue;
    }
    if (/^\s*((\*\s*){3,}|(-\s*){3,}|(_\s*){3,})$/.test(line)) {
      out.push(h('hr'));
      i++;
      continue;
    }
    if (/^\s*\|.*\|\s*$/.test(line) && i + 1 < lines.length && /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$/.test(lines[i + 1])) {
      const rows = [];
      const align = cells(lines[i + 1]).map((c) => (/^:-+:$/.test(c) ? 'center' : /-:$/.test(c) ? 'right' : null));
      const head = cells(line);
      i += 2;
      while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) rows.push(cells(lines[i++]));
      out.push(h('div', { class: 'table-wrap' }, h('table', { class: 'md-table' },
        h('thead', h('tr', head.map((c, n) => h('th', { style: align[n] ? `text-align:${align[n]}` : null }, inline(c))))),
        h('tbody', rows.map((r) => h('tr', head.map((_, n) => h('td', { style: align[n] ? `text-align:${align[n]}` : null }, inline(r[n] || '')))))))));
      continue;
    }
    if (/^\s*([-*+]|\d+[.)])\s+/.test(line)) {
      const [list, next] = listBlock(lines, i);
      out.push(list);
      i = next;
      continue;
    }
    if (/^>\s?/.test(line)) {
      const quote = [];
      while (i < lines.length && /^>\s?/.test(lines[i])) quote.push(lines[i++].replace(/^>\s?/, ''));
      out.push(h('blockquote', blocks(quote)));
      continue;
    }
    if (!line.trim()) {
      i++;
      continue;
    }
    const para = [];
    while (i < lines.length && lines[i].trim() && (para.length === 0 || !BLOCK_START.test(lines[i]))) para.push(lines[i++]);
    out.push(h('p', inline(para.join('\n'))));
  }
  return out;
}

function cells(line) {
  return line.trim().replace(/^\|/, '').replace(/\|$/, '').split(/(?<!\\)\|/).map((c) => c.trim().replace(/\\\|/g, '|'));
}

function indentOf(line) {
  return /^\s*/.exec(line)[0].replace(/\t/g, '    ').length;
}

/** A list starting at [start], with deeper-indented lines as nested lists
 *  or continuation text. Returns the list and the next line. */
function listBlock(lines, start) {
  const base = indentOf(lines[start]);
  const ordered = /^\s*\d+[.)]/.test(lines[start]);
  const first = Number(/^\s*(\d+)/.exec(lines[start])?.[1] || 1);
  const items = [];
  let i = start;
  while (i < lines.length) {
    const line = lines[i];
    const marker = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/.exec(line);
    if (!marker || indentOf(line) !== base || /^\s*\d/.test(line) !== ordered) break;
    let text = marker[3];
    i++;
    const nested = [];
    while (i < lines.length && lines[i].trim() && indentOf(lines[i]) > base) nested.push(lines[i++]);
    const task = /^\[([ xX])\]\s+(.*)$/.exec(text);
    const box = task ? h('input', { type: 'checkbox', checked: task[1] !== ' ', disabled: true, class: 'task' }) : null;
    if (task) text = task[2];
    const content = [box, inline(text)];
    if (nested.length) {
      const pad = Math.min(...nested.map(indentOf));
      content.push(blocks(nested.map((l) => l.slice(Math.min(pad, indentOf(l))))));
    }
    items.push(h('li', { class: task ? 'task-item' : null }, content));
    // A blank line inside a list keeps it going when the next item follows.
    if (i < lines.length && !lines[i].trim() && i + 1 < lines.length && /^\s*([-*+]|\d+[.)])\s+/.test(lines[i + 1]) && indentOf(lines[i + 1]) === base) i++;
  }
  return [h(ordered ? 'ol' : 'ul', { start: ordered && first !== 1 ? String(first) : null }, items), i];
}

function codeBlock(code, lang) {
  const copy = h('button', { class: 'ghost small code-copy', type: 'button' }, t('copy'));
  copy.addEventListener('click', () => copyText(code));
  return h('div', { class: 'code' },
    h('div', { class: 'code-head' }, h('span', lang || ''), copy),
    h('pre', h('code', { class: lang ? `lang-${lang}` : null }, code)));
}

const INLINE = /(`+)([\s\S]*?[^`])\1(?!`)|\*\*([^*]+?)\*\*|__([^_]+?)__|~~([^~]+?)~~|(?<![\w*])\*(?!\s)([^*\n]+?)\*(?!\w)|(?<![\w_])_(?!\s)([^_\n]+?)_(?!\w)|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<]+[^\s<.,;:!?)\]'"」』）])/g;

export function inline(text) {
  const nodes = [];
  let last = 0;
  for (const m of text.matchAll(INLINE)) {
    if (m.index > last) nodes.push(...lineBreaks(text.slice(last, m.index)));
    if (m[1]) nodes.push(h('code', m[2].trim() ? m[2] : m[2]));
    else if (m[3] || m[4]) nodes.push(h('strong', inline(m[3] || m[4])));
    else if (m[5]) nodes.push(h('del', inline(m[5])));
    else if (m[6] || m[7]) nodes.push(h('em', inline(m[6] || m[7])));
    else if (m[8]) nodes.push(h('a', { href: m[9], target: '_blank', rel: 'noopener noreferrer' }, m[8]));
    else nodes.push(h('a', { href: m[10], target: '_blank', rel: 'noopener noreferrer' }, m[10]));
    last = m.index + m[0].length;
  }
  if (last < text.length) nodes.push(...lineBreaks(text.slice(last)));
  return nodes;
}

function lineBreaks(text) {
  const parts = text.split('\n');
  return parts.flatMap((part, i) => (i ? [h('br'), part] : [part]));
}
