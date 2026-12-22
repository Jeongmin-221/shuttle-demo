-- 캠퍼스 셔틀: 테이블
-- 모든 테이블은 app 스키마에 둔다. app 스키마는 API(PostgREST)로 노출하지 않고,
-- 브라우저는 public 스키마의 함수(RPC)만 부른다. 권한은 0004에서 정한다.

create schema if not exists app;

-- 시간 포트. 테스트에서 이 함수만 바꿔 시간을 움직인다.
create or replace function app.clock() returns timestamptz language sql stable as $$ select now() $$;

-- ---------- 설정 ----------
-- '사람이 정해야 하는 것'에 해당하는 값은 지금은 데모 가정값이다(README 참고). 운영자가 ops_update_config로 바꾼다.
create table app.config (
  id boolean primary key default true check (id),
  capacity int not null default 40 check (capacity > 0),          -- 차량 기본 좌석 수 [가정값]
  reservable_seats int check (reservable_seats > 0),              -- 예약 가능한 좌석 번호 1..n, 나머지는 현장 승차석. null = 전부 [가정값]
  max_active_per_user int not null default 1 check (max_active_per_user > 0), -- 1인 동시 예약 수 [가정값]
  booking_window_min int check (booking_window_min > 0),          -- 도착 n분 이내 버스만 예약. null = 제한 없음 [가정값]
  cancel_deadline_min int not null default 0 check (cancel_deadline_min >= 0), -- 도착 n분 전까지만 취소 [가정값]
  noshow_limit int check (noshow_limit > 0),                      -- 최근 noshow_days일 미탑승 n회면 예약 제한. null = 없음 [가정값]
  noshow_days int not null default 7 check (noshow_days > 0),
  turn_min numeric not null default 2,                            -- 종점 회차 시간(분)
  near_m int not null default 120,                                -- 정류장 도착 판정 거리 [실주행으로 조정]
  leave_m int not null default 180,                               -- 정류장 출발 판정 거리 [실주행으로 조정]
  off_m int not null default 400,                                 -- 노선 이탈 판정 거리
  back_m int not null default 250,                                -- 종점을 놓친 것으로 볼 역행 거리
  max_accuracy_m int not null default 100,                        -- 이보다 오차가 큰 좌표는 위치 판정에 쓰지 않는다
  gps_stale_s int not null default 60,                            -- 이 시간 동안 좌표가 없으면 위치 불명(예약 중지)
  gps_end_s int not null default 300,                             -- 이 시간 동안 좌표가 없으면 운행 종료
  late_fix_s int not null default 30,                             -- 측정 후 이보다 늦게 도착한 좌표는 위치 판정에 쓰지 않는다
  skip_grace_min int not null default 10,                         -- 정류장을 놓쳤을 때 미탑승 확정까지 유예(분)
  token_ttl_s int not null default 60,                            -- 승차권 QR 유효 시간
  code_fail_limit int not null default 5,                         -- 6자리 코드 실패 허용 횟수
  code_fail_window_s int not null default 300,
  service_start time,                                             -- 운행 시간(이 밖에는 위치를 받지 않는다). null = 제한 없음 [가정값]
  service_end time,
  position_days int not null default 30,                          -- 위치 기록 보관 일수 [사람이 정할 것]
  record_days int not null default 180,                           -- 예약·이용 기록 보관 일수(지나면 사용자와 분리) [사람이 정할 것]
  login_id_pattern text not null default '^[0-9]{8}$',            -- 학번 형식 [가정값]
  calib_samples int not null default 5,                           -- 구간 시간 보정에 필요한 최소 운행 기록 수
  calib_days int not null default 14
);
insert into app.config default values;

-- ---------- 노선 ----------
create table app.stops (
  idx smallint primary key check (idx >= 0),
  code text not null unique,                 -- QR 주소의 ?stop= 값
  name text not null,
  lat double precision not null,
  lng double precision not null,
  estimated boolean not null default true    -- 실제 승차 위치로 확인되면 false
);

