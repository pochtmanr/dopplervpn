-- Proof for migrations/20261217_support_inbox_v2.sql.
--
-- A psql script. It builds a throwaway database from the live schema dump, seeds a few
-- pre-migration rows, runs the migration TWICE, and then asserts the behaviour the admin
-- relies on. It stops at the first failure and prints "ALL PASSED" at the end.
--
-- Run it against an EMPTY database on a scratch Postgres 17, never against a real one
-- (it creates roles and tables). With Docker, from the folder that holds doppler-web/ and docs/:
--
--   (if your Docker cannot mount this folder, `docker cp` the three files into the same layout instead)
--   docker run -d --rm --name inbox-v2-test -e POSTGRES_PASSWORD=test -v "$PWD":/work:ro postgres:17-alpine
--   docker exec inbox-v2-test psql -U postgres -c 'create database t1'
--   docker exec inbox-v2-test psql -U postgres -d t1 -v ON_ERROR_STOP=1 \
--     -f /work/doppler-web/supabase/tests/support_inbox_v2.sql
--   docker stop inbox-v2-test
--
-- The schema dump lives outside this repository (docs/admin-console-2026-12/); the \ir paths
-- below are relative to this file.

\set ON_ERROR_STOP on
\set QUIET on
set client_min_messages = warning;

-- 0. Harness: what the dump expects to exist already ---------------------------
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon')          then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role')  then create role service_role nologin bypassrls; end if;
end $$;

create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid(), email text);

create function public.update_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create function public.sync_language_columns() returns trigger language plpgsql as $$
begin return new; end $$;
create function public.is_admin() returns boolean language sql stable as $$ select false $$;
create function public.is_super_admin() returns boolean language sql stable as $$ select false $$;

-- The real body from 20261128_support_opening_message.sql, as it runs in production today.
create function public.support_ticket_opening_message()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at, notified_at)
  values (
    new.id,
    'in',
    case when new.source = 'telegram' then 'telegram' else 'web' end,
    coalesce(nullif(btrim(new.description), ''), nullif(btrim(new.subject), ''), '(no text)'),
    coalesce(nullif(new.telegram_username, ''), new.contact_email, new.telegram_name),
    'received',
    coalesce(new.created_at, now()),
    now()
  );
  return new;
end;
$$;

\ir ../../../docs/admin-console-2026-12/live-schema-2026-12-17.sql

-- The dump empties search_path for the session.
set search_path = public;
set client_min_messages = warning;
grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to service_role;

create function pg_temp.ok(p_cond boolean, p_label text) returns void language plpgsql as $$
begin
  if p_cond is not true then
    raise exception 'FAILED: %', p_label;
  end if;
  raise notice 'ok  %', p_label;
end $$;

-- pg_temp.ok() reports through NOTICE; the empty result rows are noise.
\o /dev/null

-- 1. Rows that exist before the migration --------------------------------------
insert into public.accounts (id, account_id, contact_method, contact_value, contact_verified) values
  ('00000000-0000-0000-0000-0000000000a1', 'VPN-AAAA-AAAA-AAAA', 'email',    ' Old@Example.com ', true),
  ('00000000-0000-0000-0000-0000000000a2', 'VPN-BBBB-BBBB-BBBB', 'telegram', '555',               true),
  ('00000000-0000-0000-0000-0000000000a3', 'VPN-CCCC-CCCC-CCCC', null,       null,                false);

insert into public.telegram_users (telegram_id, account_id, telegram_username, first_name, account_verified, first_seen_at, last_active_at) values
  (555, '00000000-0000-0000-0000-0000000000a2', 'vasya', 'Vasya', true,  now() - interval '90 days', now() - interval '1 day'),
  (777, '00000000-0000-0000-0000-0000000000a1', null,    'Petya', false, now() - interval '30 days', now() - interval '2 days'),
  (999, null,                                   'ghost', 'Ghost', false, now(), now());
insert into public.telegram_links (telegram_id, account_id, username) values
  (888, '00000000-0000-0000-0000-0000000000a1', 'linky'),
  (555, '00000000-0000-0000-0000-0000000000a2', 'vasya_old');

