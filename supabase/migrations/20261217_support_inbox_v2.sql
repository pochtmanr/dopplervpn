-- Support inbox v2 (2026-12-17)
--
-- What this does, in plain words:
--
--   * Every ticket now remembers its last message (when, a 140-character preview, who wrote
--     it, on which channel, and whether it came in or went out), when it last changed, when it
--     was first answered, when it was solved, since when the customer has been waiting, and
--     when the operator last looked at it. The inbox reads these instead of guessing.
--   * A trigger on support_messages keeps all of that up to date for every writer at once.
--     A customer message reopens a solved or in-progress ticket and ends a snooze.
--   * Every change of status, snooze, priority or linked account is written to
--     support_ticket_events with who did it, so "last change" has data behind it.
--   * account_contacts keeps every contact an account has ever had. accounts still has one
--     contact slot, but overwriting it (linking Telegram over an email) no longer loses the
--     old one: a trigger copies each value here first.
--   * Groundwork for email and WhatsApp: tickets may have source 'email' or 'whatsapp', each
--     ticket has a reply_token (for email threading), messages get a delivery status that
--     only moves forward, an HTML body, a quote-stripped body and a meta bag; there are
--     tables for attachments and for webhook de-duplication.
--
-- The bots (doppler-support-bot, doppler-admin-bot) need NO change and no redeploy. No
-- existing column is renamed, retyped or dropped, and the columns they write keep their
-- meaning. Where a bot still sets last_inbound_at or reopens a ticket itself, it now simply
-- repeats what the trigger already did.
--
-- Written against the live schema dumped from core-db on 2026-12-17
-- (docs/admin-console-2026-12/live-schema-2026-12-17.sql). Applied by hand on core-db.
-- Safe to run twice: the second run changes no rows. Proven by
-- doppler-web/supabase/tests/support_inbox_v2.sql.

begin;

-- 1. support_tickets: new columns ---------------------------------------------
alter table public.support_tickets
  add column if not exists last_message_at        timestamptz,
  add column if not exists last_message_preview   text,
  add column if not exists last_message_direction text,
  add column if not exists last_message_author    text,
  add column if not exists last_message_channel   text,
  add column if not exists updated_at             timestamptz,
  add column if not exists resolved_at            timestamptz,
  add column if not exists first_response_at      timestamptz,
  -- Earliest customer message that has not been answered yet; null while the ball is in the
  -- customer's court. This is what "waiting 5h" and "longest waiting first" read.
  add column if not exists waiting_since          timestamptz,
  -- One operator today, so one column. A per-agent table comes with a second agent.
  add column if not exists seen_at                timestamptz,
  add column if not exists reply_token            text,
  add column if not exists wa_window_expires_at   timestamptz,
  add column if not exists whatsapp_user_id       text;

do $$
begin
  if not exists (select 1 from pg_constraint
                  where conname = 'support_tickets_last_message_direction_check'
                    and conrelid = 'public.support_tickets'::regclass) then
    alter table public.support_tickets
      add constraint support_tickets_last_message_direction_check
      check (last_message_direction is null or last_message_direction in ('in', 'out'));
  end if;
end $$;

-- A ticket can now be opened by an inbound email or WhatsApp message.
alter table public.support_tickets drop constraint if exists support_tickets_source_check;
alter table public.support_tickets
  add constraint support_tickets_source_check
  check (source in ('web', 'telegram', 'email', 'whatsapp'));

-- 2. support_messages: delivery state and email bodies -------------------------
-- `status` (received/sent/failed) keeps its meaning and its check. delivery_status is the
-- provider's receipt for an outbound message and stays null where no receipt exists.
alter table public.support_messages
  add column if not exists delivery_status text,
  add column if not exists body_html       text,
  add column if not exists body_stripped   text,
  add column if not exists meta            jsonb not null default '{}'::jsonb;

