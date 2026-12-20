-- 0012 - chat: who may hear their own inbox nudges.
--
-- chat_send and friends call realtime.send(..., 'chat:<user_id>', private =>
-- true) with a content-free payload ({"v": <inbox version>}). This policy is
-- what lets a signed-in user join their own private topic, and only their
-- own. Without it the join is refused and the client polls, which is slower
-- and costs more requests but is exactly as correct: like SyncLive, nothing is
-- ever delivered only over the socket.
--
-- Private broadcasts reach only private channels, so a client joining
-- somebody else's topic as a public channel receives nothing, and joining it
-- as a private one is refused here. No INSERT policy: clients cannot
-- broadcast into chat topics; only the database does.
--
-- The existing public `realtime:nodrift` channel (postgres_changes, 0006) is
-- not affected. Do NOT turn off "Allow public access" in the Realtime
-- settings for this: SyncLive's channel is public and would be refused.
--
-- Idempotent.

drop policy if exists chat_inbox_receive on realtime.messages;
create policy chat_inbox_receive on realtime.messages
  for select to authenticated
  using (
    realtime.messages.extension = 'broadcast'
    and (select realtime.topic()) = 'chat:' || (select auth.uid())::text
  );

-- Verification. Expect one row.
--
-- select policyname, cmd, roles, qual from pg_policies
--  where schemaname = 'realtime' and policyname = 'chat_inbox_receive';
