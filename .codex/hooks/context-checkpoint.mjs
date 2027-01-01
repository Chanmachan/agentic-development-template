#!/usr/bin/env node

import { closeSync, fstatSync, openSync, readSync, unlinkSync, writeSync } from 'node:fs';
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

function usageFromRecord(record) {
  if (record?.type !== 'event_msg' || record.payload?.type !== 'token_count') return null;
  const info = record.payload.info;
  const used = info?.last_token_usage?.input_tokens;
  if (!Number.isFinite(used) || used <= 0) return null;
  return { used, windowSize: info.model_context_window };
}

function latestUsage(text) {
  const lines = text.split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    const usage = usageFromRecord(parseLine(lines[i]));
    if (usage !== null) return usage;
  }
  return null;
}

function readUsage(transcript) {
  const fd = openSync(transcript, 'r');
  try {
    const { size } = fstatSync(fd);
    for (let span = FIRST_TAIL_BYTES; ; span *= 4) {
      const usage = latestUsage(readTail(fd, size, span));
      if (usage !== null || span >= size || span >= MAX_TAIL_BYTES) return usage;
    }
  } finally {
    closeSync(fd);
  }
}

function sanitize(sessionId) {
  return String(sessionId).replace(/[^A-Za-z0-9_-]/g, '_');
}

function stampPath(sessionId, stage) {
  const dir = process.env.CONTEXT_CHECKPOINT_STATE_DIR || os.tmpdir();
  return path.join(dir, `context-checkpoint-${sanitize(sessionId)}-mid-${stage}`);
}

function claim(sessionId, stage) {
  try {
    closeSync(openSync(stampPath(sessionId, stage), 'wx'));
    return true;
  } catch {
    return false;
  }
}

function clearStamps(sessionId) {
  for (const stage of STAGES) {
    try {
      unlinkSync(stampPath(sessionId, stage));
    } catch {}
  }
}

function message(used, stage, limit) {
  const tokens = (value) => value.toLocaleString('en-US');
  return `[context-checkpoint] 文脈の使用量が ${tokens(used)} tokens になり、${stage} 段目 (${tokens(limit)}) を超えた。今のスライスで区切り、記録の「再開メモ」に続きを書く。`;
}

function decide(input) {
  if (input.hookEventName != null || input.agent_id != null) return null;
  const sessionId = input.session_id;
  if (!sessionId || !input.transcript_path) return null;

  const usage = readUsage(input.transcript_path);
  if (usage === null) return null;
  const { used, windowSize } = usage;
  const { soft, hard, reset } = resolveThresholds(windowSize);
  if (used < reset) clearStamps(sessionId);
  if (used < soft || input.hook_event_name !== 'PreToolUse') return null;

  const stage = used >= hard ? 2 : 1;
  if (!claim(sessionId, stage)) return null;
  if (stage === 2) claim(sessionId, 1);
  return {
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      additionalContext: message(used, stage, stage === 2 ? hard : soft),
    },
  };
}

async function readInput() {
  let raw = '';
  process.stdin.setEncoding('utf8');
  for await (const chunk of process.stdin) raw += chunk;
  return JSON.parse(raw);
}

try {
  if (process.env.HOOK_PROFILE === 'strict') {
    const output = decide(await readInput());
    if (output !== null) writeSync(1, JSON.stringify(output));
  }
} catch {}
