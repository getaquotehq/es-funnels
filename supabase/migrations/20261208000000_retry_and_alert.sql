-- Never lose a lead between this project and QuoteLeadsHQ again.
--
-- What went wrong (James Elder, 6 Dec 2026): the leads trigger sends each new
-- lead to QuoteLeadsHQ once, through pg_net. That send failed, nothing retried
-- it, and nobody was told. The lead sat here, unsynced, until someone counted
-- the Google Sheet two days later.
--
-- This adds two safety nets, run every 10 minutes by pg_cron:
--   1. RETRY: any lead QuoteLeadsHQ hasn't confirmed (qlhq_synced_at is null),
--      at least 2 minutes old and under 14 days old, is sent again. QuoteLeadsHQ
--      matches re-sends on the lead id, so a retry never creates a duplicate.
--   2. ALERT: any lead still unconfirmed 30 minutes after it came in gets one
--      email to contact@quoteleads.com.au (via ql-hq's notify-internal), so a
--      person knows within half an hour instead of days.
--
-- Safe to run more than once. Run it in this project's SQL editor.

create extension if not exists pg_cron;
create extension if not exists pg_net;

alter table public.leads
  add column if not exists qlhq_attempts   integer not null default 0,
  add column if not exists qlhq_alerted_at timestamptz;
-- anon keeps its column-level insert grant only, so the website can't set these.

-- 1. Retry ------------------------------------------------------------------
create or replace function public.retry_unsynced_leads()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.leads;
  n integer := 0;
begin
  for r in
    select * from public.leads
    where qlhq_synced_at is null
      and created_at < now() - interval '2 minutes'
      and created_at > now() - interval '14 days'
    order by created_at
    limit 50
  loop
    begin
      perform public.send_lead_to_qlhq(r);
      update public.leads set qlhq_attempts = qlhq_attempts + 1 where id = r.id;
      n := n + 1;
    exception when others then
      raise warning 'retry to ql-hq failed for lead %: %', r.id, sqlerrm;
    end;
  end loop;
  return n;
end;
$$;

-- 2. Alert ------------------------------------------------------------------
create or replace function public.alert_unsynced_leads()
returns integer
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  r public.leads;
  n integer := 0;
  body text;
begin
  for r in
    select * from public.leads
    where qlhq_synced_at is null
      and qlhq_alerted_at is null
      and created_at < now() - interval '30 minutes'
      and created_at > now() - interval '14 days'
    order by created_at
  loop
    body := format(
      '<p><b>An Energy Saver Hub lead has not been confirmed by QuoteLeadsHQ after 30 minutes.</b></p>'
      '<p>Name: %s<br>Phone: %s<br>Email: %s<br>Suburb: %s %s<br>Submitted: %s (Melbourne)<br>Bill uploaded: %s<br>Send attempts so far: %s</p>'
      '<p>The system keeps retrying every 10 minutes. Check The Pirotta Group''s leads in QuoteLeadsHQ. '
      'If the lead is there but its bill is missing, only the bill failed. If the lead is not there, add it by hand and tell Mark, '
      'and check the forward-to-qlhq function in the Energy Saver Hub Supabase project.</p>'
      '<p>ESH lead id: %s</p>',
      coalesce(r.name, '?'), coalesce(r.phone, '?'), coalesce(r.email, '?'),
      coalesce(r.suburb, ''), coalesce(r.postcode, ''),
      to_char(r.created_at at time zone 'Australia/Melbourne', 'DD Mon YYYY HH12:MI am'),
      case when r.bill_path is not null then 'Yes' else 'No' end,
      r.qlhq_attempts, r.id
    );
    begin
      perform net.http_post(
        url     := 'https://wjadekgptkstfdootuol.supabase.co/functions/v1/notify-internal',
        body    := jsonb_build_object(
          'subject', format('Lead not in QuoteLeadsHQ: %s (Energy Saver Hub)', coalesce(r.name, 'unknown')),
          'body', body),
        headers := jsonb_build_object('Content-Type', 'application/json'),
        timeout_milliseconds := 30000
      );
      update public.leads set qlhq_alerted_at = now() where id = r.id;
      n := n + 1;
    exception when others then
      raise warning 'alert for lead % failed: %', r.id, sqlerrm;
    end;
  end loop;
  return n;
end;
$$;

revoke all on function public.retry_unsynced_leads() from public, anon, authenticated;
revoke all on function public.alert_unsynced_leads() from public, anon, authenticated;

-- 3. Schedule: every 10 minutes ---------------------------------------------
-- cron.schedule with the same name replaces the existing job.
select cron.schedule(
  'esh-qlhq-safety-net',
  '*/10 * * * *',
  $job$select public.retry_unsynced_leads(); select public.alert_unsynced_leads();$job$
);

-- The lead inbox shows the new columns too.
create or replace view public.lead_inbox
with (security_invoker = true) as
select
  to_char(created_at at time zone 'Australia/Melbourne', 'DD Mon YYYY HH12:MI am') as received,
  name, phone, email, suburb, postcode,
  case when bill_path is not null then 'Yes' else 'No' end as bill_uploaded,
  bill_path as bill_in_storage,
  interest, existing_solar, solar_age, feed_in_tariff, has_battery,
  bill_range, ownership, timeframe,
  tracking->>'utm_campaign' as campaign,
  case when qlhq_synced_at is not null then 'Yes' else 'No' end as in_quoteleadshq,
  id,
  qlhq_attempts as send_attempts
from public.leads
order by created_at desc;
revoke all on public.lead_inbox from anon, authenticated;
