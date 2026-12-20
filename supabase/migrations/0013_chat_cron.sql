-- 0013 - chat: the purge job (decision D5).
--
-- Supabase Cron is pg_cron. The job runs chat_private.purge() every minute as
-- the role that scheduled it (postgres, which owns purge), so a message is
-- gone from the table within a minute of turning 24 hours old. Reads stop
-- serving it at the exact moment whether or not this job has run.
--
-- Scheduling under the same name again replaces the job, so this file is
-- idempotent. RUN AFTER 0011.

-- The dashboard switch (Integrations, Cron) does the same. Supabase runs its
-- own grant script on every CREATE EXTENSION, even when pg_cron is already
-- there, and that script already gives postgres every right it needs. Do not
-- add the guide's "grant ... to postgres" lines: postgres granting to itself
-- leaves dependent privileges, and the next CREATE EXTENSION (a re-run of this
-- file, or the dashboard switch) then fails with 2BP01.
create extension if not exists pg_cron with schema pg_catalog;

select cron.schedule('chat-purge', '* * * * *', 'select chat_private.purge()');

-- Verification. Expect one active row, every minute; then, after a few
-- minutes, runs that succeeded and no more than a day of them.
--
-- select jobname, schedule, command, active from cron.job where jobname = 'chat-purge';
-- select status, count(*), min(start_time) from cron.job_run_details
--  where jobid = (select jobid from cron.job where jobname = 'chat-purge')
--  group by 1;
