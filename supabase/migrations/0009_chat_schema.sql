-- 0009 - chat: tables and indexes.
--
-- Text-only, end-to-end encrypted, one-to-one chat between nodrift accounts.
-- The server stores ciphertext and the metadata needed to route it; it never
-- holds a key that opens a message. Every write goes through a function in
-- 0011, and 0010 closes the tables to direct access, so the rules below are
-- enforced by Postgres whatever a client does.
--
-- Idempotent. RUN 0009-0012 BEFORE DEPLOYING THE index.html THAT USES THEM.
--
-- Two rules from Afnan's decisions shape the keys below. A conversation
-- belongs to both people or to nobody (D4): it references both profiles with
-- ON DELETE CASCADE, so leaving chat or deleting the account takes every
-- conversation, member row and message of that person with it, for both
-- sides. Messages live exactly 24 hours (D5): every read filters on
-- created_at and chat_private.purge() (0011, run every minute by 0013)
-- deletes them for good.

create schema if not exists chat_private;

-- ---------------------------------------------------------------------------
-- Kill switch and beta gate. One row. 'off' answers every chat call with
-- CHAT_DISABLED, 'allowlist' admits only chat_allowlist, 'on' admits everyone.
create table if not exists public.chat_config (
  id         boolean primary key default true check (id),
  mode       text not null default 'off' check (mode in ('off', 'allowlist', 'on')),
  -- Overrides for chat_private.default_limits(), e.g. '{"send_per_minute": 60}'.
  -- A limit of 0 switches that one action off.
  limits     jsonb not null default '{}'::jsonb check (jsonb_typeof(limits) = 'object'),
  updated_at timestamptz not null default now()
);
insert into public.chat_config (id) values (true) on conflict (id) do nothing;

