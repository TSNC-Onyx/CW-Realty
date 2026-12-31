-- 623 Summit's inquiry emails and bounce records (20261230000100_summit_inquiry_emails.sql;
-- 623Summit repo, docs/finish-site-plan.md R1–R4 and R8).
begin;
select plan(26);

-- Start from a known state (local runs may have real rows; everything here is rolled back).
delete from summit.email_jobs;
delete from summit.inquiries;
update summit.email_settings set is_live = false, worker_url = null, reply_to = null,
  owner_alert_to = array['alerts@test.cwr']::extensions.citext[], daily_limit = 200;

create function pg_temp.id(p_n integer)
returns uuid
language sql
immutable
as $$
  select ('f3400000-0000-0000-0000-' || lpad(p_n::text, 12, '0'))::uuid;
$$;

create function pg_temp.inquire(p_n integer, p_email text)
returns void
language sql
as $$
  insert into summit.inquiries (id, name, email, topic, message)
  values (pg_temp.id(p_n), 'Test Sender', p_email, 'General inquiry', 'Hello');
$$;

-- One inquiry's jobs as kind:event:status, sorted (now() is fixed, so created_at cannot order them).
create function pg_temp.jobs(p_n integer)
returns text[]
language sql
as $$
  select coalesce(array_agg(kind::text || ':' || event || ':' || status::text order by 1), '{}')
  from summit.email_jobs where inquiry_id = pg_temp.id(p_n);
$$;

-- Stays sit thousands of days out so they never meet a local booking's dates.
create function pg_temp.book(p_n integer, p_days integer)
returns void
language sql
as $$
  insert into summit.bookings (id, check_in, check_out, guests, occasion, name, email, phone, status, source, hold_expires_at)
  values (pg_temp.id(p_n), current_date + p_days, current_date + p_days + 3, 2, 'Other', 'Test Guest', 'guest@example.test',
          '5550001111', 'pending', 'website', now() + interval '48 hours');
$$;

-- ---------------------------------------------------------------- Gap: true before this migration too
select pg_temp.inquire(1, 'off@example.test');
select results_eq(
  $$ select (select count(*)::int from summit.inquiries where id = pg_temp.id(1)), (select count(*)::int from summit.email_jobs) $$,
  $$ values (1, 0) $$,
  'R1: an inquiry sent while email is off is saved and queues nothing'
);

-- ---------------------------------------------------------------- R1: what one inquiry queues
update summit.email_settings set is_live = true;
select pg_temp.inquire(2, 'sender@example.test');
select is(
  pg_temp.jobs(2),
  array['inquiry_alert:inquiry_received:pending', 'inquiry_reply:inquiry_received:pending'],
  'R1: an inquiry queues one owner alert and one automatic reply'
);
select is(
  (select count(*)::int from summit.email_jobs where inquiry_id = pg_temp.id(2) and (booking_id is not null or recipient_email is not null)),
  0,
  'R1: inquiry jobs store neither a booking nor an address'
);
update summit.email_settings set owner_alert_to = null;
select pg_temp.inquire(3, 'no-owners@example.test');
select is(pg_temp.jobs(3), array['inquiry_reply:inquiry_received:pending'], 'R1: with no alert owners only the reply is queued');
update summit.email_settings set owner_alert_to = array['alerts@test.cwr']::extensions.citext[];
select is(
  (select jsonb_agg(distinct job ->> 'inquiry_id' order by job ->> 'inquiry_id') from jsonb_array_elements(summit.claim_email_jobs(10)) job),
  jsonb_build_array(pg_temp.id(2)::text, pg_temp.id(3)::text),
  'R1: a claimed job tells the worker which inquiry it is for'
);

-- ---------------------------------------------------------------- R2: one reply a day per address
select pg_temp.inquire(4, 'SENDER@Example.test');
select is(
  pg_temp.jobs(4),
  array['inquiry_alert:inquiry_received:pending'],
  'R2: a second inquiry within 24 hours, in another letter case, alerts the owners but gets no reply'
);
update summit.email_jobs set created_at = now() - interval '25 hours' where inquiry_id = pg_temp.id(2);
select pg_temp.inquire(5, 'sender@example.test');
select is(
  pg_temp.jobs(5),
  array['inquiry_alert:inquiry_received:pending', 'inquiry_reply:inquiry_received:pending'],
  'R2: a day later the same address is replied to again'
);

-- ---------------------------------------------------------------- The queue's own rules
select throws_ok(
  $$ insert into summit.email_jobs (kind, event) values ('inquiry_alert', 'inquiry_received') $$,
  '23514', null, 'An inquiry job must name its inquiry'
);
select throws_ok(
  $$ insert into summit.email_jobs (kind, event) values ('guest', 'received') $$,
  '23514', null, 'A booking job must still name its booking'
);
select throws_ok(
  $$ insert into summit.email_jobs (kind, event, recipient_email, inquiry_id) values ('guest_link', 'link_requested', 'a@example.test', pg_temp.id(2)) $$,
  '23514', null, 'A link request names neither'
);
delete from summit.inquiries where id = pg_temp.id(5);
select is(pg_temp.jobs(5), '{}'::text[], 'Deleting an inquiry deletes its waiting emails');

