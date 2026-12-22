// 노선 위치 모델 (순수 함수). 화면·시연용 시뮬레이션이 쓰고, 서버(SQL)도 같은 규칙을 따른다.
//
// 정류장 N곳을 왕복한다. L = 2(N-1)은 왕복 구간 수.
// - 버스 위치 t는 [0, L)의 실수다. 0~N-1은 아산캠퍼스행(dir 0), N-1~L은 천안캠퍼스행(dir 1).
// - 승차 지점 p는 정류장과 방향을 합친 정수 0~L-1이다.
// - 버스 상태 bus = { t, atStop } (atStop: 정류장에 서 있는지)
// 같은 규칙의 SQL 구현은 supabase/migrations/*_route.sql 이고, tests/db/parity.test.js가 둘을 맞춰 본다.

export const EPS = 1e-6;

export function createRoute({ stops, path, seg, turnMin = 2 }) {
  const N = stops.length, L = 2 * (N - 1);
  if (path.length !== L || seg.length !== L) throw new Error(`구간 수가 맞지 않아요: 정류장 ${N}곳이면 구간은 ${L}개`);

  const ptStop = p => (p <= N - 1 ? p : L - p);
  const ptDir = p => (p < N - 1 ? 0 : 1);
  const validDir = (s, d) => !(s === N - 1 && d === 0) && !(s === 0 && d === 1);
  const pointOf = (s, d) => (d === 0 ? s : (L - s) % L);
  const isEnd = p => p === 0 || p === N - 1;
  const busDir = bus => (bus.t < N - 1 ? 0 : 1);

  // 남은 구간 수. 서 있는 정류장이면 0, 막 떠났으면 한 바퀴(L)
  function dist(bus, p) {
    const d = (((p - bus.t) % L) + L) % L;
    return d < EPS || L - d < 1e-9 ? (bus.atStop ? 0 : L) : d;
  }
  // 도착 예정(분). minutes는 구간별 운행 시간(보정값이 있으면 그것)
  function etaMin(bus, p, minutes = seg) {
    if (dist(bus, p) === 0) return 0;
    const base = Math.floor(bus.t + EPS);
    let k = base % L, acc = (1 - Math.max(0, bus.t - base)) * minutes[k];
    for (k = (k + 1) % L; k !== p; k = (k + 1) % L) acc += minutes[k] + (isEnd(k) ? turnMin : 0);
    return Math.max(1, Math.ceil(acc - EPS));
  }
  // p에서 탈 때까지 지나는 종점 수 = 몇 번째 다음 편도(trip)인가. 종점에서 전원 하차하므로 좌석은 편도마다 따로 센다
  function trip(bus, p) {
    const d = dist(bus, p); let n = 0;
    if (d) for (const e of [0, N - 1]) { const x = (((e - bus.t) % L) + L) % L; if (x > EPS && x <= d + 1e-9) n++; }
    return n;
  }
  const passesEnd = (bus, p) => trip(bus, p) - (isEnd(p) && dist(bus, p) > 0 ? 1 : 0) > 0;
  const stopsAway = (bus, p) => Math.ceil(dist(bus, p) - EPS);

  // ---------- 좌표 ----------
  const KX = Math.cos(36.8 * Math.PI / 180) * 111320, KY = 111320;
  const metres = (a, b) => Math.hypot((a[1] - b[1]) * KX, (a[0] - b[0]) * KY);
  const CUM = path.map(c => { const r = [0]; for (let i = 1; i < c.length; i++) r.push(r[i - 1] + metres(c[i - 1], c[i])); return r; });
  const stopAt = p => stops[ptStop(p)].at;

  function posAt(t) {
    const i = Math.floor(t) % L, c = path[i], cu = CUM[i], m = (t - Math.floor(t)) * cu[cu.length - 1];
    let k = 1; while (k < cu.length - 1 && cu[k] < m) k++;
    const f = (m - cu[k - 1]) / ((cu[k] - cu[k - 1]) || 1);
    return [c[k - 1][0] + (c[k][0] - c[k - 1][0]) * f, c[k - 1][1] + (c[k][1] - c[k - 1][1]) * f];
  }
  // GPS 좌표 → 한 방향 노선 위의 위치 t와 노선까지 거리 d(m)
  function project(pt, dir) {
    let best = { d: Infinity, t: 0 };
    for (let i = dir * (N - 1); i < (dir + 1) * (N - 1); i++) for (let k = 1; k < path[i].length; k++) {
      const a = path[i][k - 1], b = path[i][k];
      const ax = (a[1] - pt[1]) * KX, ay = (a[0] - pt[0]) * KY, dx = (b[1] - a[1]) * KX, dy = (b[0] - a[0]) * KY;
      const f = Math.max(0, Math.min(1, -(ax * dx + ay * dy) / (dx * dx + dy * dy || 1)));
      const d = Math.hypot(ax + f * dx, ay + f * dy);
      if (d < best.d) best = { d, t: i + Math.min(0.999, (CUM[i][k - 1] + f * Math.hypot(dx, dy)) / CUM[i][CUM[i].length - 1]) };
    }
    return best;
  }

  return { N, L, stops, path, seg, turnMin, ptStop, ptDir, validDir, pointOf, isEnd, busDir, dist, etaMin, trip, passesEnd, stopsAway, metres, posAt, project, stopAt };
}