-- Answered web ticket.
insert into public.support_tickets (id, ticket_number, topic, subject, description, contact_email, status, created_at)
values ('00000000-0000-0000-0000-000000000001', 'TKT-OLD1', 'other', 'Old one', E'Hello   there\n\n  it is broken ', 'a@b.com',
        'in_progress', now() - interval '10 days');
insert into public.ticket_replies (id, ticket_id, to_email, subject, body, created_at)
values ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-000000000001', 'a@b.com', 'Old one', 'We fixed it', now() - interval '9 days');
insert into public.support_messages (ticket_id, direction, channel, body, author, status, reply_id, created_at)
values ('00000000-0000-0000-0000-000000000001', 'out', 'email', 'We fixed it', 'roman@example.com', 'sent',
        '00000000-0000-0000-0000-0000000000f1', now() - interval '9 days');

-- Telegram ticket: a follow-up, then a send that failed. Still waiting since day one.
insert into public.support_tickets (id, ticket_number, topic, subject, description, source, telegram_user_id, telegram_username, status, created_at)
values ('00000000-0000-0000-0000-000000000002', 'TKT-OLD2', 'other', '[Telegram] help', 'help me', 'telegram', 555, 'vasya',
        'open', now() - interval '5 days');
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at) values
  ('00000000-0000-0000-0000-000000000002', 'in',  'telegram', 'still broken', 'vasya', 'received', now() - interval '2 days'),
  ('00000000-0000-0000-0000-000000000002', 'out', 'telegram', 'try again',    'roman@example.com', 'failed', now() - interval '1 day');

-- Solved long ago; last_inbound_at is NULL, as on every ticket opened since 2026-11-27.
insert into public.support_tickets (id, ticket_number, topic, subject, description, contact_email, status, created_at)
values ('00000000-0000-0000-0000-000000000003', 'TKT-OLD3', 'other', 'Solved', 'thanks', 'c@d.com', 'resolved', now() - interval '20 days');

select pg_temp.ok((select count(*) = 3 from public.support_messages where direction = 'in' and notified_at is not null),
                  'harness: the production opening-message trigger made the opening rows');
select pg_temp.ok((select last_inbound_at is null from public.support_tickets where ticket_number = 'TKT-OLD3'),
                  'harness: reproduces today''s NULL last_inbound_at on a new ticket');

-- 2. The migration, twice -------------------------------------------------------
\ir ../migrations/20261217_support_inbox_v2.sql
set search_path = public;
set client_min_messages = warning;

create temp table snap as
select 'tickets' as what, md5(coalesce(string_agg(to_jsonb(t)::text, '|' order by t.id), '')) as h from public.support_tickets t
union all select 'contacts', md5(coalesce(string_agg(to_jsonb(c)::text, '|' order by c.id), '')) from public.account_contacts c
union all select 'events',   md5(coalesce(string_agg(to_jsonb(e)::text, '|' order by e.id), '')) from public.support_ticket_events e
union all select 'messages', md5(coalesce(string_agg(to_jsonb(m)::text, '|' order by m.id), '')) from public.support_messages m;

\ir ../migrations/20261217_support_inbox_v2.sql
set search_path = public;
set client_min_messages = notice;

select pg_temp.ok(
  (select bool_and(s.h = n.h) from snap s join (
     select 'tickets' as what, md5(coalesce(string_agg(to_jsonb(t)::text, '|' order by t.id), '')) as h from public.support_tickets t
     union all select 'contacts', md5(coalesce(string_agg(to_jsonb(c)::text, '|' order by c.id), '')) from public.account_contacts c
     union all select 'events',   md5(coalesce(string_agg(to_jsonb(e)::text, '|' order by e.id), '')) from public.support_ticket_events e
     union all select 'messages', md5(coalesce(string_agg(to_jsonb(m)::text, '|' order by m.id), '')) from public.support_messages m
   ) n using (what)),
  'idempotent: the second run changed no ticket, contact, event or message');
select pg_temp.ok((select count(*) = 0 from public.support_ticket_events), 'backfill wrote no events');

