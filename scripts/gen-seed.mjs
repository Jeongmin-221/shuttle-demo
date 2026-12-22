// src/domain/route-data.js 의 기본 노선으로 supabase/seed.sql 을 만든다.
// 정류장 좌표·차량 수·좌석 수는 가정값이다(README '사람이 정해야 하는 것'). 실제 값이 정해지면 DB에서 고친다.
import { writeFileSync } from 'node:fs';
import { DEFAULT_STOPS, DEFAULT_PATH, DEFAULT_SEG } from '../src/domain/route-data.js';

const q = s => `'${String(s).replace(/'/g, "''")}'`;
const arr = xs => `array[${xs.join(',')}]::double precision[]`;
const out = [
  '-- 생성 파일: node scripts/gen-seed.mjs (직접 고치지 말 것)',
  '-- 노선·차량 초기값. 모두 가정값이며 운영 전에 실제 값으로 바꿔야 한다.',
  'insert into app.stops (idx, code, name, lat, lng, estimated) values',
  DEFAULT_STOPS.map((s, i) => `  (${i}, ${q(s.code)}, ${q(s.name)}, ${s.at[0]}, ${s.at[1]}, true)`).join(',\n') + '\non conflict (idx) do nothing;',
  'insert into app.segments (idx, minutes, lats, lngs) values',
  DEFAULT_PATH.map((c, i) => `  (${i}, ${DEFAULT_SEG[i]}, ${arr(c.map(x => x[0]))}, ${arr(c.map(x => x[1]))})`).join(',\n') + '\non conflict (idx) do nothing;',
  "insert into app.buses (id, name) values ('B1', '1호차'), ('B2', '2호차'), ('B3', '3호차') on conflict (id) do nothing;",
  "insert into app.buses (id, name, spare, active) values ('E1', '예비 1호', true, false), ('E2', '예비 2호', true, false) on conflict (id) do nothing;",
  "insert into public.live_bus (bus_id) select id from app.buses on conflict do nothing;",
  "insert into app.bus_live (bus_id) select id from app.buses on conflict do nothing;",
  '',
];
writeFileSync(new URL('../supabase/seed.sql', import.meta.url), out.join('\n'));
console.log('supabase/seed.sql 생성');
