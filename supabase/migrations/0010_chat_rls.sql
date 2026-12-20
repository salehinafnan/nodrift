-- 0010 - chat: row level security and privileges.
--
-- The chat tables have NO policies, on purpose. RLS is enabled and forced, so
-- a caller holding the publishable key, or a signed-in user's token, can read
-- and write nothing in them through the REST API. Every read and write is one
-- of the functions in 0011, which run as their owner, take the caller from
-- auth.uid(), and check everything the rules in the blueprint require.
--
-- Why functions and not policies: almost every chat rule is about somebody
-- else's row. "Can I send to B" depends on B's visibility, B's blocks and B's
-- key version, all of which B's own policies would hide from me. Policies
-- that reached across users would have to expose exactly the columns the
-- feature exists to hide.
--
-- The revokes matter as much as the RLS. Supabase grants ALL on new public
-- tables and EXECUTE on new public functions to anon and authenticated by
-- default; RLS stops the rows, the revokes stop the attempt.
--
-- Idempotent.

alter table public.chat_config         enable row level security;
alter table public.chat_allowlist      enable row level security;
alter table public.chat_profiles       enable row level security;
alter table public.chat_username_holds enable row level security;
alter table public.chat_identity_keys  enable row level security;
alter table public.chat_key_backups    enable row level security;
alter table public.chat_conversations  enable row level security;
alter table public.chat_members        enable row level security;
alter table public.chat_messages       enable row level security;
alter table public.chat_inbox          enable row level security;
alter table public.chat_blocks         enable row level security;

alter table public.chat_config         force row level security;
alter table public.chat_allowlist      force row level security;
alter table public.chat_profiles       force row level security;
alter table public.chat_username_holds force row level security;
alter table public.chat_identity_keys  force row level security;
alter table public.chat_key_backups    force row level security;
alter table public.chat_conversations  force row level security;
alter table public.chat_members        force row level security;
alter table public.chat_messages       force row level security;
alter table public.chat_inbox          force row level security;
alter table public.chat_blocks         force row level security;

revoke all on
  public.chat_config, public.chat_allowlist, public.chat_profiles,
  public.chat_username_holds, public.chat_identity_keys,
  public.chat_key_backups, public.chat_conversations, public.chat_members,
  public.chat_messages, public.chat_inbox, public.chat_blocks
from public, anon, authenticated;

-- chat_private is never exposed through the Data API (only `public` is), and
-- nobody but the function owner needs it.
revoke all on schema chat_private from public, anon, authenticated;
revoke all on all tables in schema chat_private from public, anon, authenticated;

-- Verification. Expect eleven rows, all true/true, and no rows from the
-- second query.
--
-- select relname, relrowsecurity, relforcerowsecurity from pg_class
--  where relnamespace = 'public'::regnamespace and relname like 'chat\_%';
--
-- select grantee, table_name, privilege_type
--   from information_schema.role_table_grants
--  where table_name like 'chat\_%' and grantee in ('anon', 'authenticated');
