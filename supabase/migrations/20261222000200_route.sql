-- 캠퍼스 셔틀: 노선 위치 계산
-- src/domain/route.js 와 같은 규칙이다. tests/db/parity.test.js 가 두 구현의 결과를 맞춰 본다.

create or replace function app.n() returns int language sql stable as $$ select count(*)::int from app.stops $$;
create or replace function app.l() returns int language sql stable as $$ select 2 * (app.n() - 1) $$;

create or replace function app.pt_stop(p int) returns int language sql stable as $$
  select case when p <= app.n() - 1 then p else app.l() - p end $$;
create or replace function app.pt_dir(p int) returns int language sql stable as $$
  select case when p < app.n() - 1 then 0 else 1 end $$;
create or replace function app.is_end(p int) returns boolean language sql stable as $$
  select p = 0 or p = app.n() - 1 $$;
create or replace function app.bus_dir(t double precision) returns int language sql stable as $$
  select case when t < app.n() - 1 then 0 else 1 end $$;
create or replace function app.fmod(a double precision, m double precision) returns double precision
  language sql immutable as $$ select a - m * floor(a / m) $$;

-- 남은 구간 수. 서 있는 정류장이면 0, 막 떠났으면 한 바퀴(L)
create or replace function app.dist(t double precision, at_stop boolean, p int) returns double precision
language plpgsql stable as $$
declare d double precision := app.fmod(p - t, app.l());
begin
  if d < 1e-6 or app.l() - d < 1e-9 then return case when at_stop then 0 else app.l() end; end if;
  return d;
end $$;

-- p에서 탈 때까지 지나는 종점 수(몇 번째 다음 편도인가)
create or replace function app.trip_k(t double precision, at_stop boolean, p int) returns int
language plpgsql stable as $$
declare d double precision := app.dist(t, at_stop, p); n int := 0; x double precision; e int;
begin
  if d = 0 then return 0; end if;
  foreach e in array array[0, app.n() - 1] loop
    x := app.fmod(e - t, app.l());
    if x > 1e-6 and x <= d + 1e-9 then n := n + 1; end if;
  end loop;
  return n;
end $$;

-- 구간 시간(분). 최근 운행 기록이 calib_samples개 이상이면 중앙값으로 보정한다
create or replace function app.seg_minutes() returns numeric[] language sql stable as $$
  with c as (select calib_samples, calib_days from app.config),
  obs as (
    select d.point as idx,
           percentile_cont(0.5) within group (order by extract(epoch from a.arrived_at - d.departed_at) / 60) as m,
           count(*) as n
    from app.stop_events d
    join app.stop_events a on a.trip_id = d.trip_id and a.point = ((d.point + 1) % app.l()) and not a.passed and a.arrived_at > d.departed_at
    cross join c
    where d.departed_at is not null and not d.passed and d.departed_at > app.clock() - make_interval(days => c.calib_days)
    group by d.point
  )
  select array_agg(case when o.n >= (select calib_samples from c) then round(o.m::numeric, 2) else s.minutes end order by s.idx)
  from app.segments s left join obs o on o.idx = s.idx
$$;

create or replace function app.eta_min(t double precision, at_stop boolean, p int, mins numeric[] default null)
returns int language plpgsql stable as $$
declare
  m numeric[] := coalesce(mins, app.seg_minutes());
  turn numeric := (select turn_min from app.config);
  ll int := app.l(); base int; k int; acc numeric;
begin
  if app.dist(t, at_stop, p) = 0 then return 0; end if;
  base := floor(t + 1e-6)::int; k := base % ll;
  acc := (1 - greatest(0, t - base))::numeric * m[k + 1];
  k := (k + 1) % ll;
  while k <> p loop
    acc := acc + m[k + 1] + case when app.is_end(k) then turn else 0 end;
    k := (k + 1) % ll;
  end loop;
  return greatest(1, ceil(acc - 1e-6))::int;
end $$;

