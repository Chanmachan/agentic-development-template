#!/usr/bin/env node
// suggest-compact: PreToolUse hook that nudges the user to /clear or split into
// a subagent when the session is approaching the context budget.
// Profile: standard and strict (ADR 0003 §1). minimal exits immediately.

import { closeSync, fstatSync, openSync, readSync, unlinkSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const profile = process.env.HOOK_PROFILE ?? 'standard';
if (profile === 'minimal') process.exit(0);

function positiveNumber(value, fallback) {
  const parsed = Number(value);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}

const envWindow = positiveNumber(process.env.SUGGEST_COMPACT_WINDOW, null);
const threshold = positiveNumber(
  process.env.SUGGEST_COMPACT_THRESHOLD,
  envWindow === null ? 200_000 : Math.floor(envWindow * 0.7),
);
const explicitThreshold2 = positiveNumber(process.env.SUGGEST_COMPACT_THRESHOLD_2, null);

function resolveThreshold2() {
  if (explicitThreshold2 !== null && explicitThreshold2 > threshold) return explicitThreshold2;
  if (envWindow !== null && envWindow > threshold) return threshold + (envWindow - threshold) / 2;
  return Math.floor((threshold * 7) / 5);
}

const threshold2 = resolveThreshold2();
const FIRST_TAIL_BYTES = 256 * 1024;
const MAX_TAIL_BYTES = 16 * 1024 * 1024;

function readTail(fd, size, span) {
  const start = Math.max(0, size - span);
  const buf = Buffer.alloc(size - start);
  readSync(fd, buf, 0, buf.length, start);
  const text = buf.toString('utf8');
  return start > 0 ? text.slice(text.indexOf('\n') + 1) : text;
}

function tokenSum(usage) {
  return (
    (usage.input_tokens ?? 0) +
    (usage.cache_read_input_tokens ?? 0) +
    (usage.cache_creation_input_tokens ?? 0)
  );
}

function usedFromUsage(usage) {
  const iterations = Array.isArray(usage.iterations) ? usage.iterations : [];
  const messages = iterations.filter((entry) => entry?.type === 'message');
  return tokenSum(messages.at(-1) ?? usage);
}

function latestUsage(text) {
  const lines = text.split('\n');
  for (let i = lines.length - 1; i >= 0; i--) {
    if (!lines[i]) continue;
    let record;
    try {
      record = JSON.parse(lines[i]);
    } catch {
      continue;
    }
    if (record?.isSidechain) continue;
    const usage = record?.message?.usage;
    if (!usage) continue;
    return usedFromUsage(usage);
  }
  return null;
}

function bandForUsed(used) {
  if (used < threshold) return 0;
  return used >= threshold2 ? 2 : 1;
}

function sanitizeSessionId(sessionId) {
  return String(sessionId).replace(/[^A-Za-z0-9_-]/g, '_');
}

function stampPath(sessionId, bandNum) {
  const dir = process.env.SUGGEST_COMPACT_STATE_DIR ?? os.tmpdir();
  return path.join(dir, `suggest-compact-${sanitizeSessionId(sessionId)}-b${bandNum}`);
}

function tryClaimBandStamp(sessionId, band) {
  try {
    const fd = openSync(stampPath(sessionId, band), 'wx');
    closeSync(fd);
    return true;
  } catch {
    return false;
  }
}

function clearBandStamps(sessionId) {
  for (const b of [1, 2]) {
    try {
      unlinkSync(stampPath(sessionId, b));
    } catch {}
  }
}

let raw = '';
process.stdin.setEncoding('utf8');
for await (const chunk of process.stdin) raw += chunk;

let input;
try {
  input = JSON.parse(raw);
} catch {
  process.exit(0);
}

const transcript = input?.transcript_path;
if (!transcript) process.exit(0);

let used = null;
try {
  const fd = openSync(transcript, 'r');
  try {
    const { size } = fstatSync(fd);
    for (let span = FIRST_TAIL_BYTES; used === null; span *= 4) {
      used = latestUsage(readTail(fd, size, span));
      if (span >= size || span >= MAX_TAIL_BYTES) break;
    }
  } finally {
    closeSync(fd);
  }
} catch {
  process.exit(0);
}

if (used === null) process.exit(0);

const band = bandForUsed(used);
const sessionId = input?.session_id;

if (band === 0) {
  if (sessionId != null && sessionId !== '') clearBandStamps(sessionId);
  process.exit(0);
}

if (sessionId != null && sessionId !== '') {
  if (!tryClaimBandStamp(sessionId, band)) process.exit(0);
  if (band === 2) tryClaimBandStamp(sessionId, 1);
}

const msg = `[suggest-compact] Main context is large (band ${band} of 2). Delegate the next broad exploration to an investigator/planner subagent. Finish the current slice first; mention handoff + /clear to the user at the next natural report instead of stopping for it.`;

process.stdout.write(
  JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      additionalContext: msg,
    },
  }),
);
