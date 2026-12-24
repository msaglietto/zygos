// Leg 1 of the loop e2e: what the trace, the loop logs, the requests and the
// workspace must say. argv: PLANNING WORKSPACE REQUEST_LOG.
'use strict';
const assert = require('assert');
const fs = require('fs');
const [planning, ws, requestLog] = process.argv.slice(2);
const rows = (p) => fs.readFileSync(p, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
const events = rows(`${planning}/events.jsonl`);

// The loops, event by event.
const loops = events.filter((e) => e.event === 'loop_iteration' || e.event === 'loop_end').map((e) =>
  e.event === 'loop_end'
    ? `${e.loop}${e.task ? ' ' + e.task : ''} end ${e.why} ${e.iterations}`
    : e.task ? `${e.loop} ${e.task}.${e.iteration} ${e.outcome}` : `${e.loop} ${e.iteration} ${e.outcome} ${e.new_keys} ${e.dry_streak}`);
assert.deepStrictEqual(loops, [
  'answer 1.1 gate_failed', // no source line: answer.sh exits 3
  'answer 1.2 pass',
  'answer 1 end passed 2',
  'answer 2.1 revise', // undated: the reviewer's must_fix
  'answer 2.2 pass',
  'answer 2 end passed 2',
  'rounds 1 new 2 0',
  'answer 3.1 pass',
  'answer 3 end passed 1',
  'rounds 2 new 1 0',
  'answer 4.1 pass',
  'answer 4 end passed 1',
  'rounds 3 dry 0 1', // task 4 found c1 again
  'rounds 4 dry 0 2', // the planner had no question left
  'rounds end dry 4',
]);
const table = events.find((e) => e.event === 'pipeline').loops;
assert.deepStrictEqual(table.map((l) => [l.id, l.over, l.start, l.end]), [['rounds', 'pass', 1, 7], ['answer', 'task', 2, 6]]);

// The loop logs.
const answer = rows(`${planning}/loops/answer.jsonl`);
assert.deepStrictEqual(answer.map((r) => [r.task, r.iteration, r.step, r.outcome, r.gate_exit, r.verdict]), [
  [1, 1, 'answer-check', 'gate_failed', 3, undefined],
  [1, 2, 'reviewer', 'pass', undefined, 'accept'],
  [2, 1, 'reviewer', 'revise', undefined, 'revise'],
  [2, 2, 'reviewer', 'pass', undefined, 'accept'],
  [3, 1, 'reviewer', 'pass', undefined, 'accept'],
  [4, 1, 'reviewer', 'pass', undefined, 'accept'],
]);
// 10 in and 5 out per provider step: 3 for the researcher, 2 for the reviewer.
assert.deepStrictEqual(answer.map((r) => r.tokens.input), [30, 50, 50, 50, 50, 50]);
// Plus the planner and the critic of the pass.
assert.deepStrictEqual(rows(`${planning}/loops/rounds.jsonl`).map((r) => r.tokens.input), [200, 70, 70, 20]);
assert.deepStrictEqual(fs.readFileSync(`${planning}/loops/rounds/seen.txt`, 'utf8').trim().split('\n').length, 3);

// Who was asked what.
const requests = rows(requestLog);
const asked = (role) => requests.filter((r) => JSON.stringify(r.messages[0]).includes(role));
const reviews = asked('ROLE-SKEPTIC');
assert.strictEqual(reviews.length, 10);
for (const r of reviews) {
  assert.strictEqual(r.model, 'stub-model-b');
  assert.deepStrictEqual(r.tools.map((t) => t.function.name).sort(), ['glob', 'grep', 'read_file']);
  assert.ok(!JSON.stringify(r).includes('EXECUTOR-TRANSCRIPT'), 'the reviewer was sent the executor transcript');
}
assert.strictEqual(asked('ROLE-QUESTIONS').length, 4);
assert.strictEqual(asked('ROLE-RESEARCHER').length, 18); // 6 iterations, 3 steps each
// The failed brief-check sends the writer back, not the research.
assert.strictEqual(asked('ROLE-WRITER').length, 4);
const lastResearch = requests.findLastIndex((r) => JSON.stringify(r.messages[0]).includes('ROLE-RESEARCHER'));
const firstWriter = requests.findIndex((r) => JSON.stringify(r.messages[0]).includes('ROLE-WRITER'));
assert.ok(lastResearch < firstWriter, 'the research ran again after the writer');

// The work itself.
assert.deepStrictEqual(fs.readdirSync(`${ws}/notes`).sort(), ['q1.md', 'q2.md', 'q3.md', 'q4.md']);
assert.match(fs.readFileSync(`${ws}/out/brief.md`, 'utf8'), /c1 c2 c3/);

const mission = JSON.parse(fs.readFileSync(`${planning}/mission.json`, 'utf8'));
assert.strictEqual(mission.state, 'gating');
assert.ok(!mission.tasks.some((t) => t.capped), 'a task was capped');
const gate = events.filter((e) => e.event === 'approval_asked');
assert.deepStrictEqual(gate.map((e) => e.tool), ['mission::complete']);
