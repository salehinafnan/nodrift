-- 0011 - chat: the only way in.
--
-- Every function here is SECURITY DEFINER with an empty search_path, owned by
-- postgres, which has BYPASSRLS on hosted Supabase (checked 2026-12-19). That
-- is what lets them read the forced-RLS, policy-less tables of 0010. Each one
-- takes the caller from auth.uid() and from nowhere else.
--
-- Errors are raised as SQLSTATE P0001 with a stable code in the message
-- (CHAT_*). PostgREST returns them as HTTP 400 with that code in `message`;
-- the client maps codes, never prose.
--
-- LOCK ORDER. Every function that takes more than one lock takes them in
-- this order, and only this order, which is what keeps two of them from
-- waiting on each other:
--
--   1. advisory locks (usernames, then the user)
--   2. chat_profiles rows, sorted by user_id
--   3. the chat_conversations row
--   4. chat_inbox rows, sorted by user_id
--   5. chat_members rows
--
-- SEQ IS COMMIT ORDER. A message's seq is taken by incrementing its
-- conversation's last_seq under that row's lock, held to commit, so seq n+1
-- cannot commit before seq n. A client that has seen seq n has seen every seq
-- below it: no cursor rewind, unlike the records table's five seconds. The
-- inbox version works the same way per user.
--
-- MESSAGES LIVE 24 HOURS (decision D5). Every read filters on
-- created_at > now() - chat_private.ttl(), so a message stops being served at
-- the exact moment; chat_private.purge(), run every minute by 0013, deletes it.
--
-- Idempotent: create or replace throughout; triggers dropped and recreated.

-- ---------------------------------------------------------------------------
-- Helpers. Not reachable through the Data API: only `public` is exposed.

create or replace function chat_private.fail(p_code text, p_detail text default null)
returns void language plpgsql set search_path = '' as $$
begin
  raise exception using errcode = 'P0001', message = p_code, detail = coalesce(p_detail, '');
end $$;

create or replace function chat_private.ms(p_ts timestamptz)
returns bigint language sql immutable set search_path = '' as $$
  select (extract(epoch from p_ts) * 1000)::bigint
$$;

create or replace function chat_private.now_ms()
returns bigint language sql volatile set search_path = '' as $$
  select (extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

create or replace function chat_private.me()
returns uuid language plpgsql stable set search_path = '' as $$
declare v uuid := auth.uid();
begin
  if v is null then perform chat_private.fail('CHAT_NOT_SIGNED_IN'); end if;
  return v;
end $$;

create or replace function chat_private.enabled_for(p_user uuid)
returns boolean language sql stable set search_path = '' as $$
  select coalesce((
    select c.mode = 'on'
        or (c.mode = 'allowlist'
            and exists (select 1 from public.chat_allowlist a where a.user_id = p_user))
      from public.chat_config c where c.id
  ), false)
$$;

create or replace function chat_private.require_enabled(p_user uuid)
returns void language plpgsql stable set search_path = '' as $$
begin
  if not chat_private.enabled_for(p_user) then perform chat_private.fail('CHAT_DISABLED'); end if;
end $$;

-- Fixed window. A refused call rolls back its own increment, so hammering
-- past the limit holds the counter at the limit instead of extending it.
create or replace function chat_private.take(p_user uuid, p_action text, p_max int, p_window interval)
returns void language plpgsql set search_path = '' as $$
declare h int;
begin
  insert into chat_private.rate as r (user_id, action, window_start, hits)
  values (p_user, p_action, clock_timestamp(), 1)
  on conflict (user_id, action) do update
     set window_start = case when r.window_start <= clock_timestamp() - p_window
                             then clock_timestamp() else r.window_start end,
         hits         = case when r.window_start <= clock_timestamp() - p_window
                             then 1 else r.hits + 1 end
  returning hits into h;
  if h > p_max then perform chat_private.fail('CHAT_RATE_LIMITED', p_action); end if;
end $$;

-- Every tunable limit and its default. chat_config.limits overrides any of
-- them without a migration.
create or replace function chat_private.default_limits()
returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_build_object(
    'send_per_minute', 30, 'send_per_day', 2000, 'new_chats_per_day', 30,
    'check_username_per_minute', 30, 'setup_per_hour', 10,
    'set_username_per_hour', 10, 'set_visibility_per_hour', 30,
    'directory_per_minute', 60, 'get_backup_per_hour', 30,
    'rotate_key_per_day', 5, 'block_per_hour', 60)
$$;

create or replace function chat_private.limits()
returns jsonb language sql stable set search_path = '' as $$
  select chat_private.default_limits()
         || coalesce((select jsonb_object_agg(k, v)
                        from public.chat_config c, jsonb_each(c.limits) e(k, v)
                       where c.id and jsonb_typeof(v) = 'number'
                         and chat_private.default_limits() ? k), '{}'::jsonb)
$$;

create or replace function chat_private.lim(p_name text)
returns int language sql stable set search_path = '' as $$
  select (chat_private.limits() ->> p_name)::int
$$;

-- How long a message lives (decision D5). One place, so the read filters, the
-- purge and the number the client is given can never disagree.
create or replace function chat_private.ttl()
returns interval language sql immutable set search_path = '' as $$
  select interval '24 hours'
$$;

create or replace function chat_private.normalize_username(p text)
returns text language sql immutable set search_path = '' as $$
  select lower(btrim(ltrim(btrim(coalesce(p, '')), '@')))
$$;

create or replace function chat_private.username_ok(p text)
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(p ~ '^[a-z][a-z0-9_]{1,18}[a-z0-9]$' and position('__' in p) = 0, false)
$$;

create or replace function chat_private.username_reserved(p text)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from chat_private.reserved_usernames r
     where (r.kind = 'exact' and r.pattern = p)
        or (r.kind = 'contains' and position(r.pattern in p) > 0)
  )
