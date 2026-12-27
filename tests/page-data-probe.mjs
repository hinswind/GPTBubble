import { createInterface } from 'node:readline';
import { quotaView } from '../quota-bar.mjs';

const input = createInterface({ input: process.stdin });
let seen = 0;
setTimeout(() => process.exit(2), 28000);
input.on('line', line => {
  const event = JSON.parse(line);
  if (event.kind !== 'usage') return;
  const view = quotaView(event.data);
  if (!view?.windows?.length || !view.windows.every(w => w.left >= 0 && w.left <= 100)) process.exit(1);
  const credits = (event.data.rateLimitsByLimitId?.codex ?? event.data.rateLimits)?.credits;
  if (credits?.unlimited && view.available !== '不限量') process.exit(1);
  if (!credits?.unlimited && /^\d+(\.\d+)?$/.test(String(credits?.balance)) && !view.available) process.exit(1);
  if (++seen === 1) { console.log('mounted'); console.log('refresh'); }
  else if (process.argv[2] === '-1') process.exit(7);
  else console.log('exit');
});