-- 3. Backfill -------------------------------------------------------------------
select pg_temp.ok(
  (select last_message_direction = 'out' and last_message_preview = 'We fixed it' and last_message_channel = 'email'
          and last_message_author = 'roman@example.com' and first_response_at = last_outbound_at
          and last_message_at = last_outbound_at and waiting_since is null and last_inbound_at = created_at
     from public.support_tickets where ticket_number = 'TKT-OLD1'),
  'backfill: answered ticket shows our reply as the last message and is not waiting');
select pg_temp.ok(
  (select last_message_direction = 'in' and last_message_preview = 'still broken'
          and last_message_at < now() - interval '47 hours' and first_response_at is null and last_outbound_at is null
          and waiting_since = created_at
     from public.support_tickets where ticket_number = 'TKT-OLD2'),
  'backfill: a failed send is not a reply; the customer has waited since the first message');
select pg_temp.ok(
  (select last_inbound_at = created_at and last_message_at = created_at and resolved_at is null and updated_at = created_at
          and seen_at = last_message_at
     from public.support_tickets where ticket_number = 'TKT-OLD3'),
  'backfill: NULL last_inbound_at is filled; resolved_at is not invented; a solved ticket does not start out unread');
select pg_temp.ok((select count(*) = 2 from public.support_tickets where ticket_number in ('TKT-OLD1', 'TKT-OLD2') and seen_at is null),
                  'backfill: open tickets are not marked seen');
select pg_temp.ok(
  (select count(*) = 3 and count(distinct reply_token) = 3 and bool_and(reply_token ~ '^[0-9a-f]{20}$')
     from public.support_tickets),
  'backfill: every ticket has its own url-safe reply_token');

select pg_temp.ok(
  (select count(*) = 1 from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a1' and channel = 'email'
      and value = 'old@example.com' and verified and source = 'account'),
  'contacts backfill: account email, lowercased and trimmed');