$$;

-- Held by someone other than p_user. A user may always take back a name they
-- released themselves.
create or replace function chat_private.username_held(p text, p_user uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from public.chat_username_holds h
     where h.username = p and h.hold_until > clock_timestamp()
       and h.user_id is distinct from p_user
  )
$$;

create or replace function chat_private.lock(p_key text)
returns void language sql set search_path = '' as $$
  select pg_advisory_xact_lock(hashtextextended('nodrift-chat:' || p_key, 0))
$$;

create or replace function chat_private.check_public_key(p text)
returns void language plpgsql immutable set search_path = '' as $$
begin
  -- An uncompressed P-256 point is 65 bytes starting 0x04: 87 base64url
  -- characters, the first 'B' and the second A-P (the top 4 bits of x).
  -- Whether it is on the curve only the client can check (importKey does).
  if p is null or p !~ '^B[A-P][A-Za-z0-9_-]{85}$' then
    perform chat_private.fail('CHAT_BAD_KEY');
  end if;
end $$;

-- Shape only. The server cannot open a box, so it checks that it is the kind
-- of thing the client will be able to open later, and no bigger than that.
create or replace function chat_private.check_box(p jsonb)
returns void language plpgsql immutable set search_path = '' as $$
begin
  if p is null or jsonb_typeof(p) <> 'object'
     or p->>'v' is distinct from '1'
     or p->>'kdf' is distinct from 'pbkdf2-sha256'
     or coalesce(p->>'iv', '') !~ '^[A-Za-z0-9_-]{16}$'
     -- Postgres caps a regex bound at 255, so length is checked apart.
     -- 100 key versions (the cap) seal to about 40,000 characters.
     or coalesce(length(p->>'ct'), 0) not between 40 and 48000
     or coalesce(p->>'ct', '') !~ '^[A-Za-z0-9_-]+$'
     or coalesce(p->>'salt', '') !~ '^[A-Za-z0-9_-]{22}$'
     -- CASE, because SQL does not promise to evaluate OR left to right; in
     -- parentheses, because PL/pgSQL ends an IF condition at the first THEN.
     or (case when jsonb_typeof(p->'it') = 'number'
              then (p->'it')::numeric not between 600000 and 10000000
                   or (p->'it')::numeric <> trunc((p->'it')::numeric)
              else true end)
  then
    perform chat_private.fail('CHAT_BAD_BACKUP');
  end if;
end $$;

create or replace function chat_private.blocked(p_blocker uuid, p_blocked uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from public.chat_blocks b
     where b.blocker_id = p_blocker and b.blocked_id = p_blocked
  )
$$;

-- What p_viewer may know about p_peer, and nothing more. 'hidden' covers both
-- "p_peer turned visibility off" and "p_peer blocked p_viewer", on purpose:
-- the viewer cannot tell which.
create or replace function chat_private.peer_view(p_viewer uuid, p_peer uuid)
returns jsonb language sql stable set search_path = '' as $$
  select case
    when p.user_id is null then jsonb_build_object('state', 'gone')
    when not chat_private.enabled_for(p.user_id) then jsonb_build_object('state', 'hidden')
    when chat_private.blocked(p_viewer, p_peer) then jsonb_build_object(
      'state', 'blocked',
      'username', case when p.visible then p.username end)
    when not p.visible or chat_private.blocked(p_peer, p_viewer)
      then jsonb_build_object('state', 'hidden')
    else jsonb_build_object(
      'state', 'visible', 'username', p.username, 'key_version', p.key_version)
  end
  from (select 1) one
  left join public.chat_profiles p on p.user_id = p_peer
$$;

create or replace function chat_private.profile_json(p_user uuid)
returns jsonb language sql stable set search_path = '' as $$
  select case when p.user_id is null then null else jsonb_build_object(
    'username', p.username,
    'visible', p.visible,
    'key_version', p.key_version,
    'username_changed_ms', chat_private.ms(p.username_changed_at),
    'created_ms', chat_private.ms(p.created_at)) end
  from (select 1) one
  left join public.chat_profiles p on p.user_id = p_user
$$;

-- The nudge is content-free: the recipient's new inbox version and nothing
-- else, so the copy realtime.messages keeps for three days says only that
-- something changed. realtime.send already swallows its own errors; the
-- handler here also covers a project with no realtime schema at all. A nudge
-- must never be the reason a send fails.
create or replace function chat_private.nudge(p_user uuid, p_version bigint)
returns void language plpgsql set search_path = '' as $$
begin
  if p_user is null or p_version is null then return; end if;
  perform realtime.send(
    jsonb_build_object('v', p_version), 'inbox', 'chat:' || p_user::text, true);
exception when others then
  null;
end $$;

-- Advances a user's inbox and, if given, stamps their member row with the new
-- version. Callers that touch several users call this in user_id order.
create or replace function chat_private.bump(p_user uuid, p_conversation uuid default null)
returns bigint language plpgsql set search_path = '' as $$
declare v bigint;
begin
  update public.chat_inbox set version = version + 1
   where user_id = p_user returning version into v;
  if v is not null and p_conversation is not null then
    update public.chat_members set version = v
     where conversation_id = p_conversation and user_id = p_user;
  end if;
  perform chat_private.nudge(p_user, v);
  return v;
end $$;