create table if not exists public.chat_allowlist (
  user_id  uuid primary key references auth.users on delete cascade,
  added_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- A nodrift account becomes a chat user only by creating this row. auth.users
-- is shared with sqldrill, so "has an account" is not "is on chat".
create table if not exists public.chat_profiles (
  user_id               uuid primary key references auth.users on delete cascade,
  username              text not null,
  visible               boolean not null default true,
  key_version           int not null check (key_version >= 1),
  created_at            timestamptz not null default clock_timestamp(),
  -- epoch, not now(): the first rename is free, so a typo at setup is not a
  -- week-long sentence.
  username_changed_at   timestamptz not null default 'epoch',
  visibility_changed_at timestamptz not null default clock_timestamp(),
  constraint chat_profiles_username_format check (
    username ~ '^[a-z][a-z0-9_]{1,18}[a-z0-9]$' and position('__' in username) = 0
  )
);
create unique index if not exists chat_profiles_username_key
  on public.chat_profiles (username);

-- A released username stays reserved for its former owner for 30 days, so
-- nobody can pick up a coworker's old name and inherit their conversations'
-- trust. user_id is kept without a foreign key: a deleted account's name is
-- held too.
create table if not exists public.chat_username_holds (
  username   text primary key,
  user_id    uuid,
  hold_until timestamptz not null
);

create table if not exists chat_private.reserved_usernames (
  pattern text primary key,
  kind    text not null check (kind in ('exact', 'contains'))
);
insert into chat_private.reserved_usernames (pattern, kind) values
  ('nodrift', 'contains'), ('admin', 'contains'), ('support', 'contains'),
  ('official', 'contains'), ('moderator', 'contains'), ('security', 'contains'),
  ('system', 'exact'), ('root', 'exact'), ('staff', 'exact'), ('help', 'exact'),
  ('team', 'exact'), ('owner', 'exact'), ('mod', 'exact'), ('null', 'exact'),
  ('undefined', 'exact'), ('everyone', 'exact'), ('here', 'exact'),
  ('me', 'exact'), ('you', 'exact'), ('deleted', 'exact'), ('hidden', 'exact'),
  ('unknown', 'exact'), ('anonymous', 'exact'), ('user', 'exact'),
  ('username', 'exact'), ('chat', 'exact'), ('api', 'exact'), ('www', 'exact')
on conflict (pattern) do nothing;

-- ---------------------------------------------------------------------------
-- Public halves of identity keys, one row per version, never updated. A new
-- version is a key reset; peers are told, and pin the new fingerprint. A
-- version replaced more than a day ago can open no live message, so purge()
-- deletes it; leaving chat deletes them all (cascade).
-- suite names the whole construction (curve, KDF, AEAD, encodings) so a
-- future change is a new suite rather than a reinterpretation of old rows.
create table if not exists public.chat_identity_keys (
  user_id    uuid not null references public.chat_profiles on delete cascade,
  version    int not null check (version >= 1),
  suite      text not null check (suite in ('p256-v1')),
  -- base64url, no padding, of the 65-byte uncompressed P-256 point.
  public_key text not null check (public_key ~ '^B[A-P][A-Za-z0-9_-]{85}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key (user_id, version)
);

-- The private keys, sealed on the client under the person's nodrift password
-- (PBKDF2, decision D1). Opaque to the database: no chat function ever
-- receives the password (Supabase Auth does, at sign-in; blueprint section 5).
create table if not exists public.chat_key_backups (
  user_id      uuid primary key references public.chat_profiles on delete cascade,
  key_version  int not null,
  password_box jsonb not null check (octet_length(password_box::text) <= 49152),
  updated_at   timestamptz not null default clock_timestamp()
);

-- ---------------------------------------------------------------------------
-- One row per pair at a time: the unique sorted pair is what makes two people
-- opening a chat with each other in the same second end up in one place.
-- Deleting it (either person, or either profile going) deletes it for both.
-- last_seq is the per-conversation counter that orders messages; it is only
-- advanced under this row's lock, so seq order is commit order (see 0011).
create table if not exists public.chat_conversations (
  id              uuid primary key default gen_random_uuid(),
  user_lo         uuid not null references public.chat_profiles on delete cascade,
  user_hi         uuid not null references public.chat_profiles on delete cascade,
  created_by      uuid not null,
  last_seq        bigint not null default 0,
  last_message_at timestamptz,
  created_at      timestamptz not null default clock_timestamp(),
  constraint chat_conversations_pair_sorted check (user_lo < user_hi),
  constraint chat_conversations_pair_key unique (user_lo, user_hi)
);
create index if not exists chat_conversations_hi_idx
  on public.chat_conversations (user_hi);
create index if not exists chat_conversations_creator_idx
  on public.chat_conversations (created_by, created_at);

-- Per-member state. version is the member's inbox version at the moment this
-- row last changed, which is what a poll asks for ("what changed since N").
create table if not exists public.chat_members (
  conversation_id uuid not null references public.chat_conversations on delete cascade,
  -- No foreign key of its own: the conversation already cascades from both
  -- profiles, and a second path from auth.users would only race the first.
  user_id         uuid not null,
  peer_id         uuid not null,
  last_read_seq   bigint not null default 0,
  version         bigint not null default 0,
  created_at      timestamptz not null default clock_timestamp(),
  primary key (conversation_id, user_id)
);
create index if not exists chat_members_user_version_idx
  on public.chat_members (user_id, version);

create table if not exists public.chat_messages (
  conversation_id       uuid not null references public.chat_conversations on delete cascade,
  seq                   bigint not null check (seq >= 1),
  -- Chosen by the sending client, so a retried send is recognised as the same
  -- message rather than delivered twice.
  id                    uuid not null,
  sender_id             uuid not null,
  sender_key_version    int not null check (sender_key_version >= 1),
  recipient_key_version int not null check (recipient_key_version >= 1),
  -- base64url of the 12-byte AES-GCM nonce.
  iv                    text not null check (iv ~ '^[A-Za-z0-9_-]{16}$'),
  -- base64url of AES-GCM output: a padded plaintext of 64..8064 bytes plus a
  -- 16-byte tag, so 107..10774 characters.
  ct                    text not null check (
    length(ct) between 107 and 10774 and ct ~ '^[A-Za-z0-9_-]+$'
  ),
  -- The message is readable until created_at + 24 hours, to the microsecond,
  -- and gone from the table within a minute after that (purge, 0013).
  created_at            timestamptz not null default clock_timestamp(),
  primary key (conversation_id, seq),
  constraint chat_messages_id_key unique (id)
);
create index if not exists chat_messages_created_idx
  on public.chat_messages (created_at);

-- One counter per user, advanced under its row lock whenever anything the
-- user should re-read changes. A poll that finds it unchanged costs one
-- primary-key lookup.
create table if not exists public.chat_inbox (
  user_id uuid primary key references auth.users on delete cascade,
  version bigint not null default 0
);

create table if not exists public.chat_blocks (
  blocker_id uuid not null references auth.users on delete cascade,
  blocked_id uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default clock_timestamp(),
  primary key (blocker_id, blocked_id),
  constraint chat_blocks_not_self check (blocker_id <> blocked_id)
);
create index if not exists chat_blocks_blocked_idx
  on public.chat_blocks (blocked_id);

-- Fixed-window counters for the calls that have no table of their own to
-- count (directory searches, username checks, setup, key resets).
create table if not exists chat_private.rate (
  user_id      uuid not null,
  action       text not null,
  window_start timestamptz not null,
  hits         int not null,
  primary key (user_id, action)
);

-- Verification. Expect thirteen rows: eleven in public, two in chat_private.
--
-- select table_schema, table_name from information_schema.tables
--  where (table_schema = 'public' and table_name like 'chat\_%')
--     or table_schema = 'chat_private'
--  order by 1, 2;
