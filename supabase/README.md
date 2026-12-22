# Supabase schema

Everything the backend consists of. Sync is 0001–0008: three tables, three
policies, five functions, two triggers. 0009–0013 add the chat on top of it.
Apply `migrations/` in filename order.

| File                                                                  | What it creates                                                                 |
| :-------------------------------------------------------------------- | :------------------------------------------------------------------------------ |
| [0001_schema.sql](migrations/0001_schema.sql)                         | `devices`, `session_state`, `records`, `records_pull_idx`                       |
| [0002_rls.sql](migrations/0002_rls.sql)                               | RLS enabled + forced, three `own_*` policies                                    |
| [0003_functions.sql](migrations/0003_functions.sql)                   | `touch_updated_at` + triggers, `push_records`, `server_now`, `claim_session`    |
| [0004_sync_session.sql](migrations/0004_sync_session.sql)             | `sync_session` — lease, live session and settings in one call                   |
| [0005_record_kinds.sql](migrations/0005_record_kinds.sql)             | widens `kind` to `leave`/`view`; fixes a `settings_modified` default            |
| [0006_realtime.sql](migrations/0006_realtime.sql)                     | publishes `session_state` and `records` for realtime — **optional**             |
| [0007_realtime_columns.sql](migrations/0007_realtime_columns.sql)     | narrows both publications to the columns actually read — **optional**           |
| [0008_one_write_per_beat.sql](migrations/0008_one_write_per_beat.sql) | folds the session write into the claim so a beat writes the row once, not twice |
| [0009_chat_schema.sql](migrations/0009_chat_schema.sql)               | chat tables, `chat_private` schema; `chat_config.mode` starts `off`             |
| [0010_chat_rls.sql](migrations/0010_chat_rls.sql)                     | RLS enabled + forced on every chat table, no policies, API grants revoked       |
| [0011_chat_functions.sql](migrations/0011_chat_functions.sql)         | the 19 `chat_*` functions, the only way in; `chat_private` helpers              |
| [0012_chat_realtime.sql](migrations/0012_chat_realtime.sql)           | `chat_inbox_receive` on `realtime.messages`: a user hears only their own inbox  |
| [0013_chat_cron.sql](migrations/0013_chat_cron.sql)                   | pg_cron job `chat-purge`: deletes messages 24 hours old, every minute           |

0001–0003 were written down after the fact, so that rebuilding production
starts from SQL rather than from prose.

0004 and 0005 are the files previously named `phase5.sql` and `phase8.sql`,
moved unchanged.

## Re-running is safe

Every file is idempotent. Tables and indexes are created with `if not exists`,
functions with `create or replace`, and policies and triggers are dropped with
`if exists` before they are created, so running a file a second time changes
nothing. The definitions describe exactly what is deployed.

Each file ends with a commented-out verification query.

## Order matters in one place

0001 declares `kind in ('log', 'task')` and 0005 widens it to include
`'leave'` and `'view'`. A fresh project must therefore run both. Deploying a
current `index.html` against a database that stopped at 0001 breaks sync
outright for every device: the push fails with `23514`, the whole cycle
throws, and the panel reports a server it cannot reach. Expand the schema
first, then ship the client.

## One thing these files deliberately do not carry

The sync design prunes tombstones (the rows that record a deletion) after 90
days, on a weekly `pg_cron` schedule:

```sql
delete from public.records
 where deleted and updated_at < now() - interval '90 days';
```

That is a recurring job rather than a schema object, so it does not belong in
a migration, and **whether it is scheduled on the project is not recorded
here** — check the dashboard rather than assuming either way. It also has a
client-side half that must ship with it: a device offline longer than the
retention window still holds the deleted record and never learns it went
away, so a device that has not pulled for longer than that has to force a
full resync instead of a delta. Enabling the prune without that half loses
deletions silently. The client rebuilds after 60 days, inside the 90, and
measures them from its own last completed pull rather than from the cursor:
the cursor only says when the cloud last changed, so on a quiet account it
grows old on a device that pulls every minute.

The prune is also why a device that finds a record missing asks for it by id
before giving up on it. A record the server no longer holds at all was a
tombstone the prune removed, and the device stops asking.

Aside from this, `migrations/` is the complete database.

## Chat is off until it is switched on

0009–0013 can be applied while no client uses them. `chat_config` holds one
row, and its `mode` starts as `off`: `chat_bootstrap` then answers
`enabled: false`, every other chat function `CHAT_DISABLED`, and the app keeps
chat hidden. `allowlist` admits only the users in `chat_allowlist`; `on` admits
everyone. Switching back to `off` is the rollback and needs no deploy. The
server refuses every chat call from that moment; an open app with nothing to
send notices at its next request, which can be five minutes away.

```sql
-- 'off' | 'allowlist' | 'on'
update public.chat_config set mode = 'allowlist', updated_at = now() where true;

insert into public.chat_allowlist (user_id)
select id from auth.users where email = 'tester@example.com'
on conflict do nothing;
```