select pg_temp.ok(
  (select count(*) = 1 and bool_and(verified and source = 'account' and display = '@vasya')
     from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a2' and channel = 'telegram' and value = '555'),
  'contacts backfill: one row per Telegram id across accounts + telegram_users + telegram_links, username in display');
select pg_temp.ok(
  (select count(*) = 2 from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a1' and channel = 'telegram'
      and ((value = '777' and display = 'Petya' and source = 'telegram_user' and not verified)
        or (value = '888' and display = '@linky' and source = 'telegram_link' and not verified))),
  'contacts backfill: telegram_users and telegram_links rows, unverified');
select pg_temp.ok((select count(*) = 0 from public.account_contacts where value = '999'),
                  'contacts backfill: a Telegram user with no account is not attached to one');

-- 4. New ticket + opening message ----------------------------------------------
insert into public.support_tickets (id, ticket_number, topic, subject, description, contact_email, preferred_reply_channel, whatsapp_e164, created_at)
values ('00000000-0000-0000-0000-000000000010', 'TKT-NEW1', 'other', 'New',
        E'  My VPN\n\n does   not connect ' || repeat('x', 300), 'new@example.com', 'whatsapp', '447700900000', timestamptz '2026-12-17 10:00:00+00');

select pg_temp.ok(
  (select last_message_direction = 'in' and last_message_channel = 'web' and last_message_author = 'new@example.com'
          and last_message_preview like 'My VPN does not connect xxx%' and char_length(last_message_preview) = 140
          and last_message_at = created_at and last_inbound_at = created_at and waiting_since = created_at
          and first_response_at is null and status = 'open' and updated_at is not null
          and reply_token ~ '^[0-9a-f]{20}$' and seen_at is null and wa_window_expires_at is null
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'new ticket: last_message_*, last_inbound_at and waiting_since come from the opening message');
select pg_temp.ok(
  (select count(*) = 1 and bool_and(notified_at is not null and status = 'received')
     from public.support_messages where ticket_id = '00000000-0000-0000-0000-000000000010'),
  'new ticket: exactly one opening message, still stamped notified_at');
select pg_temp.ok((select count(*) = 0 from public.support_ticket_events where ticket_id = '00000000-0000-0000-0000-000000000010'),
                  'new ticket: opening it logs no event');

-- 5. Outbound -------------------------------------------------------------------
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'out', 'email', 'First reply', 'roman@example.com', 'sent', timestamptz '2026-12-17 10:00:00+00' + interval '1 minute');
select pg_temp.ok(
  (select first_response_at = last_outbound_at and last_message_direction = 'out' and last_message_preview = 'First reply'
          and last_message_author = 'roman@example.com' and last_message_channel = 'email'
          and waiting_since is null and status = 'open'
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'outbound: sets first_response_at, becomes the last message, ends the wait, leaves status alone');

insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'out', 'email', 'Second reply', 'roman@example.com', 'sent', timestamptz '2026-12-17 10:00:00+00' + interval '2 minutes');
select pg_temp.ok(
  (select first_response_at = created_at + interval '1 minute' and last_outbound_at = created_at + interval '2 minutes'
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'outbound: first_response_at stays on the first reply');

-- 6. Status through the RPC, with the actor -------------------------------------
set role service_role;
select pg_temp.ok(
  (public.support_update_ticket('00000000-0000-0000-0000-000000000010',
     jsonb_build_object('status', 'resolved', 'snoozed_until', null), 'roman@example.com') ->> 'status') = 'resolved',
  'rpc: service_role can call it and gets the updated ticket back');
reset role;
select pg_temp.ok(
  (select count(*) = 1 from public.support_ticket_events
    where ticket_id = '00000000-0000-0000-0000-000000000010' and type = 'status'
      and from_value = 'open' and to_value = 'resolved' and actor = 'roman@example.com'),
  'rpc: the status change is logged with the actor that was passed');
select pg_temp.ok((select resolved_at is not null from public.support_tickets where ticket_number = 'TKT-NEW1'),
                  'status: resolving stamps resolved_at');

select public.support_update_ticket('00000000-0000-0000-0000-000000000010',
  jsonb_build_object('snoozed_until', '2030-01-01T00:00:00Z', 'priority', 'premium', 'account_id', 'VPN-AAAA-AAAA-AAAA'), 'roman@example.com');
select pg_temp.ok(
  (select count(*) = 3 from public.support_ticket_events
    where ticket_id = '00000000-0000-0000-0000-000000000010' and actor = 'roman@example.com'
      and ((type = 'snooze' and from_value is null and to_value = '2030-01-01T00:00:00Z')
        or (type = 'priority' and from_value = 'normal' and to_value = 'premium')
        or (type = 'account_link' and from_value is null and to_value = 'VPN-AAAA-AAAA-AAAA'))),
  'rpc: snooze, priority and account link each log an event');
select pg_temp.ok((select current_setting('doppler.actor', true) is null or current_setting('doppler.actor', true) = ''),
                  'rpc: the actor does not leak into the rest of the session');

do $$
begin
  perform public.support_update_ticket('00000000-0000-0000-0000-000000000010', '{"ticket_number":"X"}'::jsonb, 'x');
  raise exception 'FAILED: rpc accepted a column that is not on the allow-list';
exception when invalid_parameter_value then
  raise notice 'ok  rpc: a column outside the allow-list is refused';
end $$;
select pg_temp.ok(public.support_update_ticket('00000000-0000-0000-0000-00000000dead', '{"status":"open"}'::jsonb, 'x') is null,
                  'rpc: an unknown ticket returns null');

-- 7. Inbound reply reopens and ends the snooze ----------------------------------
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'in', 'email', 'It broke again', 'new@example.com', 'received', timestamptz '2026-12-17 10:00:00+00' + interval '3 minutes');
select pg_temp.ok(
  (select status = 'open' and snoozed_until is null and resolved_at is null
          and last_message_direction = 'in' and last_message_preview = 'It broke again' and last_message_channel = 'email'
          and last_inbound_at = created_at + interval '3 minutes' and waiting_since = created_at + interval '3 minutes'
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'inbound: reopens a resolved ticket, clears the snooze and resolved_at, starts the wait');
select pg_temp.ok(
  (select count(*) = 2 from public.support_ticket_events
    where ticket_id = '00000000-0000-0000-0000-000000000010' and actor = 'customer'
      and ((type = 'status' and from_value = 'resolved' and to_value = 'open')
        or (type = 'snooze' and from_value = '2030-01-01T00:00:00Z' and to_value is null))),
  'inbound: the reopen and the un-snooze are attributed to the customer');

-- What doppler-support-bot does right after its own insert: nothing new to log.
update public.support_tickets set last_inbound_at = timestamptz '2026-12-17 10:00:00+00' + interval '3 minutes 1 second', snoozed_until = null, status = 'open'
 where ticket_number = 'TKT-NEW1';
select pg_temp.ok((select count(*) = 6 from public.support_ticket_events where ticket_id = '00000000-0000-0000-0000-000000000010'),
                  'bot compatibility: the support bot repeating the reopen adds no duplicate event');

-- A second message while still waiting keeps the original waiting_since.
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'in', 'email', 'Hello??', 'new@example.com', 'received', timestamptz '2026-12-17 10:00:00+00' + interval '4 minutes');
select pg_temp.ok(
  (select waiting_since = created_at + interval '3 minutes' and last_message_preview = 'Hello??'
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'inbound: a second unanswered message does not reset how long the customer has waited');

-- 8. A late, older message does not move anything back --------------------------
create temp table before_late as select * from public.support_tickets where ticket_number = 'TKT-NEW1';
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at) values
  ('00000000-0000-0000-0000-000000000010', 'in',  'email', 'LATE inbound',  'new@example.com',  'received', timestamptz '2026-12-17 10:00:00+00' + interval '30 seconds'),
  ('00000000-0000-0000-0000-000000000010', 'out', 'email', 'LATE outbound', 'roman@example.com', 'sent',    timestamptz '2026-12-17 10:00:00+00' + interval '90 seconds');
select pg_temp.ok(
  (select t.last_message_at = b.last_message_at and t.last_message_preview = b.last_message_preview
          and t.last_message_direction = b.last_message_direction and t.last_inbound_at = b.last_inbound_at
          and t.last_outbound_at = b.last_outbound_at and t.first_response_at = b.first_response_at
          and t.waiting_since = b.waiting_since
     from public.support_tickets t, before_late b where t.id = b.id),
  'late message: an older inbound or outbound row moves no timestamp back and does not become the last message');

-- 9. Notes and failed sends -----------------------------------------------------
create temp table before_note as select * from public.support_tickets where ticket_number = 'TKT-NEW1';
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'note', 'internal', 'internal note', 'roman@example.com', 'sent', timestamptz '2026-12-17 10:00:00+00' + interval '5 minutes');
insert into public.support_messages (ticket_id, direction, channel, body, author, status, error, created_at)
values ('00000000-0000-0000-0000-000000000010', 'out', 'email', 'bounced', 'roman@example.com', 'failed', 'bounce', timestamptz '2026-12-17 10:00:00+00' + interval '6 minutes');
select pg_temp.ok(
  (select (to_jsonb(t) - 'updated_at') = (to_jsonb(b) - 'updated_at') and t.updated_at > b.updated_at
     from public.support_tickets t, before_note b where t.id = b.id),
  'note and failed send: only updated_at changes');

