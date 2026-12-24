#!/usr/bin/env node

import { execFileSync } from 'node:child_process';
import {
  closeSync,
  fstatSync,
  openSync,
  readSync,
  readdirSync,
  readFileSync,
  realpathSync,
  statSync,
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';

function writeln(line) {
  process.stdout.write(`${line}\n`);
}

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
  return tokenSum(usageSourceObject(usage));
}

function usageSourceObject(usage) {
  const iterations = Array.isArray(usage.iterations) ? usage.iterations : [];
  const messages = iterations.filter((entry) => entry?.type === 'message');
  return messages.at(-1) ?? usage;
}

function usageFormatRecognized(usage) {
  const source = usageSourceObject(usage);
  if (source === null || typeof source !== 'object' || Array.isArray(source)) {
    return false;
  }
  const fields = [
    'input_tokens',
    'cache_read_input_tokens',
    'cache_creation_input_tokens',
  ];
  return fields.every(
    (key) => Number.isInteger(source[key]) && source[key] >= 0,
  );
}

function latestUsage(text) {
  const lines = text.split('\n');
  let compactedSince = false;
  for (let i = lines.length - 1; i >= 0; i--) {
    if (!lines[i]) continue;
    let record;
    try {
      record = JSON.parse(lines[i]);
    } catch {
      continue;
    }
    if (record?.isSidechain) continue;
    if (record?.type === 'system' && record?.subtype === 'compact_boundary') {
      compactedSince = true;
      continue;
    }
    const usage = record?.message?.usage;
    if (usage === undefined || usage === null) continue;
    if (!usageFormatRecognized(usage)) {
      return { kind: 'unrecognized' };
    }
    const used = usedFromUsage(usage);
    if (used === 0) continue;
    return { kind: 'ok', used, compactedSince };
  }
  return { kind: 'no-usage' };
}

function bandForUsed(used) {
  if (used < threshold) return 0;
  return used >= threshold2 ? 2 : 1;
}

function sanitizeField(value) {
  if (typeof value !== 'string') return '-';
  return value.replace(
    /[\x00-\x1f\x7f\u0080-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]/gu,
    ' ',
  );
}

function sessionIdOk(sessionId) {
  return typeof sessionId === 'string' && /^[A-Za-z0-9_-]+$/.test(sessionId);
}

function configDirectory() {
  const fromEnv = process.env.CLAUDE_CONFIG_DIR;
  if (fromEnv != null && fromEnv !== '') return fromEnv;
  return path.join(os.homedir(), '.claude');
}

