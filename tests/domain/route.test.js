import { describe, it, expect } from 'vitest';
import { createRoute, advance } from '../../src/domain/route.js';
import { DEFAULT_STOPS, DEFAULT_PATH, DEFAULT_SEG } from '../../src/domain/route-data.js';

const R = createRoute({ stops: DEFAULT_STOPS, path: DEFAULT_PATH, seg: DEFAULT_SEG });
const at = s => DEFAULT_STOPS[s].at;
// 두 좌표 사이를 f 비율로
const lerp = (a, b, f) => [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f];

describe('승차 지점', () => {
  it('정류장·방향과 지점이 서로 바뀐다', () => {
    for (let s = 0; s < R.N; s++) for (const d of [0, 1]) if (R.validDir(s, d)) {
      const p = R.pointOf(s, d);
      expect(R.ptStop(p)).toBe(s);
      expect(R.ptDir(p)).toBe(d === 1 && s === R.N - 1 ? 1 : d === 0 && s === R.N - 1 ? 1 : d);
    }
    expect(R.L).toBe(12);
    expect(R.validDir(0, 1)).toBe(false);
    expect(R.validDir(R.N - 1, 0)).toBe(false);
  });
});

describe('거리·편도·도착 시간', () => {
  it('정차 중이면 거리 0, 막 떠났으면 한 바퀴', () => {
    expect(R.dist({ t: 3, atStop: true }, 3)).toBe(0);
    expect(R.dist({ t: 3, atStop: false }, 3)).toBe(12);
    expect(R.dist({ t: 2.5, atStop: false }, 4)).toBeCloseTo(1.5);
  });
  it('종점을 지나면 다음 편도', () => {
    expect(R.trip({ t: 2.5 }, 4)).toBe(0);
    expect(R.trip({ t: 4.5 }, 8)).toBe(1);      // 아캠(6)을 지나 천캠행
    expect(R.trip({ t: 4.5 }, 6)).toBe(1);      // 종점에서 타면 그 종점에서 시작하는 편도
    expect(R.trip({ t: 0.5 }, 0)).toBe(2);
    expect(R.trip({ t: 6, atStop: true }, 6)).toBe(0);
  });
  it('도착 시간은 남은 구간 시간과 종점 회차 시간의 합', () => {
    expect(R.etaMin({ t: 2.5 }, 4)).toBe(Math.ceil(0.5 * 5 + 4));
    expect(R.etaMin({ t: 5, atStop: true }, 7)).toBe(12 + 2 + 11);
    expect(R.etaMin({ t: 3, atStop: true }, 3)).toBe(0);
    expect(R.etaMin({ t: 11.99999995 }, 1)).toBe(7);
  });
  it('보정된 구간 시간을 쓸 수 있다', () => {
    const m = DEFAULT_SEG.map(x => x * 2);
    expect(R.etaMin({ t: 2.5 }, 4, m)).toBe(Math.ceil(0.5 * 10 + 8));
  });
});

describe('GPS로 위치 옮기기', () => {
  const start = { t: 0, atStop: true, first: true };
  it('출발 종점에서 첫 위치를 잡는다', () => {
    const r = advance(R, start, at(0));
    expect(r).toMatchObject({ t: 0, atStop: true, first: false, off: false });
    expect(r.events).toEqual([{ type: 'arrive', p: 0 }]);
  });
  it('정류장 반경 안에서는 계속 정차 중', () => {
    const r = advance(R, { t: 0, atStop: true, first: false }, lerp(at(0), DEFAULT_PATH[0][1], 1));
    expect(r.events).toEqual([]);
    expect(r.atStop).toBe(true);
  });
  it('정류장을 떠나면 depart, 다음 정류장에 들어오면 arrive', () => {
    const mid = DEFAULT_PATH[0][10];
    const a = advance(R, { t: 0, atStop: true, first: false }, mid);
    expect(a.events).toEqual([{ type: 'depart', p: 0 }]);
    expect(a.atStop).toBe(false);
    expect(a.t).toBeGreaterThan(0.3);
    const b = advance(R, a, at(1));
    expect(b.events).toEqual([{ type: 'arrive', p: 1 }]);
    expect(b.t).toBe(1);
  });
  it('정류장을 놓치면 skip', () => {
    const r = advance(R, { t: 0.5, atStop: false, first: false }, at(3));
    expect(r.events).toEqual([{ type: 'skip', p: 1 }, { type: 'skip', p: 2 }, { type: 'arrive', p: 3 }]);
  });
  it('반대 종점에 도착하면 방향이 바뀐다', () => {
    const r = advance(R, { t: 5.5, atStop: false, first: false }, at(6));
    expect(r.events).toEqual([{ type: 'arrive', p: 6 }]);
    expect(R.busDir(r)).toBe(1);
  });
  it('천캠행 끝 종점은 지점 0, 위치는 0으로 돌아간다', () => {
    const r = advance(R, { t: 11.5, atStop: false, first: false }, at(0));
    expect(r.events).toEqual([{ type: 'arrive', p: 0 }]);
    expect(r.t).toBe(0);
  });
  it('노선에서 멀면 off', () => {
    expect(advance(R, { t: 2.5, atStop: false, first: false }, [36.9, 127.3]).off).toBe(true);
  });
  it('작은 역행은 GPS 흔들림으로 무시한다', () => {
    const p = R.posAt(2.6), r = advance(R, { t: 2.7, atStop: false, first: false }, p);
    expect(r.ignored).toBe(true);
    expect(r.t).toBe(2.7);
  });
  it('이미 지나온 정류장 근처 흔들림은 도착이 아니다', () => {
    const r = advance(R, { t: 2.02, atStop: false, first: false }, R.posAt(2.03));
    expect(r.events).toEqual([]);
    expect(r.atStop).toBe(false);
  });
  it('종점 도착을 놓치고 돌아오는 중이면 종점을 지난 것으로 본다', () => {
    // 아캠행 5.9 근처였는데, 다음 점이 천캠행 6.3 위치(같은 길을 거꾸로)
    const r = advance(R, { t: 5.9, atStop: false, first: false }, R.posAt(6.3));
    expect(r.events[0]).toEqual({ type: 'arrive', p: 6, passed: true });
    expect(R.busDir(r)).toBe(1);
    expect(r.t).toBeGreaterThan(6);
  });
});
