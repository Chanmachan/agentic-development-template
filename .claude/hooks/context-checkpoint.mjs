#!/usr/bin/env node

import {
  closeSync,
  fstatSync,
  openSync,
  readSync,
  statSync,
  unlinkSync,
  writeSync,
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const FIRST_TAIL_BYTES = 256 * 1024;
const MAX_TAIL_BYTES = 16 * 1024 * 1024;
const STAGES = [1, 2];

function positiveSetting(name) {
  const parsed = Number(process.env[name]);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
}

function resolveThresholds(windowSize) {
  const known = typeof windowSize === 'number' && Number.isFinite(windowSize) && windowSize > 0;
  const byDefault = (limit, percent) =>
    known ? Math.min(limit, Math.floor((windowSize * percent) / 100)) : limit;
  const soft = positiveSetting('CONTEXT_CHECKPOINT_SOFT') ?? byDefault(200_000, 50);
  let hard = positiveSetting('CONTEXT_CHECKPOINT_HARD') ?? byDefault(280_000, 70);
  let reset = positiveSetting('CONTEXT_CHECKPOINT_RESET') ?? byDefault(160_000, 40);
  if (soft >= hard) hard = Math.floor((soft * 7) / 5);
  if (reset >= soft) reset = Math.floor((soft * 4) / 5);
  return { soft, hard, reset };
}

function readTail(fd, size, span) {
  const start = Math.max(0, size - span);
  const buf = Buffer.alloc(size - start);
  readSync(fd, buf, 0, buf.length, start);
  const text = buf.toString('utf8');
  return start > 0 ? text.slice(text.indexOf('\n') + 1) : text;
}

function parseLine(line) {
  try {
    return JSON.parse(line);
  } catch {
    return null;
  }
}

function tokenSum(usage) {
  return (
    (usage.input_tokens ?? 0) +
    (usage.cache_read_input_tokens ?? 0) +
    (usage.cache_creation_input_tokens ?? 0)
  );
}

function usedFromRecord(record) {
  if (record?.type !== 'assistant' || record.isSidechain) return null;
  if (record.message?.model === '<synthetic>') return null;
  const usage = record.message?.usage;
  if (!usage) return null;
  const iterations = Array.isArray(usage.iterations) ? usage.iterations : [];
  const messages = iterations.filter((entry) => entry?.type === 'message');
  const used = tokenSum(messages.at(-1) ?? usage);
  return Number.isFinite(used) && used > 0 ? used : null;
}

function latestUsed(text) {
  const lines = text.split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    const used = usedFromRecord(parseLine(lines[i]));
    if (used !== null) return used;
  }
  return null;
}

function readUsed(transcript) {
  const fd = openSync(transcript, 'r');
  try {
    const { size } = fstatSync(fd);
    for (let span = FIRST_TAIL_BYTES; ; span *= 4) {
      const used = latestUsed(readTail(fd, size, span));
      if (used !== null || span >= size || span >= MAX_TAIL_BYTES) return used;
    }
  } finally {
    closeSync(fd);
  }
}

function sanitize(sessionId) {
  return String(sessionId).replace(/[^A-Za-z0-9_-]/g, '_');
}

function stampPath(sessionId, kind, stage) {
  const dir = process.env.CONTEXT_CHECKPOINT_STATE_DIR || os.tmpdir();
  return path.join(dir, `context-checkpoint-${sanitize(sessionId)}-${kind}-${stage}`);
}

function claim(sessionId, kind, stage) {
  try {
    closeSync(openSync(stampPath(sessionId, kind, stage), 'wx'));
    return true;
  } catch {
    return false;
  }
}

function clearStamps(sessionId) {
  for (const kind of ['mid', 'end']) {
    for (const stage of STAGES) {
      try {
        unlinkSync(stampPath(sessionId, kind, stage));
      } catch {}
    }
  }
}

function checkoutKind() {
  const root = process.env.CLAUDE_PROJECT_DIR;
  if (!root) return null;
  const entry = statSync(path.join(root, '.git'), { throwIfNoEntry: false });
  if (entry?.isFile()) return 'lane';
  return entry?.isDirectory() ? 'main' : null;
}

function headline(used, stage, limit) {
  const tokens = (value) => value.toLocaleString('en-US');
  return `[context-checkpoint] 文脈の使用量が ${tokens(used)} tokens になり、${stage} 段目 (${tokens(limit)}) を超えた。`;
}