-- Somebody's profile changed in a way their partners render: a username,
-- visibility, a key, or leaving. Every partner who still has the conversation
-- is told, and so are the user's own other devices.
create or replace function chat_private.notify_partners(p_user uuid)
returns void language plpgsql set search_path = '' as $$
declare r record;
begin
  for r in
    select s.u, s.conv from (
      select p_user as u, null::uuid as conv
      union all
      select m.user_id, m.conversation_id
        from public.chat_conversations c
        join public.chat_members m
          on m.conversation_id = c.id and m.user_id <> p_user
       where c.user_lo = p_user or c.user_hi = p_user
    ) s
    order by s.u, s.conv nulls first
  loop
    perform chat_private.bump(r.u, r.conv);
  end loop;
end $$;

create or replace function chat_private.unread(p_conversation uuid, p_user uuid, p_after bigint)
returns int language sql stable set search_path = '' as $$
  select count(*)::int from (
    select 1 from public.chat_messages m
     where m.conversation_id = p_conversation and m.seq > p_after
       and m.sender_id <> p_user
       and m.created_at > now() - chat_private.ttl()
     limit 100
  ) x
$$;

-- ---------------------------------------------------------------------------
-- Session start: is chat on for me, who am I on it, where is my inbox.

create or replace function public.chat_bootstrap()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
begin
  if not chat_private.enabled_for(v_me) then
    return jsonb_build_object('enabled', false, 'now_ms', chat_private.now_ms());
  end if;
  return jsonb_build_object(
    'enabled', true,
    'profile', chat_private.profile_json(v_me),
    'has_backup', exists (select 1 from public.chat_key_backups b where b.user_id = v_me),
    'inbox_version', coalesce((select i.version from public.chat_inbox i where i.user_id = v_me), 0),
    'limits', chat_private.limits() || jsonb_build_object(
      'max_chars', 2000, 'username_cooldown_days', 7, 'hold_days', 30,
      'message_ttl_ms', (extract(epoch from chat_private.ttl()) * 1000)::bigint),
    'now_ms', chat_private.now_ms());
end $$;

