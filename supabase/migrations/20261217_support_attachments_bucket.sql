-- Private Storage bucket for files customers send to support (email attachments now,
-- WhatsApp media later). Rows in public.support_attachments point into it by storage_path.
--
-- Private: nothing is readable without the service role. The admin serves a file through
-- a signed URL that lives two minutes (doppler-admin/src/lib/email-channel/store.ts).
-- No storage.objects policies are added on purpose: with none, anon and authenticated
-- have no access, and the service role bypasses RLS.
--
-- The admin also creates the bucket on first use, so either this file or the first
-- attachment is enough. Safe to run twice.

insert into storage.buckets (id, name, public, file_size_limit)
values ('support-attachments', 'support-attachments', false, 15728640)
on conflict (id) do update
   set public = false,
       file_size_limit = excluded.file_size_limit;
