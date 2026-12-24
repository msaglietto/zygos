// Chat-completions stub for the loop e2e (docs/specs/mission.md, "Loop steps").
// It keeps no script position: every reply is worked out from the request, so
// the mission only gets through when each role is really sent what the spec
// says (the gate's output, the reviewer's must_fix, LOOP.md, the task number).
// argv: REQUEST_LOG HOLD_FILE. Every request body is appended to REQUEST_LOG.
// While HOLD_FILE exists, the first request for task 3 is never answered: the
// stub renames the file to HOLD_FILE.held so the script can kill the mission
// mid-pass. Prints the bound port; binds 127.0.0.1 only.
'use strict';
const fs = require('fs');
const http = require('http');
const [requestLog, holdFile] = process.argv.slice(2);

const text = (s) => ({ text: s });
const call = (name, args) => ({ name, args: JSON.stringify(args) });
const asText = (c) => (typeof c === 'string' ? c : (c || []).map((p) => p.text || '').join(''));

const PLANS = [['question one', 'question two'], ['question three'], ['question four'], []];
// Task 4 finds a claim that pass 1 already found, so its pass is dry.
const CLAIMS = { 1: 'c1', 2: 'c2', 3: 'c3', 4: 'c1' };

function reply(body) {
  const system = asText(body.messages.find((m) => m.role === 'system')?.content);
  const user = asText(body.messages.find((m) => m.role === 'user')?.content);
  const results = body.messages.filter((m) => m.role === 'tool').map((m) => asText(m.content));

  if (system.includes('ROLE-SCOPER')) return text('scoped');
  if (system.includes('ROLE-QUESTIONS')) {
    // One roll-up line per finished pass: that is how the planner knows where it is.
    const passes = (user.match(/^- rounds pass \d+:/gm) || []).length;
    return text(JSON.stringify({ tasks: PLANS[passes] ?? ['unplanned question'] }));
  }
  if (system.includes('ROLE-RESEARCHER')) {
    const task = Number(/^(\d+)\. \[current\]/m.exec(user)?.[1]);
    if (results.length === 0) {
      const lines = [`answer ${task}`, 'PRIVATE-NOTE'];
      if (task !== 1 || user.includes('no source line')) lines.push('source: example.org');
      if (task !== 2 || user.includes('add a date line')) lines.push('date: 2026-12-24');
      return call('write_file', { path: `notes/q${task}.md`, content: lines.join('\n') + '\n' });
    }
    if (results.length === 1) {
      const row = JSON.stringify({ id: CLAIMS[task], task });
      return call('bash', { command: `mkdir -p memory && echo '${row}' >> memory/claims.jsonl` });
    }
    return text('EXECUTOR-TRANSCRIPT done');
  }
  if (system.includes('ROLE-SKEPTIC')) {
    const path = /^- (notes\/q\d+\.md)$/m.exec(user)?.[1];
    if (results.length === 0) return call('read_file', { path });
    return text(results[0].includes('date:')
      ? '{"verdict":"accept","reason":"sourced and dated","must_fix":[]}'
      : '{"verdict":"revise","reason":"undated","must_fix":["add a date line"]}');
  }
  if (system.includes('ROLE-GAPS')) return text('gaps noted');
  if (system.includes('ROLE-WRITER')) {
    if (results.length > 0) return text('wrote the brief');
    const ids = user.includes('c3 is not in the brief') ? 'c1 c2 c3' : 'c1 c2';
    return call('write_file', { path: 'out/brief.md', content: `# Brief\n\n${ids}\n` });
  }
  if (system.includes('"passed"')) return text('{"passed":true,"reason":"brief covers the ledger"}');
  return null;
}

http.createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => { raw += c; });
  req.on('end', () => {
    if (req.method !== 'POST' || !req.url.endsWith('/chat/completions')) { res.writeHead(404); res.end(); return; }
    const body = JSON.parse(raw);
    fs.appendFileSync(requestLog, JSON.stringify(body) + '\n');
    if (fs.existsSync(holdFile) && /ROLE-RESEARCHER/.test(raw) && /3\. \[current\]/.test(raw)) {
      fs.renameSync(holdFile, holdFile + '.held');
      return;
    }
    const r = reply(body);
    if (!r) { res.writeHead(400); res.end('the stub knows no such role'); return; }
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    const send = (o) => res.write('data: ' + JSON.stringify(o) + '\n\n');
    if ('text' in r) {
      send({ choices: [{ index: 0, delta: { content: r.text } }] });
      send({ choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] });
    } else {
      send({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: 'call-1', function: { name: r.name, arguments: r.args } }] } }] });
      send({ choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] });
    }
    send({ choices: [], usage: { prompt_tokens: 10, completion_tokens: 5 } });
    res.end('data: [DONE]\n\n');
  });
}).listen(0, '127.0.0.1', function () { console.log(String(this.address().port)); });
