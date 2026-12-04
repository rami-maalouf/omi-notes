import type { Answer, Result, Sources } from './app.contract.d.ts';

export const grants = [
  'device.bluetooth purpose.bluetooth',
  'device.bluetooth-background',
  'device.speech-recognition purpose.speech',
  'device.local-network purpose.localNetwork',
].join('\n');

const unavailable: Result<'snapshot'> = {
  connection: 'Unavailable', device: '', codec: '', candidates: [], buttonReady: false, armed: false,
  phase: 'idle', draft: '', captureError: 'Connect an Omi pendant using a physical iPhone.',
  notes: [], receiver: '', syncError: '', syncing: false, queued: 0,
};

const sources: Sources = {
  snapshot: (_args, _store, _storage, native) => {
    if (!native?.available) return unavailable;
    native.watch('omi');
    return native.later({ command: 'snapshot' }) as Promise<Result<'snapshot'>>;
  },
  perform: ([command, value, fingerprint, token], _store, _storage, native) =>
    native?.available
      ? native.later({ command, value, fingerprint, token }) as Promise<Result<'perform'>>
      : { error: 'This action needs a physical iPhone.' },
};

export const answer: Answer = (source, args, store, storage, native) =>
  sources[source](args, store, storage, native);