do $$
begin
  if not exists (select 1 from pg_constraint
                  where conname = 'support_messages_delivery_status_check'
                    and conrelid = 'public.support_messages'::regclass) then
    alter table public.support_messages
      add constraint support_messages_delivery_status_check
      check (delivery_status is null or delivery_status in ('sent', 'delivered', 'read', 'failed'));
  end if;
end $$;

-- 3. New tables ----------------------------------------------------------------
create table if not exists public.support_ticket_events (
  id         uuid primary key default gen_random_uuid(),
  ticket_id  uuid not null references public.support_tickets(id) on delete cascade,
  -- An admin's email, 'customer', or 'system' (a bot or a direct write).
  actor      text not null default 'system',
  -- 'status' | 'snooze' | 'priority' | 'account_link' today. Not constrained, so a later
  -- phase can add kinds without a migration.
  type       text not null,
  from_value text,
  to_value   text,
  -- Wall clock, not transaction time: an event caused by a message sorts after that message.
  created_at timestamptz not null default clock_timestamp()
);

create table if not exists public.account_contacts (
  id            uuid primary key default gen_random_uuid(),
  account_id    uuid not null references public.accounts(id) on delete cascade,
  channel       text not null check (channel in ('email', 'telegram', 'whatsapp')),
  -- Normalised by normalize_contact_value(): lowercased email, digits-only phone, numeric
  -- Telegram id (or a lowercased handle without @ when only a handle is known).
  value         text not null check (char_length(value) between 1 and 320),
  -- What a person reads: '@Handle', a name, '+44 79…'. Null when the value says it all.
  display       text,
  verified      boolean not null default false,
  -- 'account' (accounts.contact_*) | 'telegram_user' | 'telegram_link' | later writers.
  source        text not null default 'account',
  first_seen_at timestamptz not null default now(),
  last_seen_at  timestamptz not null default now(),
  unique (account_id, channel, value)
);

create table if not exists public.support_attachments (
  id           uuid primary key default gen_random_uuid(),
  message_id   uuid not null references public.support_messages(id) on delete cascade,
  ticket_id    uuid not null references public.support_tickets(id) on delete cascade,
  filename     text,
  content_type text,
  size_bytes   bigint,
  -- Path in Supabase Storage once the file has been copied; null while only the provider has it.
  storage_path text,
  -- The provider's id for the file (WhatsApp media id, Resend attachment id).
  external_id  text,
  created_at   timestamptz not null default now()
);

-- One row per webhook delivery. The unique key is the idempotency check: a provider
-- retrying the same event hits a conflict and is acknowledged without being processed again.
create table if not exists public.support_webhook_inbox (
  id           uuid primary key default gen_random_uuid(),
  provider     text not null,
  event_id     text not null,
  event_type   text,
  status       text not null default 'received'
                 check (status in ('received', 'processed', 'ignored', 'failed')),
  error        text,
  payload      jsonb,
  received_at  timestamptz not null default now(),
  processed_at timestamptz,
  unique (provider, event_id)
);

-- Server-only access, as with every other support table.
alter table public.support_ticket_events enable row level security;
alter table public.account_contacts      enable row level security;
alter table public.support_attachments   enable row level security;
alter table public.support_webhook_inbox enable row level security;

revoke all on public.support_ticket_events, public.account_contacts,
              public.support_attachments, public.support_webhook_inbox
  from anon, authenticated;
grant all on public.support_ticket_events, public.account_contacts,
             public.support_attachments, public.support_webhook_inbox
  to service_role;

-- 4. Functions -----------------------------------------------------------------

-- 20 lowercase hex characters (about 74 random bits). Lowercase and alphanumeric on purpose:
-- it travels as the +tag of an email address (support+<token>@reply…), and mail servers may
-- fold case. Uses only core Postgres, so it does not depend on where pgcrypto is installed.
create or replace function public.support_new_reply_token()
returns text
language sql
volatile
set search_path = public
as $$
  select substr(replace(gen_random_uuid()::text, '-', ''), 1, 20);