create or replace function public.chat_check_username(p_username text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  n text := chat_private.normalize_username(p_username);
  v_owner uuid;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.take(v_me, 'check_username', chat_private.lim('check_username_per_minute'), interval '1 minute');
  if not chat_private.username_ok(n) then return 'invalid'; end if;
  if chat_private.username_reserved(n) then return 'reserved'; end if;
  select p.user_id into v_owner from public.chat_profiles p where p.username = n;
  if v_owner = v_me then return 'yours'; end if;
  if v_owner is not null or chat_private.username_held(n, v_me) then return 'taken'; end if;
  return 'available';
end $$;

-- ---------------------------------------------------------------------------
-- Profile.

create or replace function public.chat_setup(
  p_username     text,
  p_visible      boolean,
  p_public_key   text,
  p_password_box jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  n    text := chat_private.normalize_username(p_username);
  p    public.chat_profiles;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.take(v_me, 'setup', chat_private.lim('setup_per_hour'), interval '1 hour');
  perform chat_private.check_public_key(p_public_key);
  perform chat_private.check_box(p_password_box);
  if not chat_private.username_ok(n) then perform chat_private.fail('CHAT_USERNAME_INVALID'); end if;
  if chat_private.username_reserved(n) then perform chat_private.fail('CHAT_USERNAME_RESERVED'); end if;

  perform chat_private.lock('username:' || n);
  perform chat_private.lock('user:' || v_me::text);

  select * into p from public.chat_profiles where user_id = v_me;
  if p.user_id is not null then
    -- A retry of a setup that landed: same name, same current key.
    if p.username = n and exists (
      select 1 from public.chat_identity_keys k
       where k.user_id = v_me and k.version = p.key_version and k.public_key = p_public_key
    ) then
      return public.chat_bootstrap();
    end if;
    perform chat_private.fail('CHAT_ALREADY_SET_UP');
  end if;

  -- Answered, not raised: a raise rolls back the rate counter with
  -- everything else, which would make this an unmetered name probe.
  if exists (select 1 from public.chat_profiles x where x.username = n)
     or chat_private.username_held(n, v_me) then
    return jsonb_build_object('ok', false, 'code', 'CHAT_USERNAME_TAKEN');
  end if;

  -- Keys and the backup belong to the profile (cascade), so someone who left
  -- and came back starts again at version 1. Clients tell a returning
  -- person's keys apart by the public key itself, never by the number.
  insert into public.chat_profiles (user_id, username, visible, key_version)
  values (v_me, n, coalesce(p_visible, true), 1);
  insert into public.chat_identity_keys (user_id, version, suite, public_key)
  values (v_me, 1, 'p256-v1', p_public_key);
  insert into public.chat_key_backups (user_id, key_version, password_box)
  values (v_me, 1, p_password_box);
  delete from public.chat_username_holds h where h.username = n and h.user_id = v_me;
  insert into public.chat_inbox (user_id) values (v_me) on conflict (user_id) do nothing;

  -- Only the person's own other devices: nobody can have a conversation
  -- with a profile that did not exist a moment ago.
  perform chat_private.bump(v_me);
  return public.chat_bootstrap();
end $$;

create or replace function public.chat_set_username(p_username text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  n    text := chat_private.normalize_username(p_username);
  p    public.chat_profiles;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.take(v_me, 'set_username', chat_private.lim('set_username_per_hour'), interval '1 hour');
  if not chat_private.username_ok(n) then perform chat_private.fail('CHAT_USERNAME_INVALID'); end if;
  if chat_private.username_reserved(n) then perform chat_private.fail('CHAT_USERNAME_RESERVED'); end if;

  select * into p from public.chat_profiles where user_id = v_me;
  if p.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  if p.username = n then return public.chat_bootstrap(); end if;

  -- Both names, in a fixed order, so a swap between two people cannot
  -- deadlock and a rename cannot race a setup for the name being released.
  perform chat_private.lock('username:' || least(n, p.username));
  perform chat_private.lock('username:' || greatest(n, p.username));
  select * into p from public.chat_profiles where user_id = v_me for update;

  if p.username_changed_at > clock_timestamp() - interval '7 days' then
    perform chat_private.fail('CHAT_USERNAME_COOLDOWN',
      (chat_private.ms(p.username_changed_at + interval '7 days'))::text);
  end if;
  -- Answered, not raised: a raise rolls back the rate counter with
  -- everything else, which would make this an unmetered name probe.
  if exists (select 1 from public.chat_profiles x where x.username = n)
     or chat_private.username_held(n, v_me) then
    return jsonb_build_object('ok', false, 'code', 'CHAT_USERNAME_TAKEN');
  end if;

  update public.chat_profiles
     set username = n, username_changed_at = clock_timestamp()
   where user_id = v_me;
  insert into public.chat_username_holds (username, user_id, hold_until)
  values (p.username, v_me, clock_timestamp() + interval '30 days')
  on conflict (username) do update
     set user_id = excluded.user_id, hold_until = excluded.hold_until;
  delete from public.chat_username_holds h where h.username = n and h.user_id = v_me;

  perform chat_private.notify_partners(v_me);
  return public.chat_bootstrap();
end $$;

create or replace function public.chat_set_visibility(p_visible boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  p    public.chat_profiles;
begin
  perform chat_private.require_enabled(v_me);
  if p_visible is null then perform chat_private.fail('CHAT_BAD_REQUEST'); end if;
  select * into p from public.chat_profiles where user_id = v_me for update;
  if p.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  if p.visible = p_visible then return public.chat_bootstrap(); end if;
  -- Each toggle wakes every partner; thirty an hour is far past any honest use.
  perform chat_private.take(v_me, 'set_visibility', chat_private.lim('set_visibility_per_hour'), interval '1 hour');
  update public.chat_profiles
     set visible = p_visible, visibility_changed_at = clock_timestamp()
   where user_id = v_me;
  perform chat_private.notify_partners(v_me);
  return public.chat_bootstrap();
end $$;

-- Leaving chat keeps the nodrift account and everything else on it. The
-- profile goes, and with it (cascade) the keys, the backup and every
-- conversation the person was in, for both sides (decision D4). Partners'
-- devices are woken by the conversation trigger; the name is held for 30
-- days by the profile trigger.
create or replace function public.chat_leave()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
begin
  perform chat_private.lock('user:' || v_me::text);
  -- Everything the cascade and its triggers will touch, locked up front in
  -- the lock order, so leaving cannot deadlock with a send, a delete or a
  -- partner leaving at the same moment.
  perform 1 from public.chat_profiles p where p.user_id = v_me for update;
  perform 1 from public.chat_conversations c
   where c.user_lo = v_me or c.user_hi = v_me order by c.id for update;
  perform 1 from public.chat_inbox i
   where i.user_id = v_me
      or i.user_id in (select case when c.user_lo = v_me then c.user_hi else c.user_lo end
                         from public.chat_conversations c
                        where c.user_lo = v_me or c.user_hi = v_me)
   order by i.user_id for update;
  delete from public.chat_profiles where user_id = v_me;
  perform chat_private.gc();
  return jsonb_build_object('left', true);
end $$;

-- ---------------------------------------------------------------------------
-- Keys and backups.

create or replace function public.chat_keys(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me  uuid := chat_private.me();
  mine  public.chat_profiles;
  their public.chat_profiles;
begin
  perform chat_private.require_enabled(v_me);
  if p_user is null then perform chat_private.fail('CHAT_BAD_REQUEST'); end if;
  if p_user <> v_me and not exists (
    select 1 from public.chat_conversations c
     where c.user_lo = least(v_me, p_user) and c.user_hi = greatest(v_me, p_user)
  ) then
    -- No shared conversation: only a peer this caller could start one with.
    select * into mine from public.chat_profiles where user_id = v_me;
    select * into their from public.chat_profiles where user_id = p_user;
    if mine.user_id is null or not mine.visible
       or their.user_id is null or not their.visible
       or not chat_private.enabled_for(p_user)
       or chat_private.blocked(p_user, v_me) then
      perform chat_private.fail('CHAT_PEER_UNAVAILABLE');
    end if;
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'version', k.version, 'suite', k.suite, 'public_key', k.public_key,
             'created_ms', chat_private.ms(k.created_at)) order by k.version)
      from public.chat_identity_keys k where k.user_id = p_user
  ), '[]'::jsonb);
end $$;

create or replace function public.chat_get_backup()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  b    public.chat_key_backups;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.take(v_me, 'get_backup', chat_private.lim('get_backup_per_hour'), interval '1 hour');
  select * into b from public.chat_key_backups where user_id = v_me;
  if b.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  return jsonb_build_object(
    'key_version', b.key_version, 'password_box', b.password_box,
    'updated_ms', chat_private.ms(b.updated_at));
end $$;

-- A new identity key, sealed into a new backup under the current password.
-- The box carries every private key the client still holds in the clear:
-- after a password reset that is only the new one, so the last day's
-- messages stay readable only on devices that already had the old key.
create or replace function public.chat_rotate_key(
  p_public_key   text,
  p_password_box jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  p    public.chat_profiles;
  v_kv int;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.check_public_key(p_public_key);
  perform chat_private.check_box(p_password_box);
  perform chat_private.lock('user:' || v_me::text);
  select * into p from public.chat_profiles where user_id = v_me for update;
  if p.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  -- A retry of a rotation that landed.
  if exists (select 1 from public.chat_identity_keys k
              where k.user_id = v_me and k.version = p.key_version and k.public_key = p_public_key) then
    return public.chat_bootstrap();
  end if;
  perform chat_private.take(v_me, 'rotate_key', chat_private.lim('rotate_key_per_day'), interval '1 day');
  -- The backup carries every stored version. purge() keeps that to the ones
  -- a live message can still need; 100 bounds the box whatever happens.
  if (select count(*) from public.chat_identity_keys k where k.user_id = v_me) >= 100 then
    perform chat_private.fail('CHAT_TOO_MANY_KEYS');
  end if;
  select greatest(coalesce(max(k.version), 0), p.key_version) + 1 into v_kv
    from public.chat_identity_keys k where k.user_id = v_me;
  insert into public.chat_identity_keys (user_id, version, suite, public_key)
  values (v_me, v_kv, 'p256-v1', p_public_key);
  update public.chat_profiles set key_version = v_kv where user_id = v_me;
  insert into public.chat_key_backups (user_id, key_version, password_box)
  values (v_me, v_kv, p_password_box)
  on conflict (user_id) do update
     set key_version = excluded.key_version, password_box = excluded.password_box,
         updated_at = clock_timestamp();
  perform chat_private.notify_partners(v_me);
  return public.chat_bootstrap();
end $$;

-- ---------------------------------------------------------------------------
-- Finding people. Only a visible caller may look, and only visible people
-- are found: the requirement is that visible users discover each other.

create or replace function public.chat_directory(
  p_prefix text default '',
  p_after  text default null,
  p_limit  int  default 30
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me  uuid := chat_private.me();
  q     text := chat_private.normalize_username(p_prefix);
  lim   int  := least(greatest(coalesce(p_limit, 30), 1), 50);
  mine  public.chat_profiles;
  rows  jsonb;
begin
  perform chat_private.require_enabled(v_me);
  perform chat_private.take(v_me, 'directory', chat_private.lim('directory_per_minute'), interval '1 minute');
  select * into mine from public.chat_profiles where user_id = v_me;
  if mine.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  if not mine.visible then perform chat_private.fail('CHAT_SENDER_HIDDEN'); end if;
  if length(q) > 20 or q !~ '^[a-z0-9_]*$' then
    return jsonb_build_object('users', '[]'::jsonb, 'more', false);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'user_id', s.user_id, 'username', s.username,
           'key_version', s.key_version, 'conversation_id', s.conversation_id)
           order by s.username), '[]'::jsonb)
    into rows
    from (
      select p.user_id, p.username, p.key_version, c.id as conversation_id
        from public.chat_profiles p
        left join public.chat_conversations c
          on c.user_lo = least(v_me, p.user_id) and c.user_hi = greatest(v_me, p.user_id)
       where p.visible
         and p.user_id <> v_me
         and starts_with(p.username, q)
         and (p_after is null or p.username > p_after)
         and chat_private.enabled_for(p.user_id)
         and not chat_private.blocked(v_me, p.user_id)
         and not chat_private.blocked(p.user_id, v_me)
       order by p.username
       limit lim + 1
    ) s;
  return jsonb_build_object(
    'users', coalesce((select jsonb_agg(e) from (
                select e from jsonb_array_elements(rows) with ordinality t(e, i)
                 where i <= lim order by i) z), '[]'::jsonb),
    'more', jsonb_array_length(rows) > lim);
