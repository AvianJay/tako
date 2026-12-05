// A stand-in remote MCP server for tool/web_check.mjs: the stateless
// 2026-07-28 protocol over Streamable HTTP, with an `echo` and a `time` tool.
//   node tool/fake_mcp.mjs 18081
import http from 'node:http';

const port = Number(process.argv[2] ?? 18081);
const version = '2026-07-28';
const tools = [
  {
    name: 'echo',
    title: 'Echo',
    description: 'Returns its text.',
    inputSchema: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'] },
    annotations: { readOnlyHint: true },
  },
  { name: 'time', description: 'The current server time.', inputSchema: { type: 'object', properties: {} } },
];

http
  .createServer((req, res) => {
    if (req.url !== '/mcp') return res.writeHead(404).end();
    if (req.method !== 'POST') return res.writeHead(405).end();
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', () => {
      let message;
      try {
        message = JSON.parse(body);
      } catch {
        return res.writeHead(400).end();
      }
      if (message.id === undefined) return res.writeHead(202).end();
      const reply = (payload, status = 200) => {
        res.writeHead(status, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: message.id, ...payload }));
      };
      const requested = message.params?._meta?.['io.modelcontextprotocol/protocolVersion'];
      if (requested !== version) {
        return reply({ error: { code: -32022, message: 'Unsupported protocol version', data: { supported: [version], requested } } }, 400);
      }
      // The client must name the method in a header too.
      if (req.headers['mcp-method'] !== message.method) return reply({ error: { code: -32020, message: 'Headers do not match.' } }, 400);
      console.log(`mcp ${message.method}${message.params?.name ? ` ${message.params.name}` : ''}`);
      switch (message.method) {
        case 'server/discover':
          return reply({
            result: {
              supportedVersions: [version],
              capabilities: { tools: {} },
              _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'Fake MCP', version: '1.0.0' } },
              instructions: 'Use echo to repeat text.',
              ttlMs: 0,
              cacheScope: 'public',
            },
          });
        case 'tools/list':
          return reply({ result: { tools } });
        case 'tools/call': {
          const { name, arguments: args = {} } = message.params ?? {};
          if (name === 'echo') return reply({ result: { content: [{ type: 'text', text: `echo: ${args.text}` }], isError: false } });
          if (name === 'time') return reply({ result: { content: [{ type: 'text', text: new Date().toISOString() }], isError: false } });
          return reply({ error: { code: -32602, message: `Unknown tool: ${name}` } });
        }
      }
      return reply({ error: { code: -32601, message: 'Method not found' } }, 404);
    });
  })
  .listen(port, '127.0.0.1', () => console.log('fake MCP on', port));