-- 구간 idx는 승차 지점 idx에서 idx+1로 가는 길. 0~N-2 아캠행, N-1~L-1 천캠행
create table app.segments (
  idx smallint primary key check (idx >= 0),
  minutes numeric not null check (minutes > 0),  -- 계획 운행 시간. 실제 기록이 쌓이면 seg_minutes()가 보정한다
  lats double precision[] not null,
  lngs double precision[] not null,
  cum double precision[],                        -- 누적 거리(m), 트리거가 채운다
  check (array_length(lats, 1) = array_length(lngs, 1) and array_length(lats, 1) >= 2)
);

create table app.buses (
  id text primary key,
  name text not null,
  capacity int check (capacity > 0),            -- null = config.capacity
  active boolean not null default true,         -- 운행 가능 차량
  spare boolean not null default false          -- 예비 차량(운영자가 켜야 운행)
);

-- ---------- 사람 ----------
create table app.profiles (
  user_id uuid primary key references auth.users (id) on delete cascade,
  login_id text not null unique,                 -- 학번(기사·운영자는 발급한 아이디)
  name text not null,
  role text not null default 'student' check (role in ('student', 'driver', 'ops')),
  blocked boolean not null default false,
  consent_at timestamptz,                        -- 개인정보 수집·이용 동의 시각
  created_at timestamptz not null default app.clock()
);

-- 기사에게 배정된 차량
create table app.driver_buses (
  user_id uuid not null references app.profiles (user_id) on delete cascade,
  bus_id text not null references app.buses (id) on delete cascade,
  primary key (user_id, bus_id)
);

-- ---------- 운행 ----------
-- 편도 운행 1회가 1행. seq는 차량별로 1씩 늘어난다. 예약은 아직 시작 안 한 다음 편도(planned)에도 걸 수 있다.
create table app.trips (
  id bigint generated always as identity primary key,
  bus_id text not null references app.buses (id),
  seq int not null,
  dir smallint not null check (dir in (0, 1)),
  status text not null default 'planned' check (status in ('planned', 'running', 'done', 'cancelled')),
  onboard int not null default 0 check (onboard >= 0),  -- 지금 타고 있는 인원(예약 승차 + 현장 승차)
  started_at timestamptz,
  ended_at timestamptz,
  unique (bus_id, seq)
);

-- 기사 한 명이 GPS를 켜고 운행한 한 번
create table app.drives (
  id bigint generated always as identity primary key,
  bus_id text not null references app.buses (id),
  driver_id uuid references app.profiles (user_id) on delete set null,
  started_at timestamptz not null default app.clock(),
  ended_at timestamptz,
  end_reason text
);
create unique index drives_one_active on app.drives (bus_id) where ended_at is null;

-- 차량의 현재 상태(서버 내부). 화면에는 snapshot()으로만 나간다
create table app.bus_live (
  bus_id text primary key references app.buses (id) on delete cascade,
  drive_id bigint references app.drives (id),
  trip_id bigint references app.trips (id),
  t double precision not null default 0,
  at_stop boolean not null default false,
  first_fix boolean not null default true,      -- 운행 시작 후 노선 위 첫 위치를 아직 못 잡음
  lat double precision, lng double precision, acc real,
  fix_at timestamptz,                           -- 위치 판정에 쓴 마지막 좌표의 측정 시각
  seen_at timestamptz,                          -- 아무 좌표든 마지막으로 받은 시각
  off_route boolean not null default false
);

-- 실시간 알림용 행. 바뀔 때마다 version이 오르고, 화면은 이걸 구독하다가 snapshot()을 다시 부른다.
-- 위치·예약 같은 내용은 담지 않는다(구독은 누구나 할 수 있으므로).
create table public.live_bus (
  bus_id text primary key,
  version bigint not null default 0,
  updated_at timestamptz not null default now()
);