-- 10. seen_at is not a "change" --------------------------------------------------
create temp table before_seen as select * from public.support_tickets where ticket_number = 'TKT-NEW1';
update public.support_tickets set seen_at = now() where ticket_number = 'TKT-NEW1';
update public.support_tickets set telegram_notified_at = now() where ticket_number = 'TKT-NEW1';
select pg_temp.ok(
  (select t.updated_at = b.updated_at and t.seen_at is not null from public.support_tickets t, before_seen b where t.id = b.id),
  'seen_at / telegram_notified_at: stamping them does not count as a change');

-- 11. A direct write (a bot) is attributed to system; closed stays closed --------
update public.support_tickets set status = 'closed' where ticket_number = 'TKT-NEW1';
select pg_temp.ok(
  (select count(*) = 1 from public.support_ticket_events
    where ticket_id = '00000000-0000-0000-0000-000000000010' and type = 'status' and to_value = 'closed' and actor = 'system'),
  'direct update: logged with actor system');
insert into public.support_messages (ticket_id, direction, channel, body, author, status, created_at)
values ('00000000-0000-0000-0000-000000000010', 'in', 'email', 'after close', 'new@example.com', 'received', timestamptz '2026-12-17 10:00:00+00' + interval '7 minutes');
select pg_temp.ok(
  (select status = 'closed' and resolved_at is not null and last_message_preview = 'after close'
     from public.support_tickets where ticket_number = 'TKT-NEW1'),
  'inbound on a closed ticket: stays closed (as the support bot treats it) but the message is recorded as the last one');

