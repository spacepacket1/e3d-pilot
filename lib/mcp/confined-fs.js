// Confined, bounded file reads for state the MCP tools expose (run artifacts, manifests, phase summaries,
// job records and logs). Guarantees, for every read:
//   - the path stays inside `root` after resolving symbolic links (a link that leads outside is refused);
//   - the final component is opened without following a link (O_NOFOLLOW) and the opened descriptor, not the
//     path, is inspected: it must be a regular file with a single hard link;
//   - after opening, the path is resolved again and must still name the same file inside `root`, which
//     narrows the window between validation and open to the open call itself;
//   - at most `maxBytes + 1` bytes are ever read into memory; the file's own size is reported separately.
// Remaining limit: a party that can rewrite directories inside `root` concurrently with a read could still
// race the directory components; `root` is the repository's own .e3d-pilot state, written by the operator's
// user, so that party already controls the repository.
import { open, realpath, stat } from 'node:fs/promises';
import { constants } from 'node:fs';
import { isAbsolute, join, relative, sep } from 'node:path';

const NOFOLLOW = constants.O_NOFOLLOW ?? 0;
// O_NONBLOCK: opening a named pipe for reading must not block; it is then refused as not a regular file.

export class ConfinedError extends Error {
  constructor(code, message) { super(message); this.code = code; }
}

const within = (root, p) => { const rel = relative(root, p); return rel === '' || (!rel.startsWith('..') && !isAbsolute(rel)); };

// Opens root/<parts...> and returns { handle, stat, real }. The caller closes the handle.
export async function openConfined(root, parts) {
  if (!Array.isArray(parts) || !parts.length || parts.some((p) => typeof p !== 'string' || !p || p.includes('\0') || p.includes(sep) || p === '.' || p === '..')) {
    throw new ConfinedError('bad_path', 'invalid path component');
  }
  let realRoot;
  try { realRoot = await realpath(root); } catch { throw new ConfinedError('not_found', 'not found'); }
  const target = join(realRoot, ...parts);
  let real;
  try { real = await realpath(target); } catch { throw new ConfinedError('not_found', 'not found'); }
  if (!within(realRoot, real) || real === realRoot) throw new ConfinedError('outside', 'path resolves outside the allowed directory');
  let handle;
  try { handle = await open(real, constants.O_RDONLY | NOFOLLOW | (constants.O_NONBLOCK ?? 0)); }
  catch (e) { throw new ConfinedError(e.code === 'ELOOP' ? 'symlink' : 'not_found', 'cannot open file'); }
  try {
    const st = await handle.stat();
    if (!st.isFile()) throw new ConfinedError('not_regular', 'not a regular file');
    if (st.nlink > 1) throw new ConfinedError('hardlink', 'file has multiple hard links');
    let again;
    try { again = await realpath(target); } catch { throw new ConfinedError('raced', 'file changed while opening'); }
    if (again !== real) throw new ConfinedError('raced', 'file changed while opening');
    return { handle, stat: st, real };
  } catch (e) { await handle.close().catch(() => {}); throw e; }
}

// Reads up to maxBytes from the start. Returns { buf, size, truncated } where size is the file's size on open.
export async function readConfined(root, parts, { maxBytes }) {
  const { handle, stat } = await openConfined(root, parts);
  try {
    const want = Math.min(stat.size, maxBytes);
    const buf = Buffer.alloc(want);
    let got = 0;
    while (got < want) {
      const { bytesRead } = await handle.read(buf, got, want - got, got);
      if (!bytesRead) break;
      got += bytesRead;
    }
    return { buf: buf.subarray(0, got), size: stat.size, truncated: stat.size > got };
  } finally { await handle.close().catch(() => {}); }
}

// Reads the last maxBytes of the file (for logs).
export async function readTailConfined(root, parts, { maxBytes }) {
  const { handle, stat } = await openConfined(root, parts);
  try {
    const want = Math.min(stat.size, maxBytes);
    const buf = Buffer.alloc(want);
    let got = 0;
    while (got < want) {
      const { bytesRead } = await handle.read(buf, got, want - got, stat.size - want + got);
      if (!bytesRead) break;
      got += bytesRead;
    }
    return { buf: buf.subarray(0, got), size: stat.size, truncated: stat.size > got };
  } finally { await handle.close().catch(() => {}); }
}

export async function existsConfined(root, parts) {
  try { const { handle } = await openConfined(root, parts); await handle.close(); return true; } catch { return false; }
}

// True when root/<parts...> is a directory that really lies inside root (links that leave root do not count).
export async function dirConfined(root, parts) {
  try {
    const realRoot = await realpath(root);
    const real = await realpath(join(realRoot, ...parts));
    return within(realRoot, real) && real !== realRoot && (await stat(real)).isDirectory();
  } catch { return false; }
}
