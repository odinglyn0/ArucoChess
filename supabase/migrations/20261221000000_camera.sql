create extension if not exists pg_cron;

create table if not exists public.chess_sessions (
    id uuid primary key default gen_random_uuid(),
    invite_hash text,
    challenge text,
    ticket uuid,
    device_hash text,
    expires_at timestamptz not null default now() + interval '2 minutes',
    command jsonb,
    revision bigint not null default 0,
    applied bigint not null default 0,
    report jsonb
);
alter table public.chess_sessions enable row level security;
revoke all on public.chess_sessions from public, anon, authenticated;
grant select, insert, delete, update on public.chess_sessions to service_role;

create or replace function public.chess_claim(sid uuid, invite text, proof text) returns uuid
language sql security definer set search_path = '' as $$
    update public.chess_sessions
    set invite_hash = null, challenge = proof, ticket = gen_random_uuid(), expires_at = now() + interval '30 seconds'
    where id = sid and expires_at > now() and length(proof) = 64
        and invite_hash = encode(sha256(convert_to(invite, 'UTF8')), 'hex')
    returning ticket
$$;

create or replace function public.chess_redeem(sid uuid, code uuid, verifier text, device text) returns boolean
language sql security definer set search_path = '' as $$
    update public.chess_sessions
    set ticket = null, challenge = null, device_hash = device, expires_at = now() + interval '20 seconds'
    where id = sid and expires_at > now() and ticket = code and length(device) = 64
        and challenge = encode(sha256(convert_to(verifier, 'UTF8')), 'hex')
    returning true
$$;

create or replace function public.chess_pulse(sid uuid, token text, ack bigint, observation jsonb) returns jsonb
language sql security definer set search_path = '' as $$
    update public.chess_sessions
    set expires_at = now() + interval '20 seconds', applied = ack, report = observation
    where id = sid and expires_at > now() and ack between applied and revision
        and device_hash = encode(sha256(convert_to(token, 'UTF8')), 'hex')
    returning jsonb_build_object('revision', revision, 'command', case when revision > ack then command end)
$$;

create or replace function public.chess_end(sid uuid, token text) returns boolean
language sql security definer set search_path = '' as $$
    delete from public.chess_sessions where id = sid
        and device_hash = encode(sha256(convert_to(token, 'UTF8')), 'hex')
    returning true
$$;

revoke all on function public.chess_claim(uuid,text,text), public.chess_redeem(uuid,uuid,text,text),
    public.chess_pulse(uuid,text,bigint,jsonb), public.chess_end(uuid,text) from public, authenticated;
grant execute on function public.chess_claim(uuid,text,text), public.chess_redeem(uuid,uuid,text,text),
    public.chess_pulse(uuid,text,bigint,jsonb), public.chess_end(uuid,text) to anon;

select cron.schedule('chess-expiry','* * * * *', $task$delete from public.chess_sessions where expires_at <= now()$task$);