-- in_progress reopens too.
update public.support_tickets set status = 'in_progress' where ticket_number = 'TKT-OLD2';
insert into public.support_messages (ticket_id, direction, channel, body, author, status)
values ('00000000-0000-0000-0000-000000000002', 'in', 'telegram', 'ping', 'vasya', 'received');
select pg_temp.ok((select status = 'open' from public.support_tickets where ticket_number = 'TKT-OLD2'),
                  'inbound: in_progress goes back to open');

-- 12. New sources and the WhatsApp window ---------------------------------------
insert into public.support_tickets (id, ticket_number, topic, subject, description, source, whatsapp_e164, whatsapp_user_id)
values ('00000000-0000-0000-0000-000000000020', 'TKT-WA1', 'other', 'WA', 'hi from whatsapp', 'whatsapp', '447700900001', 'wa-user-1');
select pg_temp.ok(
  (select last_message_channel = 'whatsapp' and last_message_author = '447700900001'
          and wa_window_expires_at = created_at + interval '24 hours'
     from public.support_tickets where ticket_number = 'TKT-WA1'),
  'whatsapp ticket: opening message is on the whatsapp channel and opens the 24h window');
insert into public.support_tickets (id, ticket_number, topic, subject, description, source, contact_email)
values ('00000000-0000-0000-0000-000000000021', 'TKT-EM1', 'other', 'Mail', 'hi from email', 'email', 'm@example.com');
select pg_temp.ok((select last_message_channel = 'email' from public.support_tickets where ticket_number = 'TKT-EM1'),
                  'email ticket: source email is accepted and the opening message is on the email channel');
do $$
begin
  insert into public.support_tickets (ticket_number, topic, subject, description, source, contact_email)
  values ('TKT-BAD', 'other', 'x', 'x', 'fax', 'x@example.com');
  raise exception 'FAILED: source check accepted fax';
exception when check_violation then
  raise notice 'ok  source check: an unknown source is still refused';
end $$;

-- 13. Delivery receipts only move forward ---------------------------------------
create temp table dm as
  select id from public.support_messages where body = 'Second reply';
update public.support_messages set delivery_status = 'delivered' where id = (select id from dm);
update public.support_messages set delivery_status = 'sent'      where id = (select id from dm);
select pg_temp.ok((select delivery_status = 'delivered' from public.support_messages where id = (select id from dm)),
                  'delivery: a late "sent" does not undo "delivered"');
update public.support_messages set delivery_status = 'failed' where id = (select id from dm);
select pg_temp.ok((select delivery_status = 'delivered' from public.support_messages where id = (select id from dm)),
                  'delivery: "failed" after "delivered" is ignored');
update public.support_messages set delivery_status = 'read' where id = (select id from dm);
select pg_temp.ok((select delivery_status = 'read' from public.support_messages where id = (select id from dm)),
                  'delivery: delivered -> read');
update public.support_messages set delivery_status = 'failed' where body = 'First reply';
update public.support_messages set delivery_status = 'delivered' where body = 'First reply';
select pg_temp.ok((select delivery_status = 'failed' from public.support_messages where body = 'First reply'),
                  'delivery: failed is final');

-- 14. accounts.contact_* no longer loses the previous contact -------------------
update public.accounts set contact_method = 'telegram', contact_value = '4242', contact_verified = true
 where id = '00000000-0000-0000-0000-0000000000a1';
select pg_temp.ok(
  (select count(*) = 2 from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a1' and verified
      and ((channel = 'email' and value = 'old@example.com') or (channel = 'telegram' and value = '4242'))),
  'accounts: switching the slot from email to telegram keeps both contacts');