-- ---------- 예약 ----------
create table app.reservations (
  id uuid primary key default gen_random_uuid(),
  trip_id bigint not null references app.trips (id),
  user_id uuid references app.profiles (user_id) on delete set null,  -- 보관 기간이 지나면 null
  point smallint not null,
  seat smallint not null check (seat > 0),
  code text not null,                    -- 6자리 확인 코드(카메라·통신이 안 될 때)
  status text not null default 'reserved'
    check (status in ('reserved', 'missed', 'boarded', 'cancelled', 'noshow')),
  -- missed: 버스가 서지 않고 지나침(GPS 끊김일 수 있음). 기사가 승차 확인하거나 유예 후 noshow
  auto boolean not null default false,   -- 대기 신청에서 자동 배정
  created_at timestamptz not null default app.clock(),
  missed_at timestamptz,
  resolved_at timestamptz,
  cancel_reason text
);
-- 바꾸면 안 되는 규칙: 한 편도 운행에서 한 좌석의 유효한 예약은 하나뿐
create unique index reservations_seat_once on app.reservations (trip_id, seat)
  where status in ('reserved', 'missed', 'boarded');
create index reservations_user on app.reservations (user_id, status);
create index reservations_trip on app.reservations (trip_id, status);

-- 승차권 QR용 1회용 토큰(해시만 저장)
create table app.boarding_tokens (
  token_hash bytea primary key,
  reservation_id uuid not null references app.reservations (id) on delete cascade,
  expires_at timestamptz not null,
  used_at timestamptz
);

create table app.waitlist (
  id bigint generated always as identity primary key,
  user_id uuid not null unique references app.profiles (user_id) on delete cascade,
  point smallint not null,
  created_at timestamptz not null default app.clock()
);

create table app.checkin_failures (
  id bigint generated always as identity primary key,
  driver_id uuid not null,
  at timestamptz not null default app.clock()
);
create index checkin_failures_driver on app.checkin_failures (driver_id, at);

-- ---------- 기록 ----------
create table app.bus_positions (
  id bigint generated always as identity primary key,
  bus_id text not null,
  drive_id bigint,
  lat double precision not null, lng double precision not null, acc real,
  measured_at timestamptz not null,
  received_at timestamptz not null default app.clock(),
  t double precision,
  note text                               -- applied / late / inaccurate / off_route / ignored
);
create index bus_positions_at on app.bus_positions (received_at);

-- 정류장 도착·출발. 구간 시간 보정과 도착 판정 거리 조정에 쓴다
create table app.stop_events (
  id bigint generated always as identity primary key,
  trip_id bigint not null references app.trips (id),
  bus_id text not null,
  point smallint not null,
  arrived_at timestamptz,
  departed_at timestamptz,
  passed boolean not null default false,  -- 서지 않고 지나침
  arrive_dist_m double precision          -- 도착 판정 때 정류장까지 거리
);
create index stop_events_trip on app.stop_events (trip_id, point);

-- 도착 예정 시간 예측과 실제(오차 측정)
create table app.eta_log (
  id bigint generated always as identity primary key,
  trip_id bigint not null,
  point smallint not null,
  predicted_at timestamptz not null,
  predicted_arrival timestamptz not null,
  actual_arrival timestamptz
);
create index eta_log_trip on app.eta_log (trip_id, point);

-- 통계용 사건: reserve, cancel, board, noshow, walkon, walkoff, wait
create table app.events (
  id bigint generated always as identity primary key,
  at timestamptz not null default app.clock(),
  kind text not null,
  point smallint,
  bus_id text,
  n int not null default 1
);
create index events_at on app.events (at);

-- 사용자에게 보여줄 알림과 '최근 이용'
create table app.notices (
  id bigint generated always as identity primary key,
  user_id uuid not null references app.profiles (user_id) on delete cascade,
  at timestamptz not null default app.clock(),
  kind text not null,        -- reserved, auto, boarded, noshow, missed, cancelled, service_ended, soon, info
  text text not null,
  pushed_at timestamptz      -- 푸시로 보낸 시각
);
create index notices_user on app.notices (user_id, at desc);

create table app.audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default app.clock(),
  actor uuid,
  action text not null,
  detail jsonb
);

create table app.client_errors (
  id bigint generated always as identity primary key,
  at timestamptz not null default app.clock(),
  user_id uuid,
  message text,
  stack text,
  url text,
  ua text
);