function listWorktreeRoots() {
  try {
    const out = execFileSync('git', ['worktree', 'list', '--porcelain'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    const roots = [];
    for (const line of out.split('\n')) {
      if (line.startsWith('worktree ')) roots.push(line.slice('worktree '.length));
    }
    return roots.map((root) => {
      try {
        return realpathSync(root);
      } catch {
        return root;
      }
    });
  } catch {
    return null;
  }
}

function resolvePath(value) {
  try {
    return realpathSync(value);
  } catch {
    return value;
  }
}

function cwdInWorktree(cwd, root) {
  return cwd === root || cwd.startsWith(`${root}${path.sep}`);
}

function deepestWorktreeBasename(cwd, worktrees) {
  let best = null;
  let bestLen = -1;
  for (const root of worktrees) {
    if (!cwdInWorktree(cwd, root)) continue;
    if (root.length > bestLen) {
      bestLen = root.length;
      best = root;
    }
  }
  return best ? path.basename(best) : '-';
}

function locateTranscript(configDir, sessionId) {
  const projectsDir = path.join(configDir, 'projects');
  let entries;
  try {
    entries = readdirSync(projectsDir, { withFileTypes: true });
  } catch {
    return { kind: 'unreadable' };
  }
  let bestPath = null;
  let bestMtime = -1;
  let unreadableDir = false;
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const candidate = path.join(projectsDir, entry.name, `${sessionId}.jsonl`);
    try {
      const st = statSync(candidate);
      if (st.isDirectory()) {
        unreadableDir = true;
        continue;
      }
      if (!st.isFile()) continue;
      if (st.mtimeMs >= bestMtime) {
        bestMtime = st.mtimeMs;
        bestPath = candidate;
      }
    } catch (err) {
      if (err?.code === 'ENOENT') continue;
      unreadableDir = true;
    }
  }
  if (bestPath !== null) return { kind: 'file', path: bestPath };
  if (unreadableDir) return { kind: 'unreadable' };
  return { kind: 'missing' };
}

function usageFromTranscript(transcriptPath) {
  let fd;
  try {
    fd = openSync(transcriptPath, 'r');
  } catch {
    return { kind: 'unreadable' };
  }
  try {
    const { size } = fstatSync(fd);
    let result = { kind: 'no-usage' };
    for (let span = FIRST_TAIL_BYTES; result.kind === 'no-usage'; span *= 4) {
      result = latestUsage(readTail(fd, size, span));
      if (result.kind !== 'no-usage') break;
      if (span >= size || span >= MAX_TAIL_BYTES) break;
    }
    return result;
  } catch {
    return { kind: 'unreadable' };
  } finally {
    closeSync(fd);
  }
}

function transcriptKind(configDir, sessionId) {
  const located = locateTranscript(configDir, sessionId);
  if (located.kind === 'missing') return { kind: 'missing' };
  if (located.kind === 'unreadable') return { kind: 'unreadable' };
  const usage = usageFromTranscript(located.path);
  return { ...usage, transcriptPath: located.path };
}

const worktrees = listWorktreeRoots();
if (worktrees === null) {
  writeln(
    'ctx-now: cannot read: git worktree list failed (not in a git repository?)',
  );
  process.exit(0);
}

const configDir = configDirectory();
const sessionsDir = path.join(configDir, 'sessions');
let sessionNames;
try {
  sessionNames = readdirSync(sessionsDir).filter((name) => name.endsWith('.json'));
} catch (err) {
  if (err?.code === 'ENOENT') {
    writeln(
      'ctx-now: cannot read: no sessions directory in the Claude config directory',
    );
  } else {
    writeln('ctx-now: cannot read: sessions directory is not readable');
  }
  process.exit(0);
}

let unreadableCount = 0;
const sessions = [];

for (const name of sessionNames) {
  const filePath = path.join(sessionsDir, name);
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(filePath, 'utf8'));
  } catch (err) {
    if (err?.code === 'ENOENT') continue;
    unreadableCount += 1;
    continue;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    unreadableCount += 1;
    continue;
  }
  const pid = parsed.pid;
  if (!Number.isInteger(pid) || pid <= 0) {
    unreadableCount += 1;
    continue;
  }
  try {
    process.kill(pid, 0);
  } catch (err) {
    if (err?.code !== 'EPERM') continue;
  }
  if (!sessionIdOk(parsed.sessionId)) {
    unreadableCount += 1;
    continue;
  }
  const cwdRaw = parsed.cwd;
  if (typeof cwdRaw !== 'string' || cwdRaw === '' || !path.isAbsolute(cwdRaw)) {
    unreadableCount += 1;
    continue;
  }
  const cwd = resolvePath(cwdRaw);
  if (!worktrees.some((root) => cwdInWorktree(cwd, root))) continue;

  const statusRaw = parsed.status;
  const status =
    typeof statusRaw === 'string' && /^[A-Za-z0-9_-]+$/.test(statusRaw)
      ? statusRaw
      : '-';
  const sessionName = typeof parsed.name === 'string' ? sanitizeField(parsed.name) : '-';

  sessions.push({
    sessionId: parsed.sessionId,
    pid,
    status,
    name: sessionName,
    dir: sanitizeField(deepestWorktreeBasename(cwd, worktrees)),
  });
}

const rows = sessions.map((session) => {
  const transcript = transcriptKind(configDir, session.sessionId);
  if (transcript.kind === 'missing') {
    return { ...session, tokens: null, band: null, suffix: 'no transcript yet' };
  }
  if (transcript.kind === 'unreadable') {
    return { ...session, tokens: null, band: null, suffix: 'transcript unreadable' };
  }
  if (transcript.kind === 'no-usage') {
    return { ...session, tokens: null, band: null, suffix: 'no usage found' };
  }
  if (transcript.kind === 'unrecognized') {
    return {
      ...session,
      tokens: null,
      band: null,
      suffix: 'usage format not recognized',
    };
  }
  const line = {
    ...session,
    tokens: transcript.used,
    band: bandForUsed(transcript.used),
    suffix: transcript.compactedSince ? 'compacted since; actual is smaller' : '',
  };
  return line;
});

rows.sort((a, b) => {
  const aUnknown = a.tokens === null;
  const bUnknown = b.tokens === null;
  if (aUnknown !== bUnknown) return aUnknown ? 1 : -1;
  if (!aUnknown && a.tokens !== b.tokens) return b.tokens - a.tokens;
  return a.sessionId.localeCompare(b.sessionId);
});

writeln(`ctx-now: ${rows.length} live session(s), thresholds ${threshold} / ${threshold2}`);

for (const row of rows) {
  const sessionShort = row.sessionId.slice(0, 8);
  if (row.tokens === null) {
    writeln(
      `? band=? session=${sessionShort} pid=${row.pid} status=${row.status} dir=${row.dir} name=${row.name} (${row.suffix})`,
    );
    continue;
  }
  let line = `${row.tokens} band=${row.band} session=${sessionShort} pid=${row.pid} status=${row.status} dir=${row.dir} name=${row.name}`;
  if (row.suffix) line += ` (${row.suffix})`;
  writeln(line);
}

if (unreadableCount > 0) {
  writeln(`ctx-now: ${unreadableCount} session file(s) unreadable`);
}

process.exit(0);
