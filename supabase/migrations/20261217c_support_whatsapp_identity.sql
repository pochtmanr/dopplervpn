-- WhatsApp identity without a phone number (2026-12-17)
--
-- What this does, in plain words:
--
--   Since 2026 WhatsApp identifies a customer by a "business-scoped user id" (for example
--   US.13491208655302741918). A customer who uses a WhatsApp username can write to us
--   without WhatsApp telling us their phone number at all. The inbox stores that id in
--   support_tickets.whatsapp_user_id (added by 20261217_support_inbox_v2.sql).
--
--   Two existing checks assumed a WhatsApp customer always has a number:
--
--     support_tickets_contact_check                 "a ticket must have some way to reach the customer"
--     support_tickets_preference_destination_check  "preferred channel 'whatsapp' needs a number"
--
--   Both would reject a ticket opened by such a customer, and their message would be lost.
--   This migration lets whatsapp_user_id count as a contact and as a WhatsApp destination.
--   Nothing else changes: every row that passed before still passes, so no data is touched.
--
-- The bots and the public web form need no change (they never write whatsapp_user_id).
-- Run after 20261217_support_inbox_v2.sql. Safe to run twice.

begin;

do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'support_tickets'
                    and column_name = 'whatsapp_user_id') then
    raise exception 'support_tickets.whatsapp_user_id is missing: apply 20261217_support_inbox_v2.sql first';
  end if;
end $$;

alter table public.support_tickets drop constraint if exists support_tickets_contact_check;
alter table public.support_tickets
  add constraint support_tickets_contact_check
  check (
    contact_email is not null
    or telegram_user_id is not null
    or telegram_username is not null
    or whatsapp_e164 is not null
    or whatsapp_user_id is not null
  );

alter table public.support_tickets drop constraint if exists support_tickets_preference_destination_check;
alter table public.support_tickets
  add constraint support_tickets_preference_destination_check
  check (
    preferred_reply_channel is null
    or (preferred_reply_channel = 'email' and contact_email is not null)
    or (preferred_reply_channel = 'telegram' and (telegram_user_id is not null or telegram_username is not null))
    or (preferred_reply_channel = 'whatsapp' and (whatsapp_e164 is not null or whatsapp_user_id is not null))
  );

-- A user id is short. The cap keeps a malformed webhook from storing a page of text.
do $$
begin
  if not exists (select 1 from pg_constraint
                  where conname = 'support_tickets_whatsapp_user_id_check'
                    and conrelid = 'public.support_tickets'::regclass) then
    alter table public.support_tickets
      add constraint support_tickets_whatsapp_user_id_check
      check (whatsapp_user_id is null or char_length(whatsapp_user_id) between 3 and 160);
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
