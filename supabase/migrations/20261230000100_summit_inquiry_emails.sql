-- 623 Summit: emails about inquiries, and a record of bounced email (623Summit repo,
-- docs/finish-site-plan.md, owner approved 2026-12-30). Applied after
-- 20261105000100_summit_owner_names.sql.
--
-- A new inquiry queues an alert to the owners who asked for alerts and one short automatic reply to
-- the sender, through the queue of 20261031000100_summit_email_outbox.sql. Nothing is queued while
-- summit.email_settings.is_live is false. MailerSend's bounce reports arrive through 623's
-- summit-email-events Edge Function, which calls record_email_bounce().
--
-- A new enum value cannot be used in the transaction that adds it, so no constraint or SQL-language
-- function here names 'inquiry_alert' or 'inquiry_reply'; only the plpgsql trigger function does,
-- and Postgres reads those names when it runs. Rollback is at the end.

alter type summit.email_job_kind add value 'inquiry_alert';
alter type summit.email_job_kind add value 'inquiry_reply';

-- ---------------------------------------------------------------------------
-- The queue: a job belongs to a booking or an inquiry; a link request belongs to neither.
-- Inquiry jobs store no address: the worker reads it from the inquiry when it sends.
-- ---------------------------------------------------------------------------

alter table summit.email_jobs add column inquiry_id uuid references summit.inquiries (id) on delete cascade;

create index email_jobs_inquiry_idx on summit.email_jobs (inquiry_id) where inquiry_id is not null;

alter table summit.email_jobs drop constraint email_jobs_booking_required;
alter table summit.email_jobs add constraint email_jobs_booking_required
  check (num_nonnulls(booking_id, inquiry_id) = case when kind = 'guest_link' then 0 else 1 end);

alter table summit.email_jobs drop constraint email_jobs_event_check;
alter table summit.email_jobs add constraint email_jobs_event_check check (event in (
  'received', 'confirmed', 'dates_changed', 'declined', 'cancelled', 'expired',
  'address_fixed', 'fresh_link', 'link_requested', 'change_kept', 'inquiry_received'
));

-- ---------------------------------------------------------------------------
-- A new inquiry. Alerts and replies share one cap of 40 a day, so a flood of inquiries cannot use up
-- the daily limit that booking emails need. An address is replied to once a day at most, because
-- anyone can type someone else's address into the form.
-- ---------------------------------------------------------------------------

-- lock_timeout: the API cancels a statement after 8 seconds, and "when others" does not catch a
-- cancelled statement, so a long wait here would lose the inquiry. Giving up on each lock after
-- 1 second raises an ordinary error, which the handler below catches, well before that.
create function summit.queue_inquiry_email()
returns trigger
language plpgsql
security definer
set search_path = ''
set lock_timeout = '1s'
as $$
declare
  c_daily_cap constant integer := 40;
begin
  if not summit.email_is_live() then
    return null;
  end if;
  -- Held until the inquiry is saved, so two at once cannot both pass the counts below.
  perform pg_advisory_xact_lock(hashtext('summit_inquiry_email'));
  if (
    select count(*) from summit.email_jobs
    where inquiry_id is not null and created_at > now() - interval '24 hours'
  ) >= c_daily_cap then
    return null;
  end if;
  if cardinality((select owner_alert_to from summit.email_settings where id)) > 0 then
    insert into summit.email_jobs (kind, inquiry_id, event) values ('inquiry_alert', new.id, 'inquiry_received');
  end if;
  if not exists (
    select 1 from summit.email_jobs j join summit.inquiries i on i.id = j.inquiry_id
    where j.kind = 'inquiry_reply' and j.created_at > now() - interval '24 hours'
      and lower(i.email::text) = lower(new.email::text)
  ) then
    insert into summit.email_jobs (kind, inquiry_id, event) values ('inquiry_reply', new.id, 'inquiry_received');
  end if;
  return null;
exception when others then
  -- The fallback the plan requires (R4): a lost inquiry is worse than a lost email, so a fault in
  -- queueing is only warned about and the inquiry is still saved. The console lists it either way.
  raise warning 'summit.queue_inquiry_email queued nothing: % (%)', sqlerrm, sqlstate;
  return null;
end;
$$;

create trigger inquiries_queue_email
  after insert on summit.inquiries
  for each row execute function summit.queue_inquiry_email();

-- ---------------------------------------------------------------------------
-- Bounces. "not_sent" is what the console already shows as not delivered. Only a sent email with
-- this message id changes, so a repeated report, or one about Charlie Ward Realty's email from the
-- same MailerSend domain, does nothing.
-- ---------------------------------------------------------------------------

create function summit.record_email_bounce(p_message_id text, p_reason text)
returns void
language sql
security definer
set search_path = ''
as $$
  update summit.email_jobs set status = 'not_sent', last_error = 'bounced: ' || left(p_reason, 100)
  where provider_message_id = p_message_id and status = 'done';
$$;

-- A bounced email still used one of the day's sends, so anything MailerSend took is counted.
create or replace function summit.get_daily_send_room()
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select s.daily_limit - (
    select count(*)::integer from summit.email_jobs
    where (status = 'done' or provider_message_id is not null) and updated_at > now() - interval '24 hours'
  )
  from summit.email_settings s where s.id;
$$;

-- ---------------------------------------------------------------------------
-- Rights: nothing for anon or signed-in users; summit-email-events records bounces as service_role.
-- ---------------------------------------------------------------------------

revoke all on function summit.queue_inquiry_email(), summit.record_email_bounce(text, text)
from public, anon, authenticated;
grant execute on function summit.record_email_bounce(text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Rollback, as a new forward migration (owner-approved). To stop all sending at once instead:
-- update summit.email_settings set is_live = false where id;
--   drop trigger inquiries_queue_email on summit.inquiries;
--   drop function summit.queue_inquiry_email();
--   drop function summit.record_email_bounce(text, text);
--   -- then create or replace get_daily_send_room() exactly as in 20261031000100.
-- The enum values, the empty inquiry_id column and the wider constraints may stay: they do nothing.
-- ---------------------------------------------------------------------------