Unlike the tombstone prune, the chat purge is a migration (0013): messages
live exactly 24 hours, and the job is part of that rule rather than upkeep.
Reads stop serving a message at 24 hours whether or not the job has run.

## How chat is protected

The chat tables have RLS enabled and forced, **no policies**, and no grants to
the API roles, so nothing reaches them through the Data API. The only way in is
the `chat_*` functions: `security definer`, `search_path = ''`, executable by
`authenticated` only, and each takes the caller from `auth.uid()`. Policies were
turned down because almost every rule depends on somebody else's row. Whether A
may write to B depends on B's visibility, B's blocks and B's key, and a policy
that let A read those would give away what hiding and blocking exist to hide.

The Supabase advisor therefore reports, and will keep reporting:

- `rls_enabled_no_policy` (info) on the eleven chat tables. That is the design.
- `authenticated_security_definer_function_executable` (warning) on the 19
  `chat_*` functions. Also the design.
- `unused_index` (info) on chat indexes until there is traffic.

Anything else about chat is new and worth reading.

What the tables hold is ciphertext, public keys, and a backup of each private
key sealed under its owner's nodrift password. Usernames, who talks to whom,
times and rough sizes are in the clear. The [main README](../README.md) says
what that does and does not protect against.

`chat_inbox_receive` (0012) lets a user listen to their own topic only. There is
no insert policy, so no client can send a nudge; the functions do, with
`realtime.send`. "Allow public access" in the Realtime settings has to stay on,
because `SyncLive` uses a public channel.

## Running chat

```sql
-- Change a limit without a migration (0 switches that action off), or go back
-- to the defaults. The names are in chat_private.default_limits().
update public.chat_config
   set limits = limits || '{"send_per_minute": 60}' where true;
update public.chat_config set limits = '{}' where true;

-- Reserve a word in any username
insert into chat_private.reserved_usernames (pattern, kind)
values ('someword', 'contains') on conflict do nothing;

-- Health. overdue_for_purge should be 0, or a few from the last minute.
select pg_size_pretty(pg_database_size(current_database())) as db,
       pg_size_pretty(pg_total_relation_size('public.chat_messages')) as messages,
       (select count(*) from public.chat_profiles) as chat_users,
       (select count(*) from public.chat_messages) as live_messages,
       (select count(*) from public.chat_messages
         where created_at <= now() - interval '24 hours') as overdue_for_purge;

-- The purge job: runs by outcome, and the latest
select d.status, count(*), max(d.end_time) as last_run
  from cron.job_run_details d
  join cron.job j on j.jobid = d.jobid
 where j.jobname = 'chat-purge'
 group by d.status;
```

**If the purge job stopped**, nobody sees expired messages, but their rows pile
up. Re-run [0013_chat_cron.sql](migrations/0013_chat_cron.sql), which recreates
the job, and clear the backlog once with `select chat_private.purge();`.

**Once a month**: run the two health queries, look at the advisors, and check
Supabase's usage page (Realtime messages, peak connections, database size) and
Vercel's (Edge Requests, Fast Origin Transfer) against the free plans.

## The migrations the app does not need

[0006_realtime.sql](migrations/0006_realtime.sql) and its follow-up
[0007_realtime_columns.sql](migrations/0007_realtime_columns.sql) are the only
files here that are optional, and it is worth knowing why before deciding
whether to run them.

Without 0006, cross-device latency is whatever the polling intervals are: a
device watching somebody else's shift beats every 20 seconds, and records are
pulled every 60. So finishing a shift on the laptop clears the phone within
about twenty seconds, and the log lands within a minute. With it, both
happen in well under a second.

`SyncLive` in `index.html` is an accelerator with no data path of its own. It
subscribes, and when a row changes it calls the same `beat()` and
`syncOnce()` the timers already call — earlier. If the tables are not
published the server refuses the subscription, the socket retires itself for
the rest of the page's life, and the app behaves exactly as it did before
realtime existed. **A refused subscription is not a failure state**; it is
reported on the panel as `live off — …` and nothing else changes.

Two consequences of that design worth keeping:

- Nothing may ever be delivered _only_ over the socket. The moment something
  is, an unpublished project silently loses a feature instead of losing some
  speed.
- Running the migration on a project whose users have the app open does not
  reach them until they reload — the socket retires per page load, so the
  refusal is remembered until the page is next opened.

0007 narrows what one of those publications carries. 0006 published both
tables whole, which put the full body of every row into the replication
stream — for `records` that is the whole log entry, `notes` included,
delivered to every connected device on every edit. The handler never opens it:
a record event calls `nudge("sync")` and the beat that follows re-reads over
REST. So 0007 publishes the primary key alone for `records`. Run 0006 first;
0007 assumes the table is already published and re-adds it with a column list.