$$;

-- The one definition of "same contact". src/lib/customer-360.ts mirrors it in TypeScript.
create or replace function public.normalize_contact_value(p_channel text, p_value text)
returns text
language sql
immutable
set search_path = public
as $$
  select nullif(
    case p_channel
      when 'email'    then lower(btrim(p_value))
      when 'whatsapp' then regexp_replace(coalesce(p_value, ''), '\D', '', 'g')
      when 'telegram' then
        case when btrim(p_value) ~ '^[0-9]+$' then btrim(p_value)
             else lower(regexp_replace(btrim(p_value), '^@+', ''))
        end
      else btrim(p_value)
    end,
    '');
$$;

-- Who is making the change that is running right now. The admin sets it through
-- support_update_ticket(); the message trigger sets 'customer'; everything else (the bots,
-- a direct write) is 'system'.
create or replace function public.support_current_actor()
returns text
language sql
stable
set search_path = public
as $$
  select coalesce(nullif(btrim(current_setting('doppler.actor', true)), ''), 'system');
$$;

-- BEFORE INSERT OR UPDATE on support_tickets: updated_at, resolved_at, and a last_message_at
-- that is never null (so the inbox can order by it in SQL).
create or replace function public.support_ticket_touch()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    new.updated_at      := coalesce(new.updated_at, now());
    new.last_message_at := coalesce(new.last_message_at, new.created_at, now());
    if new.status in ('resolved', 'closed') and new.resolved_at is null then
      new.resolved_at := now();
    end if;
    return new;
  end if;

  if new.status is distinct from old.status then
    if new.status in ('resolved', 'closed') then
      -- resolved -> closed keeps the moment it was first solved.
      if old.status not in ('resolved', 'closed') or new.resolved_at is null then
        new.resolved_at := now();
      end if;
    else
      new.resolved_at := null;
    end if;
  end if;

  -- "Last change" means a change a person would call one. Looking at a ticket (seen_at) and
  -- Marcus stamping that he announced it (telegram_notified_at) are not. A caller that sets
  -- updated_at itself (the note path) is left alone.
  if new.updated_at is not distinct from old.updated_at
     and (to_jsonb(new) - 'seen_at' - 'telegram_notified_at')
         is distinct from (to_jsonb(old) - 'seen_at' - 'telegram_notified_at') then
    new.updated_at := now();
  end if;
  return new;
end;
$$;