// GPS 한 점을 받아 버스 위치를 옮긴다. 상태를 바꾸지 않고 결과와 사건 목록을 돌려준다.
// state = { t, atStop, first }   first: 운행 시작 후 아직 노선 위 첫 위치를 못 잡았는가
// 사건: { type: 'depart', p } 정차했다 떠남 → 그 정류장 미탑승 확정
//       { type: 'skip', p }   서지 않고 지나침(GPS 끊김일 수도 있음) → 미탑승 보류
//       { type: 'arrive', p } 정류장 도착 (종점이면 편도가 바뀐다)
export function advance(route, state, pt, { nearM = 120, leaveM = 180, offM = 400, backM = 250 } = {}) {
  const { N, L } = route;
  const events = [];
  let { t, atStop, first } = state;
  let dir = route.busDir({ t });
  let pr = route.project(pt, dir);
  if (pr.d > offM) return { t, atStop, first, off: true, events };

  // 마지막 구간에서 거꾸로 크게(backM 이상) 움직였다 = 종점 도착을 놓치고 이미 돌아오는 중. 종점을 지난 것으로 처리한다
  if (!first && !atStop && pr.t < t) {
    const back = route.metres(route.posAt(t), route.posAt(pr.t));
    const lastSeg = Math.floor(t + EPS) === (dir === 0 ? N - 2 : L - 1);
    const other = lastSeg && back > backM ? route.project(pt, 1 - dir) : null;
    if (!other || other.d > offM) return { t, atStop, first, off: false, ignored: true, events }; // GPS 흔들림
    const end = dir === 0 ? N - 1 : L;
    events.push({ type: 'arrive', p: end % L, passed: true });
    t = end % L; atStop = false; dir = 1 - dir; pr = other;
  }

  const from = dir * (N - 1);
  let near = -1, nd = nearM;
  for (let i = 0; i < N; i++) { const p = (from + i) % L, d = route.metres(pt, route.stopAt(p)); if (d < nd) { nd = d; near = p; } }
  const here = atStop ? Math.floor(t + EPS) % L : -1;
  if (here >= 0 && !first && route.metres(pt, route.stopAt(here)) < leaveM) return { t, atStop, first: false, off: false, events };
  if (here >= 0 && !first) events.push({ type: 'depart', p: here });
  const nearT = near === 0 && dir === 1 ? L : near;
  if (near >= 0 && !first && nearT < t - EPS) near = -1; // 이미 지나온 정류장 근처: 도착으로 보지 않는다
  const target = near >= 0 ? nearT : Math.max(pr.t, first ? 0 : t);
  if (!first) for (let p = Math.floor(t + EPS) + 1; p < target; p++) events.push({ type: 'skip', p: p % L });
  t = target % L; atStop = near >= 0;
  if (atStop) events.push({ type: 'arrive', p: near });
  return { t, atStop, first: false, off: false, events };
}