end $$;

-- ---------------------------------------------------------------------------
-- Conversations.

-- Get or create the conversation with p_peer. Creating one is invisible to
-- the peer until the first message: their member row is made by chat_send.
create or replace function public.chat_open_direct(p_peer uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  lo   uuid;
  hi   uuid;
  a    public.chat_profiles;
  b    public.chat_profiles;
  c    public.chat_conversations;
begin
  perform chat_private.require_enabled(v_me);
  if p_peer is null or p_peer = v_me then perform chat_private.fail('CHAT_PEER_UNAVAILABLE'); end if;
  lo := least(v_me, p_peer);
  hi := greatest(v_me, p_peer);

  perform 1 from public.chat_profiles x
   where x.user_id in (lo, hi) order by x.user_id for share;
  select * into a from public.chat_profiles where user_id = v_me;
  select * into b from public.chat_profiles where user_id = p_peer;
  if a.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  if not a.visible then perform chat_private.fail('CHAT_SENDER_HIDDEN'); end if;
  if chat_private.blocked(v_me, p_peer) then perform chat_private.fail('CHAT_PEER_BLOCKED'); end if;
  if b.user_id is null or not b.visible or not chat_private.enabled_for(p_peer)
     or chat_private.blocked(p_peer, v_me) then
    perform chat_private.fail('CHAT_PEER_UNAVAILABLE');
  end if;

  select * into c from public.chat_conversations where user_lo = lo and user_hi = hi;
  if c.id is null then
    perform chat_private.take(v_me, 'open_conversation', chat_private.lim('new_chats_per_day'), interval '1 day');
    insert into public.chat_conversations (user_lo, user_hi, created_by)
    values (lo, hi, v_me)
    on conflict (user_lo, user_hi) do nothing
    returning * into c;
    if c.id is null then
      select * into c from public.chat_conversations where user_lo = lo and user_hi = hi;
    end if;
  end if;

  -- A member row made now starts at the conversation's current end.
  insert into public.chat_members (conversation_id, user_id, peer_id, last_read_seq)
  values (c.id, v_me, p_peer, c.last_seq)
  on conflict (conversation_id, user_id) do nothing;

  return jsonb_build_object(
    'conversation_id', c.id,
    'peer_id', p_peer,
    'peer', chat_private.peer_view(v_me, p_peer),
    'peer_public_key', (select k.public_key from public.chat_identity_keys k
                         where k.user_id = p_peer and k.version = b.key_version),
    'last_seq', c.last_seq);
end $$;

create or replace function public.chat_send(
  p_id                    uuid,
  p_conversation          uuid,
  p_sender_key_version    int,
  p_recipient_key_version int,
  p_iv                    text,
  p_ct                    text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me   uuid := chat_private.me();
  v_peer uuid;
  c      public.chat_conversations;
  a      public.chat_profiles;
  b      public.chat_profiles;
  dup    public.chat_messages;
  v_seq  bigint;
  v_at   timestamptz;
  r      record;
begin
  perform chat_private.require_enabled(v_me);
  if p_id is null or p_conversation is null
     or p_iv is null or p_iv !~ '^[A-Za-z0-9_-]{16}$'
     or p_ct is null or length(p_ct) not between 107 and 10774 or p_ct !~ '^[A-Za-z0-9_-]+$'
     -- Padded plaintext is a multiple of 64 bytes, plus the 16-byte tag.
     or ((length(p_ct) * 3 / 4) - 16) % 64 <> 0 then
    perform chat_private.fail('CHAT_BAD_REQUEST');
  end if;

  -- Retried send: the same id from the same sender is the same message.
  select * into dup from public.chat_messages where id = p_id;
  if dup.id is not null then
    if dup.sender_id = v_me and dup.conversation_id = p_conversation then
      return jsonb_build_object('seq', dup.seq, 'at_ms', chat_private.ms(dup.created_at), 'duplicate', true);
    end if;
    perform chat_private.fail('CHAT_BAD_REQUEST', 'id');
  end if;

  select * into c from public.chat_conversations where id = p_conversation;
  if c.id is null or v_me not in (c.user_lo, c.user_hi) then
    perform chat_private.fail('CHAT_NOT_MEMBER');
  end if;
  if not exists (select 1 from public.chat_members m
                  where m.conversation_id = c.id and m.user_id = v_me) then
    perform chat_private.fail('CHAT_NOT_MEMBER');
  end if;
  v_peer := case when c.user_lo = v_me then c.user_hi else c.user_lo end;

  -- Shared locks on both profiles, held to commit. A visibility change, a
  -- block or a key reset takes a stronger lock on the same row, so it either
  -- lands before this send (and the checks below see it) or waits for it.
  perform 1 from public.chat_profiles x
   where x.user_id in (c.user_lo, c.user_hi) order by x.user_id for share;
  select * into a from public.chat_profiles where user_id = v_me;
  select * into b from public.chat_profiles where user_id = v_peer;
  if a.user_id is null then perform chat_private.fail('CHAT_NOT_SET_UP'); end if;
  if not a.visible then perform chat_private.fail('CHAT_SENDER_HIDDEN'); end if;
  if chat_private.blocked(v_me, v_peer) then perform chat_private.fail('CHAT_PEER_BLOCKED'); end if;
  if b.user_id is null or not b.visible or not chat_private.enabled_for(v_peer)
     or chat_private.blocked(v_peer, v_me) then
    perform chat_private.fail('CHAT_PEER_UNAVAILABLE');
  end if;
  if p_sender_key_version is distinct from a.key_version then
    perform chat_private.fail('CHAT_STALE_SENDER_KEY', a.key_version::text);
  end if;
  if p_recipient_key_version is distinct from b.key_version then
    perform chat_private.fail('CHAT_STALE_RECIPIENT_KEY', b.key_version::text);
  end if;

  -- Counted in chat_private.rate, not by counting rows: expiry and deleting
  -- a chat delete rows and must not hand back quota. A refused send rolls back.
  perform chat_private.take(v_me, 'send_min', chat_private.lim('send_per_minute'), interval '1 minute');
  perform chat_private.take(v_me, 'send_day', chat_private.lim('send_per_day'), interval '1 day');

  begin
    update public.chat_conversations
       set last_seq = last_seq + 1, last_message_at = clock_timestamp()
     where id = c.id
    returning last_seq, last_message_at into v_seq, v_at;
    -- Deleted (by the other person) after the checks above and before this
    -- row lock: nothing to send into.
    if v_seq is null then perform chat_private.fail('CHAT_NOT_MEMBER'); end if;
    insert into public.chat_messages
      (conversation_id, seq, id, sender_id, sender_key_version, recipient_key_version, iv, ct, created_at)
    values (c.id, v_seq, p_id, v_me, p_sender_key_version, p_recipient_key_version, p_iv, p_ct, v_at);
  exception when unique_violation then
    -- The same id raced in from another tab or a retry: report the winner.
    select * into dup from public.chat_messages where id = p_id;
    if dup.sender_id = v_me and dup.conversation_id = c.id then
      return jsonb_build_object('seq', dup.seq, 'at_ms', chat_private.ms(dup.created_at), 'duplicate', true);
    end if;
    perform chat_private.fail('CHAT_BAD_REQUEST', 'id');
  end;

  -- Lock order: both inboxes, sorted, before any member row.
  perform 1 from public.chat_inbox i
   where i.user_id in (c.user_lo, c.user_hi) order by i.user_id for update;
  -- The peer's side exists from the first message on, starting just before it.
  insert into public.chat_members (conversation_id, user_id, peer_id, last_read_seq)
  values (c.id, v_peer, v_me, v_seq - 1)
  on conflict (conversation_id, user_id) do nothing;

  for r in select u from unnest(array[c.user_lo, c.user_hi]) u order by u loop
    perform chat_private.bump(r.u, c.id);
  end loop;
  update public.chat_members set last_read_seq = greatest(last_read_seq, v_seq)
   where conversation_id = c.id and user_id = v_me;

  return jsonb_build_object('seq', v_seq, 'at_ms', chat_private.ms(v_at), 'duplicate', false);
end $$;

-- What changed for me since p_cursor. Unchanged costs one primary-key read.
-- The initial load is this with p_cursor = 0, paged while `more`.
create or replace function public.chat_poll(p_cursor bigint default 0, p_limit int default 100)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me   uuid := chat_private.me();
  v      bigint;
  lim    int := least(greatest(coalesce(p_limit, 100), 1), 200);
  rows   jsonb;
  n      int;
begin
  perform chat_private.require_enabled(v_me);
  select i.version into v from public.chat_inbox i where i.user_id = v_me;
  if v is null or v <= coalesce(p_cursor, 0) then
    return jsonb_build_object('version', coalesce(v, 0), 'changes', '[]'::jsonb,
                              'more', false, 'now_ms', chat_private.now_ms());
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.conversation_id, 'peer_id', s.peer_id,
           'peer', chat_private.peer_view(v_me, s.peer_id),
           'last_seq', s.last_seq, 'last_ms', chat_private.ms(s.last_message_at),
           'read', s.last_read_seq,
           'unread', chat_private.unread(s.conversation_id, v_me, s.last_read_seq),
           'v', s.version) order by s.version), '[]'::jsonb),
         count(*)
    into rows, n
    from (
      select m.conversation_id, m.peer_id, m.last_read_seq, m.version,
             c.last_seq, c.last_message_at
        from public.chat_members m
        join public.chat_conversations c on c.id = m.conversation_id
       where m.user_id = v_me and m.version > coalesce(p_cursor, 0)
       order by m.version
       limit lim
    ) s;
  return jsonb_build_object(
    -- When the page is full the cursor advances only as far as this page, so
    -- the next call picks up where it stopped.
    'version', case when n >= lim then (rows -> (n - 1) ->> 'v')::bigint else v end,
    'changes', rows,
    'more', n >= lim,
    -- Every conversation the caller is in. A deleted conversation has no
    -- member row left to report as a change, so this is how a device learns
    -- to drop it: whatever it holds that is not listed here is gone.
    'ids', coalesce((select jsonb_agg(m.conversation_id order by m.conversation_id)
                       from public.chat_members m where m.user_id = v_me), '[]'::jsonb),
    'me', chat_private.profile_json(v_me),
    'now_ms', chat_private.now_ms());