const KEEP_ROLES = 'この知らせで役割や承認は変わらない。';

const MID_ADVICE = `作業は止めなくてよい。今のスライスを終えた所で区切る。新しいスライスは始めず、広い調査は subagent に渡す。${KEEP_ROLES}`;

const END_STEPS = {
  lane: {
    untilGreen: '緑になるまで「区切り OK」を送らない。直せなければ、送らずに赤と報告する。',
    handover:
      '記録 tasks/<id>-notes.md (無ければ todo) の「再開メモ」に、済んだ事・次の一手・待っている物・会話にしか無い合意を書く。',
    finish:
      '2 の検査をしたなら、緑だったと確かめる。それから PM に「区切り OK」と記録のパスを送って終える。背景の作業が残っていれば、代わりに「作業中」と送る。この区切りでもう送っていれば送らない。PM がいなければ、人間に `/clear` を頼む。',
  },
  main: {
    untilGreen: '緑になるまで `/clear` を頼まない。直せなければ、頼まずに赤と報告する。',
    handover:
      '記録があれば「再開メモ」に、無ければ会話に、引き継ぎ (済んだ事・次の一手・待っている物・会話にしか無い合意) を書く。',
    finish: '2 の検査をしたなら、緑だったと確かめる。それから人間に `/clear` を頼んで終える。',
  },
};

function endAdvice(checkout) {
  const { untilGreen, handover, finish } = END_STEPS[checkout];
  return [
    `終わる前に、次の順で区切る。${KEEP_ROLES}`,
    '1. 同時に stop-check も止めているなら、その赤を先に直す。この続きの終わりでは stop-check は走らない。検査の直しのほかは、git に入るファイルの中身を変えない。',
    `2. この続きで git に入るファイルを触ったか、stop-check が赤だったなら、commit の前に \`bash scripts/check.sh worktree\` を実行する (commit の後では対象が空になり、緑でも何も見ていない)。${untilGreen}`,
    '3. 残っている変更を、プロジェクトの決まりに従って commit する。',
    `4. ${handover}`,
    `5. ${finish}`,
  ].join('\n');
}

function notifyMidway(sessionId, stage, head) {
  if (!claim(sessionId, 'mid', stage)) return null;
  if (stage === 2) claim(sessionId, 'mid', 1);
  return {
    hookSpecificOutput: { hookEventName: 'PreToolUse', additionalContext: head + MID_ADVICE },
  };
}

function blockEnd(sessionId, stage, head, backgroundTasks) {
  if (stage === 1 && Array.isArray(backgroundTasks) && backgroundTasks.length > 0) return null;
  const checkout = checkoutKind();
  if (checkout === null) return null;
  if (!claim(sessionId, 'end', stage)) return null;
  if (stage === 2) claim(sessionId, 'end', 1);
  for (const done of STAGES) {
    if (done <= stage) claim(sessionId, 'mid', done);
  }
  return { decision: 'block', reason: head + endAdvice(checkout) };
}

function decide(input) {
  if (input.hookEventName != null || input.agent_id != null) return null;
  const event = input.hook_event_name;
  if (event === 'Stop' && input.stop_hook_active === true) return null;
  const sessionId = input.session_id;
  if (!sessionId || !input.transcript_path) return null;

  const used = readUsed(input.transcript_path);
  if (used === null) return null;
  const { soft, hard, reset } = resolveThresholds(input.context_window?.context_window_size);
  if (used < reset) clearStamps(sessionId);
  if (used < soft) return null;

  const stage = used >= hard ? 2 : 1;
  const head = headline(used, stage, stage === 2 ? hard : soft);
  if (event === 'PreToolUse') return notifyMidway(sessionId, stage, head);
  if (event === 'Stop') return blockEnd(sessionId, stage, head, input.background_tasks);
  return null;
}

async function readInput() {
  let raw = '';
  process.stdin.setEncoding('utf8');
  for await (const chunk of process.stdin) raw += chunk;
  return JSON.parse(raw);
}

try {
  if (process.env.HOOK_PROFILE !== 'minimal') {
    const output = decide(await readInput());
    if (output !== null) writeSync(1, JSON.stringify(output));
  }
} catch {}