-- ---------- 좌표 ----------
create or replace function app.metres(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
returns double precision language sql immutable as $$
  select sqrt(power((lng1 - lng2) * cos(radians(36.8)) * 111320, 2) + power((lat1 - lat2) * 111320, 2)) $$;

create or replace function app.segments_fill() returns trigger language plpgsql as $$
declare i int; acc double precision := 0; c double precision[] := array[0::double precision];
begin
  for i in 2 .. array_length(new.lats, 1) loop
    acc := acc + app.metres(new.lats[i - 1], new.lngs[i - 1], new.lats[i], new.lngs[i]);
    c := c || acc;
  end loop;
  new.cum := c;
  return new;
end $$;
create trigger segments_fill before insert or update of lats, lngs on app.segments
  for each row execute function app.segments_fill();

-- 위치 t의 좌표
create or replace function app.pos_at(t double precision, out lat double precision, out lng double precision)
language plpgsql stable as $$
declare s app.segments; i int := floor(t)::int % app.l(); m double precision; k int := 2; f double precision; n int;
begin
  select * into s from app.segments where idx = i;
  n := array_length(s.lats, 1);
  m := (t - floor(t)) * s.cum[n];
  while k < n and s.cum[k] < m loop k := k + 1; end loop;
  f := (m - s.cum[k - 1]) / nullif(s.cum[k] - s.cum[k - 1], 0);
  f := coalesce(f, 0);
  lat := s.lats[k - 1] + (s.lats[k] - s.lats[k - 1]) * f;
  lng := s.lngs[k - 1] + (s.lngs[k] - s.lngs[k - 1]) * f;
end $$;

-- GPS 좌표 → 한 방향 노선 위의 위치 t와 노선까지 거리 d(m)
create or replace function app.project(lat double precision, lng double precision, dir int, out d double precision, out t double precision)
language plpgsql stable as $$
declare
  kx constant double precision := cos(radians(36.8)) * 111320; ky constant double precision := 111320;
  s app.segments; k int; ax double precision; ay double precision; dx double precision; dy double precision;
  f double precision; dd double precision; n int; nn int := app.n();
begin
  d := 'Infinity'; t := 0;
  for s in select * from app.segments where idx >= dir * (nn - 1) and idx < (dir + 1) * (nn - 1) order by idx loop
    n := array_length(s.lats, 1);
    for k in 2 .. n loop
      ax := (s.lngs[k - 1] - lng) * kx; ay := (s.lats[k - 1] - lat) * ky;
      dx := (s.lngs[k] - s.lngs[k - 1]) * kx; dy := (s.lats[k] - s.lats[k - 1]) * ky;
      f := greatest(0, least(1, -(ax * dx + ay * dy) / coalesce(nullif(dx * dx + dy * dy, 0), 1)));
      dd := sqrt(power(ax + f * dx, 2) + power(ay + f * dy, 2));
      if dd < d then
        d := dd;
        t := s.idx + least(0.999, (s.cum[k - 1] + f * sqrt(dx * dx + dy * dy)) / s.cum[n]);
      end if;
    end loop;
  end loop;
end $$;

-- GPS 한 점으로 버스 위치를 옮긴다(상태는 바꾸지 않는다). src/domain/route.js 의 advance()와 같다.
-- events: [{type: depart|skip|arrive, p, passed?, dist?}]
create or replace function app.advance(
  t double precision, at_stop boolean, first_fix boolean, lat double precision, lng double precision,
  out new_t double precision, out new_at_stop boolean, out new_first boolean, out off boolean, out ignored boolean, out events jsonb)
language plpgsql stable as $$
declare
  c app.config; nn int := app.n(); ll int := app.l();
  dir int := app.bus_dir(t); pr_d double precision; pr_t double precision; od double precision; ot double precision; back double precision; here int := -1;
  near int := -1; nd double precision; i int; p int; dd double precision; near_t int; target double precision;
  pa record; pb record;
begin
  select * into c from app.config;
  new_t := t; new_at_stop := at_stop; new_first := first_fix; off := false; ignored := false; events := '[]'::jsonb;
  select x.d, x.t into pr_d, pr_t from app.project(lat, lng, dir) x;
  if pr_d > c.off_m then off := true; return; end if;

  if not first_fix and not at_stop and pr_t < t then
    select * into pa from app.pos_at(t);
    select * into pb from app.pos_at(pr_t);
    back := app.metres(pa.lat, pa.lng, pb.lat, pb.lng);
    if floor(t + 1e-6) = case when dir = 0 then nn - 2 else ll - 1 end and back > c.back_m then
      select x.d, x.t into od, ot from app.project(lat, lng, 1 - dir) x;
    end if;
    if od is null or od > c.off_m then ignored := true; return; end if;
    i := case when dir = 0 then nn - 1 else ll end;
    events := events || jsonb_build_object('type', 'arrive', 'p', i % ll, 'passed', true);
    t := i % ll; at_stop := false; dir := 1 - dir; pr_t := ot;
  end if;

  nd := c.near_m;
  for i in 0 .. nn - 1 loop
    p := (dir * (nn - 1) + i) % ll;
    select app.metres(lat, lng, s.lat, s.lng) into dd from app.stops s where s.idx = app.pt_stop(p);
    if dd < nd then nd := dd; near := p; end if;
  end loop;

  if at_stop then here := floor(t + 1e-6)::int % ll; end if;
  if here >= 0 and not first_fix then
    select app.metres(lat, lng, s.lat, s.lng) into dd from app.stops s where s.idx = app.pt_stop(here);
    if dd < c.leave_m then new_t := t; new_at_stop := at_stop; new_first := false; return; end if;
    events := events || jsonb_build_object('type', 'depart', 'p', here);
  end if;

  near_t := case when near = 0 and dir = 1 then ll else near end;
  if near >= 0 and not first_fix and near_t < t - 1e-6 then near := -1; end if;
  target := case when near >= 0 then near_t else greatest(pr_t, case when first_fix then 0 else t end) end;
  if not first_fix then
    p := floor(t + 1e-6)::int + 1;
    while p < target loop
      events := events || jsonb_build_object('type', 'skip', 'p', p % ll);
      p := p + 1;
    end loop;
  end if;
  new_t := app.fmod(target, ll); new_at_stop := near >= 0; new_first := false;
  if near >= 0 then events := events || jsonb_build_object('type', 'arrive', 'p', near, 'dist', round(nd::numeric, 1)); end if;
end $$;