-- AFTER UPDATE on support_tickets: the audit trail. In a trigger so the bots are covered too.
create or replace function public.support_ticket_log_events()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor text := public.support_current_actor();
begin
  if new.status is distinct from old.status then
    insert into public.support_ticket_events (ticket_id, actor, type, from_value, to_value)
    values (new.id, v_actor, 'status', old.status, new.status);
  end if;
  if new.snoozed_until is distinct from old.snoozed_until then
    insert into public.support_ticket_events (ticket_id, actor, type, from_value, to_value)
    values (new.id, v_actor, 'snooze',
            to_char(old.snoozed_until at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            to_char(new.snoozed_until at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  end if;
  if new.priority is distinct from old.priority then
    insert into public.support_ticket_events (ticket_id, actor, type, from_value, to_value)
    values (new.id, v_actor, 'priority', old.priority, new.priority);
  end if;
  if new.account_id is distinct from old.account_id then
    insert into public.support_ticket_events (ticket_id, actor, type, from_value, to_value)
    values (new.id, v_actor, 'account_link', old.account_id, new.account_id);
  end if;
  return null;
end;
$$;

-- AFTER INSERT on support_messages: the single place that keeps a ticket's "last message"
-- and timing columns right, whoever wrote the message.
--
--   in    last_message_*, last_inbound_at, waiting_since; reopens the ticket; ends a snooze;
--         a WhatsApp message opens the 24h reply window.
--   out   last_message_*, last_outbound_at, first_response_at; clears waiting_since.
--         A FAILED send is not a reply: it only bumps updated_at, so the ticket keeps
--         showing the customer's message and stays in "needs reply".
--   note  only updated_at.
--
-- Reopening: 'in_progress' and 'resolved' go back to 'open'. 'closed' stays closed. That is
-- what doppler-support-bot does today (findFollowUpTarget skips closed tickets, so a closed
-- ticket never receives a follow-up and the customer's text becomes a new request). A later
-- writer that wants to append to a closed ticket must reopen it on purpose, or open a new one.
-- The reopen happens for any inbound message, including one that arrives late with an old
-- timestamp: a customer message nobody has seen must never sit in a solved ticket.
--
-- Timestamps only move forward: a message inserted late with an older created_at does not
-- pull last_message_at, last_inbound_at or last_outbound_at back.
--
-- security definer: inserting a message must never fail because the inserting role lacks
-- rights on support_tickets.
create or replace function public.support_message_after_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_preview text;
  v_prev_actor text;
begin
  if new.direction = 'note' or (new.direction = 'out' and new.status = 'failed') then
    update public.support_tickets set updated_at = now() where id = new.ticket_id;
    return new;
  end if;

  v_preview := left(btrim(regexp_replace(new.body, '\s+', ' ', 'g')), 140);

  -- The status and snooze changes below are the customer's doing; say so in the event log,
  -- then put back whatever actor the surrounding transaction had.
  v_prev_actor := current_setting('doppler.actor', true);
  if new.direction = 'in' then
    perform set_config('doppler.actor', 'customer', true);
  end if;

  update public.support_tickets t
     set last_message_at        = case when new.created_at >= coalesce(t.last_message_at, '-infinity')
                                       then new.created_at else t.last_message_at end,
         last_message_preview   = case when new.created_at >= coalesce(t.last_message_at, '-infinity')
                                       then v_preview else t.last_message_preview end,
         last_message_direction = case when new.created_at >= coalesce(t.last_message_at, '-infinity')
                                       then new.direction else t.last_message_direction end,
         last_message_author    = case when new.created_at >= coalesce(t.last_message_at, '-infinity')
                                       then new.author else t.last_message_author end,
         last_message_channel   = case when new.created_at >= coalesce(t.last_message_at, '-infinity')
                                       then new.channel else t.last_message_channel end,
         -- greatest()/least() skip nulls, so a first value is simply taken.
         last_inbound_at        = case when new.direction = 'in'
                                       then greatest(t.last_inbound_at, new.created_at)
                                       else t.last_inbound_at end,
         last_outbound_at       = case when new.direction = 'out'
                                       then greatest(t.last_outbound_at, new.created_at)
                                       else t.last_outbound_at end,
         first_response_at      = case when new.direction = 'out'
                                       then least(t.first_response_at, new.created_at)
                                       else t.first_response_at end,
         waiting_since          = case
                                    -- A customer message newer than our last reply is unanswered.
                                    when new.direction = 'in'
                                         and new.created_at > coalesce(t.last_outbound_at, '-infinity')
                                      then least(t.waiting_since, new.created_at)
                                    -- A reply newer than everything the customer wrote answers it.
                                    when new.direction = 'out'
                                         and new.created_at >= coalesce(t.last_inbound_at, '-infinity')
                                      then null
                                    else t.waiting_since
                                  end,
         status                 = case when new.direction = 'in' and t.status in ('in_progress', 'resolved')
                                       then 'open' else t.status end,
         snoozed_until          = case when new.direction = 'in' then null else t.snoozed_until end,
         wa_window_expires_at   = case when new.direction = 'in' and new.channel = 'whatsapp'
                                       then greatest(t.wa_window_expires_at, new.created_at + interval '24 hours')
                                       else t.wa_window_expires_at end
   where t.id = new.ticket_id;

  perform set_config('doppler.actor', coalesce(v_prev_actor, ''), true);
  return new;
end;
$$;

-- The opening message (20261128_support_opening_message.sql), unchanged except that a ticket
-- opened by email or WhatsApp gets that channel instead of 'web', and a WhatsApp number can
-- be the author. notified_at is still stamped, so Marcus does not announce it as a reply.
-- It composes with support_message_after_insert: this insert fires that trigger, which fills
-- last_message_* and last_inbound_at on the ticket that is being created.
create or replace function public.support_ticket_opening_message()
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
    case new.source when 'telegram' then 'telegram' when 'email' then 'email' when 'whatsapp' then 'whatsapp' else 'web' end,
    coalesce(nullif(btrim(new.description), ''), nullif(btrim(new.subject), ''), '(no text)'),
    coalesce(nullif(new.telegram_username, ''), new.contact_email, new.telegram_name, new.whatsapp_e164),
    'received',
    coalesce(new.created_at, now()),
    now()
  );
  return new;
end;
$$;

-- Provider receipts arrive out of order and more than once. A message only moves forward:
-- sent -> delivered -> read. 'failed' is accepted until the message was delivered, and is
-- final after that. A stale or repeated receipt is ignored, never an error, so a webhook
-- handler can write whatever it was told.
create or replace function public.support_message_delivery_forward()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_old int := case old.delivery_status when 'sent' then 1 when 'delivered' then 2 when 'read' then 3 else 0 end;
  v_new int := case new.delivery_status when 'sent' then 1 when 'delivered' then 2 when 'read' then 3 else 0 end;
begin
  if new.delivery_status is not distinct from old.delivery_status then
    return new;
  end if;
  if old.delivery_status = 'failed' or new.delivery_status is null then
    new.delivery_status := old.delivery_status;
  elsif new.delivery_status = 'failed' then
    if v_old >= 2 then new.delivery_status := old.delivery_status; end if;
  elsif v_new < v_old then
    new.delivery_status := old.delivery_status;
  end if;
  return new;
end;
$$;

-- AFTER INSERT OR UPDATE OF contact_* on accounts: copy the contact slot into
-- account_contacts. Nothing is ever deleted here. When the slot is emptied (an explicit
-- detach, as redeem_link_token does when a Telegram id moves to another account) the old
-- row stays as history but stops being verified.
create or replace function public.account_contact_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_value text;
  v_old   text;
begin
  if tg_op = 'UPDATE' then
    if old.contact_method is not null and new.contact_method is null then
      v_old := public.normalize_contact_value(old.contact_method, old.contact_value);
      if v_old is not null then
        update public.account_contacts
           set verified = false
         where account_id = new.id and channel = old.contact_method and value = v_old;
      end if;
    end if;
  end if;

  if new.contact_method is null or new.contact_value is null then
    return null;
  end if;
  v_value := public.normalize_contact_value(new.contact_method, new.contact_value);
  if v_value is null then
    return null;
  end if;

  insert into public.account_contacts (account_id, channel, value, display, verified, source)
  values (
    new.id, new.contact_method, v_value,
    case when new.contact_method = 'telegram' and v_value !~ '^[0-9]+$'
         then '@' || regexp_replace(btrim(new.contact_value), '^@+', '') end,
    coalesce(new.contact_verified, false),
    'account'
  )
  on conflict (account_id, channel, value) do update
     set verified     = excluded.verified,
         display      = coalesce(public.account_contacts.display, excluded.display),
         last_seen_at = now();
  return null;
end;
$$;

-- The admin talks to Postgres through PostgREST, where a session setting cannot be carried
-- from one request to the next. This function sets the actor and applies the change in one
-- transaction, so the event trigger records who did it.
--
-- p_patch: only the keys present are changed; a key with JSON null clears the column.
-- Returns the updated ticket, or null when there is no such ticket.
create or replace function public.support_update_ticket(p_ticket_id uuid, p_patch jsonb, p_actor text default null)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_allowed constant text[] := array[
    'status', 'priority', 'snoozed_until', 'admin_notes', 'account_id', 'seen_at', 'last_outbound_at'
  ];
  v_key   text;
  v_prev  text;
  v_found boolean;
  v_row   public.support_tickets%rowtype;
begin
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'patch must be a JSON object' using errcode = '22023';
  end if;
  for v_key in select jsonb_object_keys(p_patch) loop
    if not (v_key = any (v_allowed)) then
      raise exception 'support_tickets.% cannot be changed through support_update_ticket', v_key
        using errcode = '22023';
    end if;
  end loop;

  v_prev := current_setting('doppler.actor', true);
  perform set_config('doppler.actor', coalesce(nullif(left(btrim(p_actor), 200), ''), 'system'), true);

  update public.support_tickets t
     set status           = case when p_patch ? 'status'           then p_patch->>'status' else t.status end,
         priority         = case when p_patch ? 'priority'         then p_patch->>'priority' else t.priority end,
         admin_notes      = case when p_patch ? 'admin_notes'      then p_patch->>'admin_notes' else t.admin_notes end,
         account_id       = case when p_patch ? 'account_id'       then p_patch->>'account_id' else t.account_id end,
         snoozed_until    = case when p_patch ? 'snoozed_until'    then (p_patch->>'snoozed_until')::timestamptz else t.snoozed_until end,
         seen_at          = case when p_patch ? 'seen_at'          then (p_patch->>'seen_at')::timestamptz else t.seen_at end,
         last_outbound_at = case when p_patch ? 'last_outbound_at' then (p_patch->>'last_outbound_at')::timestamptz else t.last_outbound_at end
   where t.id = p_ticket_id
  returning t.* into v_row;
  v_found := found;

  perform set_config('doppler.actor', coalesce(v_prev, ''), true);

  if not v_found then
    return null;
  end if;
  return to_jsonb(v_row);
end;
$$;

revoke all on function public.support_new_reply_token()                      from public, anon, authenticated;
revoke all on function public.normalize_contact_value(text, text)            from public, anon, authenticated;
revoke all on function public.support_current_actor()                        from public, anon, authenticated;
revoke all on function public.support_ticket_touch()                         from public, anon, authenticated;
revoke all on function public.support_ticket_log_events()                    from public, anon, authenticated;
revoke all on function public.support_message_after_insert()                 from public, anon, authenticated;
revoke all on function public.support_ticket_opening_message()               from public, anon, authenticated;
revoke all on function public.support_message_delivery_forward()             from public, anon, authenticated;
revoke all on function public.account_contact_sync()                         from public, anon, authenticated;
revoke all on function public.support_update_ticket(uuid, jsonb, text)       from public, anon, authenticated;

-- service_role inserts tickets (the reply_token default) and calls the RPC.
grant execute on function public.support_new_reply_token()                to service_role;
grant execute on function public.normalize_contact_value(text, text)      to service_role;
grant execute on function public.support_current_actor()                  to service_role;
grant execute on function public.support_update_ticket(uuid, jsonb, text) to service_role;

-- 5. Backfill ------------------------------------------------------------------
-- Every statement below only touches rows that still need it, so a second run changes
-- nothing (and, with the triggers already in place, logs nothing).

-- Last message, timing and waiting state from the thread that already exists.
with last_msg as (
  select distinct on (m.ticket_id)
         m.ticket_id, m.created_at, m.body, m.direction, m.author, m.channel
    from public.support_messages m
   where m.direction = 'in' or (m.direction = 'out' and m.status <> 'failed')
   order by m.ticket_id, m.created_at desc, m.id desc
),
agg as (
  select m.ticket_id,
         max(m.created_at) filter (where m.direction = 'in')                          as last_in,
         max(m.created_at) filter (where m.direction = 'out' and m.status <> 'failed') as last_out,
         min(m.created_at) filter (where m.direction = 'out' and m.status <> 'failed') as first_out
    from public.support_messages m
   group by m.ticket_id
)
update public.support_tickets t
   set last_message_at        = l.created_at,
       last_message_preview   = left(btrim(regexp_replace(l.body, '\s+', ' ', 'g')), 140),
       last_message_direction = l.direction,
       last_message_author    = l.author,
       last_message_channel   = l.channel,
       -- Keep a later value a bot stamped from its own clock.
       last_inbound_at        = greatest(t.last_inbound_at, a.last_in),
       last_outbound_at       = greatest(t.last_outbound_at, a.last_out),
       first_response_at      = coalesce(t.first_response_at, a.first_out),
       -- Tickets that are already solved were dealt with; without this the whole archive
       -- would light up as unread on day one. Open tickets stay unread until opened.
       seen_at                = case when t.status in ('resolved', 'closed')
                                     then coalesce(t.seen_at, l.created_at) else t.seen_at end,
       waiting_since          = (select min(w.created_at)
                                   from public.support_messages w
                                  where w.ticket_id = t.id
                                    and w.direction = 'in'
                                    and w.created_at > coalesce(a.last_out, '-infinity'))
  from last_msg l
  join agg a on a.ticket_id = l.ticket_id
 where l.ticket_id = t.id
   and t.last_message_direction is null;

-- A ticket with no thread at all still needs a sort key.
update public.support_tickets
   set last_message_at = coalesce(created_at, now())
 where last_message_at is null;

update public.support_tickets t
   set updated_at = greatest(t.created_at, t.last_message_at, t.last_inbound_at, t.last_outbound_at)
 where t.updated_at is null;

-- resolved_at is left null for tickets solved before today: the moment was never recorded,
-- and a guess would read as fact. It is filled from the next status change on.

update public.support_tickets
   set reply_token = public.support_new_reply_token()
 where reply_token is null;

alter table public.support_tickets
  alter column updated_at  set default now(),
  alter column reply_token set default public.support_new_reply_token(),
  alter column reply_token set not null;

-- Contacts: the account's own slot first, then what the Telegram tables know.
insert into public.account_contacts (account_id, channel, value, display, verified, source, first_seen_at, last_seen_at)
select a.id, a.contact_method,
       public.normalize_contact_value(a.contact_method, a.contact_value),
       case when a.contact_method = 'telegram'
                 and public.normalize_contact_value(a.contact_method, a.contact_value) !~ '^[0-9]+$'
            then '@' || regexp_replace(btrim(a.contact_value), '^@+', '') end,
       coalesce(a.contact_verified, false),
       'account',
       coalesce(a.created_at, now()),
       coalesce(a.updated_at, a.created_at, now())
  from public.accounts a
 where a.contact_method is not null
   and public.normalize_contact_value(a.contact_method, a.contact_value) is not null
on conflict (account_id, channel, value) do nothing;

-- telegram_users: what the live bots write. account_verified says whether the person proved
-- the account is theirs (a redeemed link token).
insert into public.account_contacts (account_id, channel, value, display, verified, source, first_seen_at, last_seen_at)
select u.account_id, 'telegram', u.telegram_id::text,
       coalesce(
         '@' || nullif(btrim(coalesce(nullif(u.telegram_username, ''), u.username)), ''),
         nullif(btrim(concat_ws(' ',
           coalesce(nullif(u.telegram_first_name, ''), u.first_name),
           coalesce(nullif(u.telegram_last_name, ''), u.last_name))), '')),
       coalesce(u.account_verified, false),
       'telegram_user',
       coalesce(u.first_seen_at, u.created_at, now()),
       coalesce(u.last_active_at, u.updated_at, u.created_at, now())
  from public.telegram_users u
 where u.account_id is not null
on conflict (account_id, channel, value) do update
   set display       = coalesce(public.account_contacts.display, excluded.display),
       verified      = public.account_contacts.verified or excluded.verified,
       first_seen_at = least(public.account_contacts.first_seen_at, excluded.first_seen_at),
       last_seen_at  = greatest(public.account_contacts.last_seen_at, excluded.last_seen_at)
 where public.account_contacts.display is null
    or (excluded.verified and not public.account_contacts.verified)
    or excluded.first_seen_at < public.account_contacts.first_seen_at
    or excluded.last_seen_at  > public.account_contacts.last_seen_at;

-- telegram_links: the pre-March bot's table. It has no proof-of-ownership flag, so these
-- are recorded as known but not verified.
insert into public.account_contacts (account_id, channel, value, display, verified, source, first_seen_at, last_seen_at)
select l.account_id, 'telegram', l.telegram_id::text,
       coalesce(
         '@' || nullif(btrim(l.username), ''),
         nullif(btrim(concat_ws(' ', l.first_name, l.last_name)), '')),
       false,
       'telegram_link',
       coalesce(l.first_seen_at, l.created_at, now()),
       coalesce(l.last_active_at, l.updated_at, l.created_at, now())
  from public.telegram_links l
on conflict (account_id, channel, value) do update
   set display       = coalesce(public.account_contacts.display, excluded.display),
       first_seen_at = least(public.account_contacts.first_seen_at, excluded.first_seen_at),
       last_seen_at  = greatest(public.account_contacts.last_seen_at, excluded.last_seen_at)
 where public.account_contacts.display is null
    or excluded.first_seen_at < public.account_contacts.first_seen_at
    or excluded.last_seen_at  > public.account_contacts.last_seen_at;

-- 6. Indexes -------------------------------------------------------------------
create unique index if not exists support_tickets_reply_token_key
  on public.support_tickets (reply_token);
-- The inbox: one status group, newest conversation first.
create index if not exists support_tickets_status_last_message_idx
  on public.support_tickets (status, last_message_at desc);
create index if not exists support_tickets_whatsapp_e164_idx
  on public.support_tickets (whatsapp_e164) where whatsapp_e164 is not null;
create index if not exists support_tickets_whatsapp_user_idx
  on public.support_tickets (whatsapp_user_id) where whatsapp_user_id is not null;
create index if not exists support_tickets_contact_email_lower_idx
  on public.support_tickets (lower(contact_email)) where contact_email is not null;
create index if not exists support_tickets_account_idx
  on public.support_tickets (account_id);
create index if not exists support_ticket_events_ticket_created_idx
  on public.support_ticket_events (ticket_id, created_at);
-- "Which account has this address?" (the unique key leads with account_id).
create index if not exists account_contacts_channel_value_idx
  on public.account_contacts (channel, value);
create index if not exists support_attachments_message_idx
  on public.support_attachments (message_id);
create index if not exists support_attachments_ticket_idx
  on public.support_attachments (ticket_id);

-- 7. Triggers (created last, so the backfill above did not fire them) -----------
drop trigger if exists support_ticket_touch on public.support_tickets;
create trigger support_ticket_touch
  before insert or update on public.support_tickets
  for each row execute function public.support_ticket_touch();

drop trigger if exists support_ticket_log_events on public.support_tickets;
create trigger support_ticket_log_events
  after update on public.support_tickets
  for each row execute function public.support_ticket_log_events();

drop trigger if exists support_message_after_insert on public.support_messages;
create trigger support_message_after_insert
  after insert on public.support_messages
  for each row execute function public.support_message_after_insert();

drop trigger if exists support_message_delivery_forward on public.support_messages;
create trigger support_message_delivery_forward
  before update of delivery_status on public.support_messages
  for each row execute function public.support_message_delivery_forward();

drop trigger if exists account_contact_sync on public.accounts;
create trigger account_contact_sync
  after insert or update of contact_method, contact_value, contact_verified on public.accounts
  for each row execute function public.account_contact_sync();

-- (support_ticket_opening_message keeps its existing trigger; only its function changed.)

commit;

notify pgrst, 'reload schema';
