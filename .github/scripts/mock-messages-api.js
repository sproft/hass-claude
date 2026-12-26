// Stand-in for the Messages API, so CI can drive the real Claude Code CLI with
// no credentials and no network. The first turn asks for one tool call: Bash
// with MOCK_COMMAND, or MOCK_TOOL with the JSON in MOCK_INPUT. The next turn,
// which carries the tool result, ends the conversation. Each request body is
// saved to MOCK_LAST_REQUEST, so the caller can read the result the CLI sent
// back.
'use strict';

const fs = require('fs');
const http = require('http');

const tool = process.env.MOCK_TOOL || 'Bash';
const input = process.env.MOCK_INPUT
  || JSON.stringify({ command: process.env.MOCK_COMMAND, description: 'mock call' });

http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => { body += chunk; });
  req.on('end', () => {
    if (req.method !== 'POST' || req.url.split('?')[0] !== '/v1/messages') {
      res.writeHead(404).end();
      return;
    }
    fs.writeFileSync(process.env.MOCK_LAST_REQUEST, body);
    const answered = body.includes('"type":"tool_result"');
    const events = [
      ['message_start', { message: { id: 'msg_mock', type: 'message', role: 'assistant', model: 'mock', content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 1, output_tokens: 1 } } }],
      ['content_block_start', { index: 0, content_block: answered ? { type: 'text', text: '' } : { type: 'tool_use', id: 'toolu_mock', name: tool, input: {} } }],
      ['content_block_delta', { index: 0, delta: answered ? { type: 'text_delta', text: 'done' } : { type: 'input_json_delta', partial_json: input } }],
      ['content_block_stop', { index: 0 }],
      ['message_delta', { delta: { stop_reason: answered ? 'end_turn' : 'tool_use', stop_sequence: null }, usage: { output_tokens: 1 } }],
      ['message_stop', {}],
    ];
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    for (const [type, data] of events) {
      res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    }
    res.end();
  });
}).listen(4010, '127.0.0.1');
