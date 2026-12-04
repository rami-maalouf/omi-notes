import { afterAll, beforeAll, expect, test } from 'bun:test';
import { X509Certificate } from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { serveReceiver } from './server';

const fixtureKey = 'a'.repeat(64);
const id = '64b2dd8d-e07b-4ac1-ae32-7e4c15b10557';
const note = { id, createdAt: '2026-12-04T10:15:00Z', text: 'Receiver test transcript.' };
let inbox: string;
let cert: string;
let server: ReturnType<typeof serveReceiver>;

beforeAll(async () => {
  inbox = await mkdtemp(join(tmpdir(), 'omi-receiver-test-'));
  const certPath = join(inbox, 'cert.pem');
  const keyPath = join(inbox, 'key.pem');
  const openssl = Bun.spawnSync(['/usr/bin/openssl', 'req', '-newkey', 'rsa:2048', '-nodes', '-x509',
    '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost', '-days', '1',
    '-keyout', keyPath, '-out', certPath], { stdout: 'ignore', stderr: 'ignore' });
  expect(openssl.exitCode).toBe(0);
  cert = await readFile(certPath, 'utf8');
  expect(new X509Certificate(cert).fingerprint256).toHaveLength(95);
  server = serveReceiver({ hostname: 'localhost', port: 0, inbox, cert, key: await readFile(keyPath, 'utf8'), token: fixtureKey });
});

afterAll(async () => {
  server?.stop(true);
  if (inbox) await rm(inbox, { recursive: true, force: true });
});

function send(path: string, body?: unknown, token = fixtureKey) {
  return fetch(new URL(path, server.url), {
    method: body === undefined ? 'GET' : 'PUT',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    tls: { ca: cert },
  });
}

test('requires authentication and confines writes to valid transcript payloads', async () => {
  expect((await send('/health', undefined, 'wrong')).status).toBe(401);
  expect((await send('/health')).status).toBe(204);
  expect((await send('/notes/' + id, { ...note, audio: 'invalid' })).status).toBe(400);
  expect((await send('/notes/not-a-uuid', note)).status).toBe(404);
  expect((await readdir(inbox)).sort()).toEqual(['cert.pem', 'key.pem']);
});

test('concurrent retry writes one immutable note and rejects conflicting content', async () => {
  const path = '/notes/' + id;
  const responses = await Promise.all([send(path, note), send(path, note), send(path, note)]);
  expect(responses.map(response => response.status).sort()).toEqual([200, 200, 201]);
  expect((await send(path, { ...note, text: 'Different text' })).status).toBe(409);
  expect(JSON.parse(await readFile(join(inbox, id + '.json'), 'utf8'))).toEqual(note);
  expect((await readdir(inbox)).sort()).toEqual([id + '.json', 'cert.pem', 'key.pem']);
});