-- ---------------------------------------------------------------- R3: the shared daily cap
delete from summit.email_jobs;
insert into summit.email_jobs (kind, inquiry_id, event) select 'inquiry_alert', pg_temp.id(2), 'inquiry_received' from generate_series(1, 39);
select pg_temp.inquire(6, 'last@example.test');
select is(
  pg_temp.jobs(6),
  array['inquiry_alert:inquiry_received:pending', 'inquiry_reply:inquiry_received:pending'],
  'R3: under 40 inquiry emails in 24 hours, the next inquiry still queues its pair'
);
delete from summit.email_jobs where inquiry_id = pg_temp.id(6) and kind = 'inquiry_reply';
select pg_temp.inquire(7, 'capped@example.test');
select results_eq(
  $$ select pg_temp.jobs(7), (select count(*)::int from summit.inquiries where id = pg_temp.id(7)) $$,
  $$ values ('{}'::text[], 1) $$,
  'R3: at 40 an inquiry is saved but queues nothing'
);
select pg_temp.book(20, 3400);
select is(
  (select array_agg(kind::text order by kind::text) from summit.email_jobs where booking_id = pg_temp.id(20)),
  array['guest', 'owner_alert'],
  'R3: a booking still queues its emails when inquiries are capped'
);
update summit.email_jobs set created_at = now() - interval '25 hours' where inquiry_id is not null;
select pg_temp.inquire(8, 'next-day@example.test');
select is(cardinality(pg_temp.jobs(8)), 2, 'R3: emails older than 24 hours no longer count toward the cap');

-- ---------------------------------------------------------------- R4: a queueing fault never loses the inquiry
delete from summit.email_jobs;
create function pg_temp.refuse_job()
returns trigger
language plpgsql
as $$
begin
  raise exception 'queue is broken';
end;
$$;
create trigger test_refuse_job before insert on summit.email_jobs for each row execute function pg_temp.refuse_job();
select lives_ok($$ select pg_temp.inquire(9, 'fault@example.test') $$, 'R4: an inquiry does not fail when its emails cannot be queued');
select results_eq(
  $$ select (select count(*)::int from summit.inquiries where id = pg_temp.id(9)), (select count(*)::int from summit.email_jobs) $$,
  $$ values (1, 0) $$,
  'R4: the inquiry is saved'
);
drop trigger test_refuse_job on summit.email_jobs;
-- A real wait needs two sessions, which pgTAP does not have, so the setting itself is pinned.
select ok(
  (select proconfig @> array['lock_timeout=1s'] from pg_proc where oid = 'summit.queue_inquiry_email()'::regprocedure),
  'R4: queueing gives up on a lock after 1 second, before the API''s own 8-second limits cancel the inquiry'
);

-- ---------------------------------------------------------------- R8: bounces
insert into summit.email_jobs (id, kind, inquiry_id, event, status, provider_message_id) values
  (pg_temp.id(101), 'inquiry_reply', pg_temp.id(2), 'inquiry_received', 'done', 'ms-1'),
  (pg_temp.id(102), 'inquiry_reply', pg_temp.id(3), 'inquiry_received', 'done', 'ms-2'),
  (pg_temp.id(103), 'inquiry_reply', pg_temp.id(4), 'inquiry_received', 'pending', 'ms-3');
create function pg_temp.states()
returns text[]
language sql
as $$
  select array_agg(provider_message_id || ':' || status::text || coalesce(':' || last_error, '') order by id) from summit.email_jobs;
$$;
select summit.record_email_bounce('ms-1', repeat('x', 150));
select is(
  pg_temp.states(),
  array['ms-1:not_sent:bounced: ' || repeat('x', 100), 'ms-2:done', 'ms-3:pending'],
  'R8: a bounce marks only the sent email with that id, with a shortened reason'
);
select summit.record_email_bounce('ms-1', 'second report');
select summit.record_email_bounce('ms-3', 'not sent yet');
select summit.record_email_bounce('ms-unknown', 'someone else''s');
select is(
  pg_temp.states(),
  array['ms-1:not_sent:bounced: ' || repeat('x', 100), 'ms-2:done', 'ms-3:pending'],
  'R8: a repeat, an email not sent yet and an unknown id change nothing'
);
delete from summit.email_jobs where id <> pg_temp.id(101);
select is(summit.get_daily_send_room(), 199, 'R8: a bounced email still counts toward the daily limit');
update summit.email_jobs set provider_message_id = null where id = pg_temp.id(101);
select is(summit.get_daily_send_room(), 200, 'R8: an email MailerSend never took does not count');

-- ---------------------------------------------------------------- R8: rights
select is(
  (select array_agg(r.role || ':' || has_function_privilege(r.role, 'summit.record_email_bounce(text, text)', 'execute') order by r.role)
   from unnest(array['anon', 'authenticated', 'service_role']) as r(role)),
  array['anon:false', 'authenticated:false', 'service_role:true'],
  'R8: only the Edge Functions can record a bounce'
);
select is(
  (select array_agg(r.role || ':' || has_function_privilege(r.role, 'summit.queue_inquiry_email()', 'execute') order by r.role)
   from unnest(array['anon', 'authenticated']) as r(role)),
  array['anon:false', 'authenticated:false'],
  'R8: neither anon nor signed-in users can call the queueing function'
);
set local role anon;
select throws_ok($$ select summit.record_email_bounce('ms-1', 'x') $$, '42501', null, 'R8: anon is refused');
reset role;
set local role authenticated;
select throws_ok($$ select summit.record_email_bounce('ms-1', 'x') $$, '42501', null, 'R8: a signed-in user is refused');
reset role;

select * from finish();
rollback;
