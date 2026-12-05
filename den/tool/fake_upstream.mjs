// A stand-in for an OpenAI-compatible model server for tool/web_check.mjs:
// streams the user's last message back one character at a time. A message
// containing [tool:<name> <json>] is answered with that tool call instead,
// and a tool result with a sentence quoting it.
//   node tool/fake_upstream.mjs 18080
import http from 'node:http';

const port = Number(process.argv[2] ?? 18080);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const chunk = (delta, extra = {}) => `data: ${JSON.stringify({ choices: [{ index: 0, delta, ...extra }] })}\n\n`;
let calls = 0;

http
  .createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/v1/models') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ object: 'list', data: [{ id: 'echo-1', object: 'model' }] }));
      return;
    }
    if (req.method === 'POST' && req.url === '/v1/chat/completions') {
      let body = '';
      req.on('data', (c) => (body += c));
      req.on('end', async () => {
        const request = JSON.parse(body);
        // The gateway must strip its prefix and never forward the device token.
        console.log(`chat model=${request.model} auth=${req.headers.authorization ?? 'none'} messages=${request.messages.length} tools=${(request.tools ?? []).map((t) => t.function.name).join(',') || 'none'}`);
        const last = request.messages.at(-1) ?? {};
        const content = typeof last.content === 'string' ? last.content : '';
        const wanted = last.role === 'user' && /\[tool:([\w-]+)\s+(\{.*?\})\]/.exec(content);
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        if (wanted && (request.tools ?? []).some((t) => t.function.name === wanted[1])) {
          const id = `call_${++calls}`;
          res.write(chunk({ tool_calls: [{ index: 0, id, type: 'function', function: { name: wanted[1], arguments: '' } }] }));
          await sleep(300);
          res.write(chunk({ tool_calls: [{ index: 0, function: { arguments: wanted[2] } }] }));
          res.write(chunk({}, { finish_reason: 'tool_calls' }));
          res.end('data: [DONE]\n\n');
          return;
        }
        const reply = [...(last.role === 'tool' ? `工具回覆：「${content}」。` : `你說：「${content}」。這是假的上游模型，用來測試串流。`)];
        for (const ch of reply) {
          res.write(chunk({ content: ch }));
          await sleep(80);
        }
        res.write(chunk({}, { finish_reason: 'stop' }));
        res.write(`data: ${JSON.stringify({ choices: [], usage: { prompt_tokens: 42, completion_tokens: reply.length } })}\n\n`);
        res.end('data: [DONE]\n\n');
      });
      return;
    }
    res.writeHead(404).end();
  })
  .listen(port, '127.0.0.1', () => console.log('fake upstream on', port));