insert into public.accounts (id, account_id, contact_method, contact_value, contact_verified)
values ('00000000-0000-0000-0000-0000000000a4', 'VPN-DDDD-DDDD-DDDD', 'whatsapp', '+44 7700 900-002', false);
select pg_temp.ok(
  (select count(*) = 1 from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a4' and channel = 'whatsapp' and value = '447700900002' and not verified),
  'accounts: a contact set at insert is recorded, phone as digits only');

-- redeem_link_token's detach: the slot is emptied, the row stays but is no longer verified.
update public.accounts set contact_method = null, contact_value = null, contact_verified = false
 where id = '00000000-0000-0000-0000-0000000000a1';
select pg_temp.ok(
  (select count(*) = 1 from public.account_contacts
    where account_id = '00000000-0000-0000-0000-0000000000a1' and channel = 'telegram' and value = '4242' and not verified)
  and (select verified from public.account_contacts
        where account_id = '00000000-0000-0000-0000-0000000000a1' and channel = 'email'),
  'accounts: emptying the slot un-verifies that contact and touches no other');

update public.accounts set subscription_tier = 'pro' where id = '00000000-0000-0000-0000-0000000000a3';
select pg_temp.ok((select count(*) = 0 from public.account_contacts where account_id = '00000000-0000-0000-0000-0000000000a3'),
                  'accounts: an unrelated update writes no contact');

delete from public.accounts where id = '00000000-0000-0000-0000-0000000000a4';
select pg_temp.ok((select count(*) = 0 from public.account_contacts where account_id = '00000000-0000-0000-0000-0000000000a4'),
                  'accounts: deleting an account removes its contacts');

-- 15. Access --------------------------------------------------------------------
select pg_temp.ok(
  (select bool_and(c.relrowsecurity) and count(*) = 4 from pg_class c
    where c.oid in ('public.support_ticket_events'::regclass, 'public.account_contacts'::regclass,
                    'public.support_attachments'::regclass, 'public.support_webhook_inbox'::regclass)),
  'access: row level security is on for the four new tables');
select pg_temp.ok(
  not has_table_privilege('anon', 'public.account_contacts', 'select')
  and not has_table_privilege('authenticated', 'public.support_ticket_events', 'select')
  and not has_table_privilege('anon', 'public.support_webhook_inbox', 'insert')
  and not has_table_privilege('authenticated', 'public.support_attachments', 'select')
  and has_table_privilege('service_role', 'public.account_contacts', 'insert'),
  'access: anon and authenticated have no rights on the new tables; service_role does');
select pg_temp.ok(
  not has_function_privilege('anon', 'public.support_update_ticket(uuid, jsonb, text)', 'execute')
  and not has_function_privilege('authenticated', 'public.support_update_ticket(uuid, jsonb, text)', 'execute')
  and has_function_privilege('service_role', 'public.support_update_ticket(uuid, jsonb, text)', 'execute'),
  'access: only service_role may call support_update_ticket');

-- service_role inserts a ticket the way the bots do (PostgREST, no reply_token given).
set role service_role;
insert into public.support_tickets (ticket_number, topic, subject, description, source, telegram_user_id)
values ('TKT-SRV1', 'other', '[Telegram] x', 'from the bot', 'telegram', 555);
insert into public.support_webhook_inbox (provider, event_id) values ('resend', 'evt_1');
reset role;
select pg_temp.ok((select reply_token ~ '^[0-9a-f]{20}$' and last_message_preview = 'from the bot'
                     from public.support_tickets where ticket_number = 'TKT-SRV1'),
                  'access: a service_role insert gets a reply_token and its opening message');
do $$
begin
  insert into public.support_webhook_inbox (provider, event_id) values ('resend', 'evt_1');
  raise exception 'FAILED: webhook inbox accepted the same event twice';
exception when unique_violation then
  raise notice 'ok  webhook inbox: the same provider event cannot be stored twice';
end $$;

select pg_temp.ok(
  (select count(*) = 8 from pg_indexes where schemaname = 'public' and indexname in (
     'support_tickets_reply_token_key', 'support_tickets_status_last_message_idx', 'support_tickets_whatsapp_e164_idx',
     'support_tickets_contact_email_lower_idx', 'support_tickets_account_idx', 'support_ticket_events_ticket_created_idx',
     'account_contacts_channel_value_idx', 'support_tickets_whatsapp_user_idx')),
  'indexes exist');

\o
\echo ALL PASSED