**`session_state` is deliberately left whole, and that is a measured result
rather than a preference.** Narrowing it to the six columns
`sessionFingerprint()` reads is accepted by Postgres and visible in the
catalog, and Supabase Realtime then stops delivering its events entirely.
`harness-realtime.js` catches it — the lease nudge and the "renewals really
were arriving and being ignored" control both fail — and reverting that table
alone restores 13/13. The apparent rule is that Realtime tolerates a column
list on a table nobody reads the contents of, and not on one whose contents
drive a decision. The full reasoning is in the migration's header.

Same failure mode as 0006 throughout, which is what made that safe to find out
the hard way: a column list the chain mishandles ends in a refused
subscription or a fingerprint that stops varying, and both are just the
fallback to polling.

The CSP has to name a socket's host separately from an HTTPS one: `connect-src`
does not accept an `https://` source as covering `wss://` to the same host.
Today it allows the app's own origin, which `/supabase` is rewritten from, plus
the project's `wss://` host. The second is there for chat. A WebSocket does not
pass the Vercel rewrite (it is answered with an HTTP 500), and `SyncLive` asks
for `/supabase` only, so on the hosted app it falls back to the polling
described above. `ChatLive` tries the same address first and then the project's
host.

## Why the key in `index.html` is not a leak

`SUPABASE_ANON_KEY` is a publishable key and is public by design — it names
the project, it does not authorise anything. The app is static, so the browser
downloads every byte it runs; there is no server-side place to keep a secret
and nothing here is trying to.

What actually protects the data is [0002_rls.sql](migrations/0002_rls.sql):
RLS is `enable`d **and** `force`d on all three sync tables, and every policy is
scoped `to authenticated` with `user_id = auth.uid()`. A caller holding only
the publishable key has no row it is permitted to read. (The chat tables have no
policies at all; see [above](#how-chat-is-protected).) `force` matters as
much as `enable` — without it the policies do not apply to the table owner,
and a misconfigured service role reads every user's data.

The keys that must never appear in this repository are the **service role**
key and the database password. Neither has ever been committed.

## The one thing the app cannot do for itself

[`functions/delete-account`](functions/delete-account/index.ts) exists because
deleting a row from `records` is an ordinary authenticated request, but
deleting the _account_ means deleting from `auth.users`, and only the service
role may do that. Since the app is static and its source is public, that key
cannot be in the page — so this is the one piece of nodrift that runs
somewhere other than the browser.

It is not part of `migrations/` and is not applied by running the SQL. Deploy
it separately, once:

```
npx supabase functions deploy delete-account --project-ref <project-ref>
```

or paste the file into **Edge Functions → Deploy a new function** in the
dashboard. `SUPABASE_URL`, `SUPABASE_ANON_KEY` and `SUPABASE_SERVICE_ROLE_KEY`
are injected by the platform; **nothing has to be pasted into a settings
field, and the service-role key never leaves Supabase.**

Until it is deployed the Delete account button answers "Account deletion is
not set up on this server yet." — a 404 from the function gateway, named
specifically so an undeployed feature cannot be mistaken for a failed
deletion.

The property the file exists to hold: **the user id being deleted comes from
the verified JWT, never from the request body.** Accepting an id from the
caller would make it delete anyone's account for anyone who asks, since
authentication would then prove only that the caller is _a_ user rather than
_that_ user. The cascade in [0001_schema.sql](migrations/0001_schema.sql) does
the rest — all three tables reference `auth.users on delete cascade`, so
removing the user removes the data with it.

The chat tables cascade too. Before it deletes the user, the function also calls
`chat_leave` with the caller's own token, which deletes their conversations for
both people in the usual lock order. The cascade alone is safe too, so if that
call fails, or the chat is not installed, the deletion goes ahead.

### Do not remove the function's own token check

It looks redundant. Edge Functions are deployed with `verify_jwt` on, so the
platform gateway rejects a bad token before the function runs, and the
`GET /auth/v1/user` call inside looks like the same work done twice.

It is not. Measured against the deployed function on 2026-08-17:

| Sent as `Authorization`      | Answered by      | Status                        |
| :--------------------------- | :--------------- | :---------------------------- |
| nothing                      | the function     | 401 `Not signed in`           |
| a forged JWT                 | the **gateway**  | 401 `UNAUTHORIZED_LEGACY_JWT` |
| **the publishable anon key** | the **function** | 401 `Not signed in`           |

The third row is the point. The publishable key is a real JWT signed by this
project, so it satisfies `verify_jwt` and reaches the function body — and it
is printed in `index.html` in a public repository. The gateway answers "is
this a token from this project?"; only the `/auth/v1/user` call answers "is
this a signed-in user, and which one?". Delete that call and holding a key
anyone can read becomes enough to reach the deletion path.

`probe-delete-gate.js` in the harness asserts all three rows and needs no
account to run.