end $$;

create or replace function public.chat_fetch(
  p_conversation uuid,
  p_after        bigint default null,
  p_before       bigint default null,
  p_limit        int    default 50
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  m    public.chat_members;
  c    public.chat_conversations;
  lim  int := least(greatest(coalesce(p_limit, 50), 1), 200);
  rows jsonb;
  n    int;
begin
  perform chat_private.require_enabled(v_me);
  select * into m from public.chat_members where conversation_id = p_conversation and user_id = v_me;
  if m.user_id is null then perform chat_private.fail('CHAT_NOT_MEMBER'); end if;
  select * into c from public.chat_conversations where id = p_conversation;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.id, 'seq', s.seq, 'mine', s.sender_id = v_me,
           'skv', s.sender_key_version, 'rkv', s.recipient_key_version,
           'iv', s.iv, 'ct', s.ct, 'at_ms', chat_private.ms(s.created_at))
           order by s.seq), '[]'::jsonb),
         count(*)
    into rows, n
    from (
      select * from public.chat_messages x
       where x.conversation_id = p_conversation
         and x.seq > coalesce(p_after, 0)
         and (p_before is null or x.seq < p_before)
         and x.created_at > now() - chat_private.ttl()
       order by case when p_before is null then x.seq end asc,
                case when p_before is not null then x.seq end desc
       limit lim
    ) s;
  return jsonb_build_object(
    'messages', rows, 'more', n >= lim,
    'last_seq', c.last_seq, 'read', m.last_read_seq);
