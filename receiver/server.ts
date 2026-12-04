import { createHash, randomBytes, timingSafeEqual, X509Certificate } from 'node:crypto';
import { chmod, link, lstat, mkdir, open, readFile, rename, rm } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const utcTimestamp = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
const defaultRoot = join(homedir(), 'Library', 'Application Support', 'Omi Notes Receiver');

export type Note = { id: string; createdAt: string; text: string };

const reply = (status: number) => new Response(null, { status, headers: { 'Cache-Control': 'no-store' } });
const code = (error: unknown) => (error as NodeJS.ErrnoException).code;
const digest = (value: string) => createHash('sha256').update(value).digest();

async function privateDirectory(path: string) {
  await mkdir(path, { recursive: true, mode: 0o700 });
  const details = await lstat(path);
  if (!details.isDirectory() || details.uid !== process.getuid?.()) {
    throw new Error('Receiver data needs a local directory owned by the current user.');
  }
  await chmod(path, 0o700);
}

function parseNote(input: unknown, id: string): Note | null {
  if (typeof input !== 'object' || input === null) return null;
  const note = input as Partial<Note>;
  if (Object.keys(note).length !== 3 || note.id !== id ||
      typeof note.createdAt !== 'string' || !utcTimestamp.test(note.createdAt) ||
      !Number.isFinite(Date.parse(note.createdAt)) ||
      typeof note.text !== 'string' || !note.text.trim() || Buffer.byteLength(note.text) > 32_768) return null;
  return { id, createdAt: note.createdAt, text: note.text };
}

async function insert(inbox: string, note: Note): Promise<number> {
  const file = join(inbox, note.id + '.json');
  const temporary = join(inbox, '.pending-' + randomBytes(16).toString('hex'));
  const content = JSON.stringify(note) + '\n';
  try {
    const handle = await open(temporary, 'wx', 0o600);
    try {
      await handle.writeFile(content);
      await handle.sync();
    } finally {
      await handle.close();
    }
    let status = 201;
    try {
      await link(temporary, file);
    } catch (error) {
      if (code(error) !== 'EEXIST') throw error;
      status = await readFile(file, 'utf8') === content ? 200 : 409;
    }
    const directory = await open(inbox, 'r');
    try {
      await directory.sync();
    } finally {
      await directory.close();
    }
    return status;
  } finally {
    await rm(temporary, { force: true });
  }
}

export function serveReceiver(options: {
  hostname: string; port: number; inbox: string; token: string; cert: string; key: string;
}) {
  const expected = digest('Bearer ' + options.token);
  return Bun.serve({
    hostname: options.hostname,
    port: options.port,
    tls: { cert: options.cert, key: options.key, minVersion: 0x0303 },
    maxRequestBodySize: 65_536,
    idleTimeout: 10,
    async fetch(request) {
      if (!timingSafeEqual(digest(request.headers.get('Authorization') ?? ''), expected)) return reply(401);
      const path = new URL(request.url).pathname;
      if (path === '/health' && request.method === 'GET') return reply(204);
      const id = path.startsWith('/notes/') ? path.slice(7) : '';
      if (!uuid.test(id)) return reply(404);
      if (request.method !== 'PUT') return reply(405);
      if (request.headers.get('Content-Type') !== 'application/json') return reply(415);
      const note = parseNote(await request.json().catch(() => null), id);
      if (!note) return reply(400);
      try {
        return reply(await insert(options.inbox, note));
      } catch {
        console.error('Could not write to the local receiver inbox.');
        return reply(503);
      }
    },
  });
}

async function prepare(root: string, host: string) {
  await privateDirectory(root);
  await privateDirectory(join(root, 'inbox'));
  const tls = join(root, 'tls');
  const key = join(tls, 'server.key');
  const cert = join(tls, 'server.pem');
  const token = join(root, 'pairing.key');
  if (!(await Bun.file(cert).exists())) {
    const tmp = join(root, '.tls-' + randomBytes(16).toString('hex'));
    await privateDirectory(tmp);
    try {
      const result = Bun.spawnSync(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:3072', '-sha256',
        '-nodes', '-days', '3650', '-subj', '/CN=' + host, '-keyout', join(tmp, 'server.key'),
        '-out', join(tmp, 'server.pem')], { stdout: 'ignore', stderr: 'pipe' });
      if (result.exitCode !== 0) throw new Error('OpenSSL could not generate the receiver certificate.');
      await chmod(join(tmp, 'server.key'), 0o600);
      try {
        await rename(tmp, tls);
      } catch (error) {
        if (code(error) !== 'EEXIST' && code(error) !== 'ENOTEMPTY') throw error;
      }
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  }
  if (!(await Bun.file(token).exists())) {
    const tmp = join(root, '.key-' + randomBytes(16).toString('hex'));
    try {
      const handle = await open(tmp, 'wx', 0o600);
      try {
        await handle.writeFile(randomBytes(32).toString('hex') + '\n');
        await handle.sync();
      } finally {
        await handle.close();
      }
      await link(tmp, token);
    } catch (error) {
      if (code(error) !== 'EEXIST') throw error;
    } finally {
      await rm(tmp, { force: true });
    }
  }
  const secret = (await readFile(token, 'utf8')).trim();
  if (!/^[0-9a-f]{64}$/.test(secret)) throw new Error('The receiver pairing file is invalid.');
  return { cert: await readFile(cert, 'utf8'), key: await readFile(key, 'utf8'), token: secret };
}

if (import.meta.main) {
  const host = process.argv[3];
  const action = process.argv[2];
  const port = Number(process.env.OMI_PORT ?? 8443);
  if (!['pairing', 'serve'].includes(action) || !host || !/^[a-zA-Z0-9.-]{1,253}$/.test(host) ||
      !Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error('Usage: bun receiver/server.ts serve|pairing <mac-mini.local or LAN IPv4 address>');
  }
  process.umask(0o077);
  const credentials = await prepare(defaultRoot, host);
  if (action === 'pairing') {
    const fingerprint = new X509Certificate(credentials.cert).fingerprint256.replaceAll(':', '').toLowerCase();
    console.log('Receiver address  https://' + host + ':' + port);
    console.log('Certificate SHA-256  ' + fingerprint);
    console.log('Pairing key  ' + credentials.token);
  } else {
    serveReceiver({ hostname: process.env.OMI_BIND ?? '0.0.0.0', port, inbox: join(defaultRoot, 'inbox'), ...credentials });
    console.log('Omi Notes receiver listening on TCP ' + port);
    console.log('Inbox  ' + join(defaultRoot, 'inbox'));
  }
}
