// Async job engine for long-running pipeline work. Each job is a detached process (so it survives the MCP
// server restarting) whose state lives in <repo>/.e3d-pilot/mcp-jobs/<job_id>.{json,log,exit}. The server
// never blocks a tools/call on a stage: it starts a job, returns, and callers poll job status.
import { spawn } from 'node:child_process';
import { mkdir, writeFile, readdir, rename, realpath } from 'node:fs/promises';
import { openSync, closeSync } from 'node:fs';
import { join } from 'node:path';
import { randomBytes } from 'node:crypto';
import { ROOT, childEnv } from './util.js';
import { redact } from './redact.js';
import { readConfined, readTailConfined, existsConfined } from './confined-fs.js';

const RUN_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const envInt = (env, name, dflt) => { const n = Number.parseInt(env[name] ?? '', 10); return Number.isFinite(n) && n > 0 ? n : dflt; };

// Stage artifacts, latest stage first, used to report how far a run got.
const STAGE_ARTIFACTS = [['publish', 'publish-backend.out'], ['review', 'review-status.txt'], ['execute', 'execute-worktree.txt'],
  ['negotiate', 'spec-final.md'], ['draft', 'spec-draft.md'], ['ideate', 'candidates.md'], ['discover', 'findings.md']];

export function createJobs({ env = process.env } = {}) {
  const limits = {
    maxActive: envInt(env, 'E3D_MCP_MAX_JOBS', 2),
    timeoutMs: envInt(env, 'E3D_MCP_JOB_TIMEOUT_SEC', 3600) * 1000,
    maxRecordBytes: envInt(env, 'E3D_MCP_MAX_RECORD_BYTES', 262144), // job record, exit file, latest-run pointer
    maxLogTailBytes: envInt(env, 'E3D_MCP_MAX_LOG_TAIL_BYTES', 262144), // the most of a job log ever read
    maxSmallArtifactBytes: envInt(env, 'E3D_MCP_MAX_SMALL_ARTIFACT_BYTES', 16384), // failure details and warnings
    maxJobRecords: envInt(env, 'E3D_MCP_MAX_JOB_RECORDS', 200), // newest job records considered per repository
  };
  const knownRepos = new Set();

  const dirFor = (repo) => join(repo, '.e3d-pilot', 'mcp-jobs');
  // A run id comes from files on disk (latest-run, stored jobs), so it is checked before it becomes part of a path.
  const runDirFor = (repo, runId) => {
    if (typeof runId !== 'string' || !RUN_ID_RE.test(runId)) throw new Error('invalid run_id');
    return join(repo, '.e3d-pilot', 'runs', runId);
  };
  // Every state file is read through the confined reader: inside the repository, no links out, regular files, bounded.
  const jobPath = (name) => ['.e3d-pilot', 'mcp-jobs', name];
  const runPath = (runId, name) => ['.e3d-pilot', 'runs', runId, name];
  const readText = async (repo, parts, maxBytes) => (await readConfined(repo, parts, { maxBytes })).buf.toString('utf8');
  const pidAlive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } };

  // The jobs directory is created and written only when it really lies inside the repository (no link out).
  async function ensureDir(repo) {
    await mkdir(dirFor(repo), { recursive: true });
    const [r, d] = await Promise.all([realpath(repo), realpath(dirFor(repo))]);
    if (d !== join(r, '.e3d-pilot', 'mcp-jobs')) throw new Error('the job state directory is not inside the repository');
  }

  async function save(job) {
    await ensureDir(job.repo);
    const file = join(dirFor(job.repo), `${job.job_id}.json`);
    await writeFile(`${file}.tmp`, `${JSON.stringify(job, null, 2)}\n`);
    await rename(`${file}.tmp`, file);
  }

  async function load(repo, jobId) {
    if (!/^job-[a-z0-9-]+$/.test(jobId)) return null;
    try {
      const job = JSON.parse(await readText(repo, jobPath(`${jobId}.json`), limits.maxRecordBytes));
      if (!job || typeof job !== 'object' || job.job_id !== jobId) return null;
      // Paths and the process id in a stored record are not trusted: the files are the ones this server derives
      // for the job, and a process group is only signalled when the recorded id is a plain process number.
      job.repo = repo;
      job.log_file = join(dirFor(repo), `${jobId}.log`);
      job.exit_file = join(dirFor(repo), `${jobId}.exit`);
      if (!Number.isInteger(job.pid) || job.pid <= 1) job.pid = null;
      return job;
    } catch { return null; }
  }

  async function list(repo) {
    let names = [];
    try { names = (await readdir(dirFor(repo))).filter((n) => n.endsWith('.json')).sort().slice(-limits.maxJobRecords); } catch { return []; }
    const jobs = (await Promise.all(names.map((n) => load(repo, n.replace(/\.json$/, ''))))).filter(Boolean);
    return jobs.sort((a, b) => a.started_at.localeCompare(b.started_at));
  }

  async function latestRun(repo) {
    try { const id = (await readText(repo, ['.e3d-pilot', 'latest-run'], 1024)).trim(); return RUN_ID_RE.test(id) ? id : null; } catch { return null; }
  }

  async function lastCompletedStage(repo, runId) {
    if (!runId) return null;
    let dir;
    try { dir = runDirFor(repo, runId); } catch { return null; }
    for (const [stage, file] of STAGE_ARTIFACTS) if (await existsConfined(repo, runPath(runId, file))) return stage;
    return null;
  }

  // Why a draft or run was rejected, from the artifacts the CLI leaves (the job log only ends with a generic line).
  // Everything read from a run directory is size-capped and redacted before it reaches a client.
  async function failureDetail(job) {
    if (!job.run_id) return null;
    try { runDirFor(job.repo, job.run_id); } catch { return null; }
    for (const name of ['draft-rejected.md', 'review-status.txt', 'execute-guard-violations.txt']) {
      try {
        const head = (await readText(job.repo, runPath(job.run_id, name), Math.min(4000, limits.maxSmallArtifactBytes)));
        const body = head.split('\n').map((l) => l.replace(/^[#>\s-]+/, '').trim()).filter(Boolean);
        if (body.length) return `${name}: ${redact(body.slice(0, 3).join(' ').slice(0, 300))}`.slice(0, 400);
      } catch { /* try the next artifact */ }
    }
    return null;
  }

  async function warningsFor(job) {
    if (!job.run_id) return [];
    try {
      runDirFor(job.repo, job.run_id);
      const raw = await readText(job.repo, runPath(job.run_id, 'draft-scope-warnings.txt'), 8000);
      return raw.split('\n').map((l) => l.trim()).filter(Boolean).slice(0, 10).map((l) => redact(l).slice(0, 300));
    } catch { return []; }
  }

  async function logLines(job) {
    // Only the end of a log is ever read: status needs the last lines, and classify looks for markers the CLI prints near the end.
    try {
      const { buf, truncated } = await readTailConfined(job.repo, jobPath(`${job.job_id}.log`), { maxBytes: limits.maxLogTailBytes });
      const lines = buf.toString('utf8').split('\n');
      return truncated ? lines.slice(1) : lines; // the first line of a cut tail is partial
    } catch { return []; }
  }

  // Turns a finished process into a job state. Exit codes are the CLI's own: 3 negotiate needs human,
  // 4 execute needs human, 5 verify failed, 6 reviewer blocked.
  async function classify(job, code) {
    const lines = await logLines(job);
    const joined = lines.join('\n');
    const out = { exit_code: code };
    if (code === 0) {
      if (/^ideas: paused /m.test(joined)) {
        const m = joined.match(/^ideas: paused \S+ run=(\S+) before=(\S+)/m);
        return { ...out, state: 'waiting_for_human', reason: `paused before ${m?.[2] ?? 'execute'}: review the plan, then resume or cancel`, paused_before: m?.[2] ?? 'execute', run_id: m?.[1] ?? job.run_id };
      }
      const pending = joined.match(/^pilot: pending-approval idea=(\S+) status=(\S+)/m);
      if (pending) return { ...out, state: 'waiting_for_human', reason: `idea ${pending[1]} needs human approval (status: ${pending[2]})`, idea_id: pending[1] };
      if (/stopping before|nothing to do/.test(joined)) return { ...out, state: 'succeeded', reason: lines.filter((l) => /stopping before|nothing to do/.test(l)).pop() };
      return { ...out, state: 'succeeded' };
    }
    if (code === 3) return { ...out, state: 'waiting_for_human', reason: 'negotiation could not settle; a human must review the draft' };
    if (code === 4) return { ...out, state: 'waiting_for_human', reason: 'execute stopped for human review (diff over the ceiling or guard violation)' };
    if (code === 5) return { ...out, state: 'failed', reason: 'verification failed; nothing was published' };
    if (code === 6) return { ...out, state: 'blocked', reason: 'the independent reviewer blocked this change' };
    const detail = await failureDetail(job);
    const last = lines.filter(Boolean).slice(-1)[0];
    return { ...out, state: 'failed', failure_detail: detail, reason: `${last ? `exited ${code}: ${redact(last)}` : `exited ${code}`}${detail ? `. Cause: ${detail}` : ''}` };
  }

  async function finalize(job, result) {
    Object.assign(job, result, { finished_at: new Date().toISOString() });
    if (job.kind === 'stage' && !job.run_id) job.run_id = await latestRun(job.repo);
    job.last_completed_stage = await lastCompletedStage(job.repo, job.run_id);
    job.warnings = await warningsFor(job);
    await save(job);
    return job;
  }

  // Brings a stored job up to date: finished? timed out? vanished?
  async function refresh(job) {
    if (job.state !== 'running') return job;
    if (!job.run_id) {
      const latest = await latestRun(job.repo);
      if (latest && latest !== job.latest_run_before) { job.run_id = latest; await save(job); }
    }
    if (await existsConfined(job.repo, jobPath(`${job.job_id}.exit`))) {
      const code = Number.parseInt((await readText(job.repo, jobPath(`${job.job_id}.exit`), 32)).trim(), 10);
      return finalize(job, await classify(job, Number.isFinite(code) ? code : 1));
    }
    if (!job.pid || !pidAlive(job.pid)) return finalize(job, { state: 'failed', exit_code: null, reason: 'the job process ended without reporting an exit code (machine or server restarted?)' });
    if (Date.now() - Date.parse(job.started_at) > (job.timeout_ms ?? limits.timeoutMs)) {
      try { process.kill(-job.pid, 'SIGTERM'); } catch { /* already gone */ }
      return finalize(job, { state: 'failed', exit_code: null, reason: `timed out after ${Math.round((job.timeout_ms ?? limits.timeoutMs) / 1000)}s and was stopped` });
    }
    return job;
  }

  async function activeAcrossRepos() {
    let n = 0;
    for (const repo of knownRepos) for (const j of await list(repo)) if ((await refresh(j)).state === 'running') n++;
    return n;
  }

  return {
    limits,
    list, load, refresh,
    // Marks a finished/paused job's final state (for example after a cancel or a resume), so status stops reporting stale waits.
    async settle(repo, jobId, state, reason) {
      const job = await load(repo, jobId);
      if (!job) return null;
      Object.assign(job, { state, reason, finished_at: job.finished_at ?? new Date().toISOString() });
      await save(job);
      return job;
    },
    async pausedJobFor(repo, runId) {
      return (await list(repo)).filter((j) => j.run_id === runId && j.state === 'waiting_for_human' && j.paused_before).pop() ?? null;
    },
    async latest(repo) { const all = await list(repo); return all.length ? all[all.length - 1] : null; },
    async findByRun(repo, runId) { return (await list(repo)).filter((j) => j.run_id === runId).pop() ?? null; },

    // Starts `bin/e3d-pilot <args>` as a detached job. One running job per repo; E3D_MCP_MAX_JOBS across repos.
    async start(repo, { kind, args, run_id = null, idea_id = null, label, extraEnv = {} }) {
      knownRepos.add(repo);
      for (const j of await list(repo)) {
        const fresh = await refresh(j);
        if (fresh.state === 'running') throw new Error(`a job is already running in this repo (${fresh.job_id}: ${fresh.label}); wait for it or check e3d_pilot_job_status`);
      }
      if (await activeAcrossRepos() >= limits.maxActive) throw new Error(`${limits.maxActive} jobs are already running; wait for one to finish (E3D_MCP_MAX_JOBS)`);

      const job_id = `job-${new Date().toISOString().replace(/\D/g, '').slice(0, 14)}-${randomBytes(3).toString('hex')}`;
      const dir = dirFor(repo);
      await ensureDir(repo);
      const log_file = join(dir, `${job_id}.log`);
      const exit_file = join(dir, `${job_id}.exit`);
      const job = {
        job_id, repo, kind, label, args, run_id, idea_id, state: 'running', started_at: new Date().toISOString(), finished_at: null,
        timeout_ms: limits.timeoutMs, latest_run_before: await latestRun(repo), log_file, exit_file, pid: null, exit_code: null,
      };
      const fd = openSync(log_file, 'a');
      // The wrapper records the real exit code, so the result is recoverable even if this server is gone.
      const child = spawn('sh', ['-c', '"$@"; c=$?; printf "%s" "$c" > "$E3D_JOB_EXIT"', 'job', join(ROOT, 'bin/e3d-pilot'), ...args], {
        cwd: repo, env: childEnv({ ...env, ...extraEnv, E3D_JOB_EXIT: exit_file }), detached: true, stdio: ['ignore', fd, fd],
      });
      child.unref();
      closeSync(fd);
      job.pid = child.pid;
      // If the job record cannot be written after the process started, stop that process: a job nobody can see or
      // account for must not keep spending credits.
      try { await save(job); } catch (e) { try { process.kill(-child.pid, 'SIGTERM'); } catch { /* already gone */ } throw e; }
      return job;
    },

    // Waits up to `seconds` for a running job to settle, reporting progress from its log.
    async wait(repo, jobId, seconds, onProgress) {
      const deadline = Date.now() + seconds * 1000;
      let job = await load(repo, jobId);
      let tick = 0;
      while (job && (job = await refresh(job)).state === 'running' && Date.now() < deadline) {
        const last = (await logLines(job)).filter(Boolean).slice(-1)[0];
        onProgress?.(++tick, last ? redact(last).slice(0, 160) : 'running');
        await new Promise((r) => setTimeout(r, 1500));
      }
      return job;
    },

    async tail(job, n = 40) {
      const lines = (await logLines(job)).filter((l) => l.length);
      return lines.slice(-Math.min(Math.max(n, 1), 200)).map((l) => redact(l).slice(0, 400));
    },
    lastCompletedStage,
    runDirFor,
  };
}