end $$;

-- Monotonic: a device that read less cannot move the marker back, so two
-- devices reading at once end at the further of the two.
create or replace function public.chat_mark_read(p_conversation uuid, p_seq bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  m    public.chat_members;
  c    public.chat_conversations;
  t    bigint;
begin
  perform chat_private.require_enabled(v_me);
  select * into m from public.chat_members where conversation_id = p_conversation and user_id = v_me;
  if m.user_id is null then perform chat_private.fail('CHAT_NOT_MEMBER'); end if;
  select * into c from public.chat_conversations where id = p_conversation;
  if c.id is null then perform chat_private.fail('CHAT_NOT_MEMBER'); end if;
  t := least(greatest(coalesce(p_seq, 0), 0), c.last_seq);
  if t <= m.last_read_seq then
    return jsonb_build_object('read', m.last_read_seq);
  end if;
  -- inbox before member row: the lock order.
  perform chat_private.bump(v_me, null);
  update public.chat_members
     set last_read_seq = greatest(last_read_seq, t),
         version = (select i.version from public.chat_inbox i where i.user_id = v_me)
   where conversation_id = p_conversation and user_id = v_me
  returning last_read_seq into t;
  return jsonb_build_object('read', t);
end $$;

-- Delete for both (decision D4, applied to the delete button too): the
-- conversation, every message in it and both member rows. Both people's
-- devices drop it at their next poll (chat_poll's ids). Deleting one that is
-- already gone succeeds, so a retry after a lost response is harmless.
create or replace function public.chat_delete_conversation(p_conversation uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  c    public.chat_conversations;
begin
  perform chat_private.require_enabled(v_me);
  select * into c from public.chat_conversations where id = p_conversation for update;
  if c.id is null then return jsonb_build_object('deleted', true); end if;
  if not exists (select 1 from public.chat_members m
                  where m.conversation_id = c.id and m.user_id = v_me) then
    perform chat_private.fail('CHAT_NOT_MEMBER');
  end if;
  -- Inbox rows before member rows, the lock order: the trigger bumps them.
  perform 1 from public.chat_inbox i
   where i.user_id in (c.user_lo, c.user_hi) order by i.user_id for update;
  delete from public.chat_conversations where id = c.id;
  return jsonb_build_object('deleted', true);
end $$;

-- ---------------------------------------------------------------------------
-- Blocking. The blocked person is not told; to them the blocker looks hidden.

create or replace function public.chat_block(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  conv uuid;
begin
  perform chat_private.require_enabled(v_me);
  if p_user is null or p_user = v_me then perform chat_private.fail('CHAT_BAD_REQUEST'); end if;
  if not exists (select 1 from auth.users u where u.id = p_user) then
    perform chat_private.fail('CHAT_PEER_UNAVAILABLE');
  end if;
  perform chat_private.take(v_me, 'block', chat_private.lim('block_per_hour'), interval '1 hour');
  -- Exclusive on both profiles, so no send between the two is mid-flight.
  perform 1 from public.chat_profiles x
   where x.user_id in (v_me, p_user) order by x.user_id for no key update;
  insert into public.chat_blocks (blocker_id, blocked_id) values (v_me, p_user)
  on conflict do nothing;
  select c.id into conv from public.chat_conversations c
   where c.user_lo = least(v_me, p_user) and c.user_hi = greatest(v_me, p_user);
  perform chat_private.bump(v_me, conv);
  return jsonb_build_object('blocked', true);
end $$;

create or replace function public.chat_unblock(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
  conv uuid;
begin
  perform chat_private.require_enabled(v_me);
  delete from public.chat_blocks where blocker_id = v_me and blocked_id = p_user;
  if found then
    select c.id into conv from public.chat_conversations c
     where c.user_lo = least(v_me, p_user) and c.user_hi = greatest(v_me, p_user);
    perform chat_private.bump(v_me, conv);
  end if;
  return jsonb_build_object('blocked', false);
end $$;

create or replace function public.chat_blocks()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := chat_private.me();
begin
  perform chat_private.require_enabled(v_me);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'user_id', b.blocked_id,
             'username', case when p.visible then p.username end,
             'since_ms', chat_private.ms(b.created_at)) order by b.created_at desc)
      from public.chat_blocks b
      left join public.chat_profiles p on p.user_id = b.blocked_id
     where b.blocker_id = v_me
  ), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------------
-- Triggers.

-- Housekeeping with nothing to do with messages: expired name holds. Called
-- on leave and by purge().
create or replace function chat_private.gc()
returns void language plpgsql set search_path = '' as $$
begin
  delete from public.chat_username_holds h where h.hold_until <= clock_timestamp();
end $$;

-- Run every minute by 0013. Messages past the TTL go for good (reads stopped
-- serving them at the exact moment); so do key versions no live message can
-- name, stale rate windows and expired name holds. Safe at any time, and
-- from two sessions at once.
create or replace function chat_private.purge()
returns jsonb language plpgsql set search_path = '' as $$
declare
  v_msgs int;
  v_keys int;
begin
  delete from public.chat_messages m where m.created_at <= now() - chat_private.ttl();
  get diagnostics v_msgs = row_count;
  -- A message names the key versions that were current when it landed. Once
  -- the next version is a TTL old (plus an hour of slack), nothing live can
  -- name the one before it.
  delete from public.chat_identity_keys k
   where exists (select 1 from public.chat_identity_keys nk
                  where nk.user_id = k.user_id and nk.version > k.version
                    and nk.created_at <= now() - chat_private.ttl() - interval '1 hour');
  get diagnostics v_keys = row_count;
  delete from chat_private.rate r where r.window_start < now() - interval '2 days';
  perform chat_private.gc();
  -- pg_cron keeps a row for every run, forever; keep one day of them. In a
  -- block of its own, so a database without pg_cron, or without the right to
  -- prune its log, still purges messages.
  begin
    delete from cron.job_run_details d where d.end_time < now() - interval '1 day';
  exception when others then
    null;
  end;
  return jsonb_build_object('messages', v_msgs, 'keys', v_keys);
end $$;

-- A profile went: leaving chat, or the account being deleted (cascade). Its
-- conversations went with it, and their trigger woke both members. The name
-- is held, and the person's own other devices are told.
create or replace function chat_private.on_profile_deleted()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.chat_username_holds (username, user_id, hold_until)
  values (old.username, old.user_id, clock_timestamp() + interval '30 days')
  on conflict (username) do update
     set user_id = excluded.user_id, hold_until = excluded.hold_until;
  perform chat_private.notify_partners(old.user_id);
  return null;
end $$;

drop trigger if exists chat_profiles_deleted on public.chat_profiles;
create trigger chat_profiles_deleted after delete on public.chat_profiles
  for each row execute function chat_private.on_profile_deleted();

-- A conversation is about to go, for both people: wake every member so their
-- devices drop it. BEFORE, because the member rows go with the row itself.
create or replace function chat_private.on_conversation_deleting()
returns trigger language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select m.user_id from public.chat_members m
            where m.conversation_id = old.id order by m.user_id loop
    perform chat_private.bump(r.user_id);
  end loop;
  return old;
end $$;

drop trigger if exists chat_conversations_deleting on public.chat_conversations;
create trigger chat_conversations_deleting before delete on public.chat_conversations
  for each row execute function chat_private.on_conversation_deleting();

-- ---------------------------------------------------------------------------
-- Who may call what. Supabase's default privileges grant EXECUTE on every new
-- public function to anon as well, so this is not optional.

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace and p.proname like 'chat\_%'
  loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p
     where p.pronamespace = 'chat_private'::regnamespace
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;

-- Verification. Expect every chat_ function with authenticated only.
--
-- select p.proname, array_agg(distinct a.grantee::regrole::text)
--   from pg_proc p, aclexplode(p.proacl) a
--  where p.pronamespace = 'public'::regnamespace and p.proname like 'chat\_%'
--  group by 1 order by 1;
