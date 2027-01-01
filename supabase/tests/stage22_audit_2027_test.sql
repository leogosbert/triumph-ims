-- Tests for the corrections of the January 2027 audit (20270101000100_audit_corrections.sql).
\set ON_ERROR_STOP on
\set QUIET on
set client_min_messages = notice;

create schema if not exists tests;
grant usage on schema tests to authenticated;
create or replace function tests.login(p_email text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', (select id from auth.users where email = p_email),
                      'email', p_email, 'role', 'authenticated')::text, false);
end $$;
create or replace function tests.check(p_ok boolean, p_label text) returns void language plpgsql as $$
begin
  if p_ok is distinct from true then raise exception 'FAILED: %', p_label; end if;
  raise notice 'pass: %', p_label;
end $$;
create or replace function tests.blocked(p_sql text, p_label text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'FAILED (was allowed): %', p_label;
exception when others then
  if sqlerrm like 'FAILED%' then raise; end if;
  raise notice 'pass: % (blocked: %)', p_label, sqlerrm;
end $$;
grant execute on all functions in schema tests to authenticated;

insert into auth.users (email) values ('boss@a27.test'), ('sale@a27.test');
select tests.login('boss@a27.test'); set role authenticated;
select public.create_company('Audit Co') as co \gset
select public.invite_member(:'co', 'sale@a27.test', 'sales');
insert into public.clients (company_id, name) values (:'co', 'Mine Ltd') returning id as client \gset
insert into public.clients (company_id, name, tax_status) values (:'co', 'Embassy', 'Exempt') returning id as exempt \gset
insert into public.suppliers (company_id, name, email, phone) values (:'co', 'Lube Ltd', 'sales@lube.test', '0754000111') returning id as sup, code as supcode \gset
insert into public.products (company_id, sku, name, unit, selling_price) values (:'co', 'OIL', 'Oil', 'drum', 260000) returning id as oil \gset
insert into public.exchange_rates (company_id, currency, rate) values (:'co', 'USD', 2600);
reset role;
select tests.login('sale@a27.test'); set role authenticated; select public.accept_invitation((select id from public.my_invitations())); reset role;
select id as sale from auth.users where email = 'sale@a27.test' \gset
select tests.login('boss@a27.test'); set role authenticated;

-- ---- Quotation, rate and VAT --------------------------------------------------------------------------
select public.create_quotation(:'co', :'client', null) as q \gset
update public.quotations set currency = 'USD', exchange_rate = 2600 where id = :'q';
insert into public.quotation_lines (company_id, quotation_id, product_id, description, quantity, unit, unit_price)
values (:'co', :'q', :'oil', 'Oil', 2, 'drum', 100);
select public.submit_quotation(:'q');
select public.record_quotation_outcome(:'q', true, 'PO 1');
update public.exchange_rates set rate = 3200 where company_id = :'co' and currency = 'USD';
select public.create_invoice(:'co', null, :'q', null) as inv \gset
select public.issue_invoice(:'inv');
select tests.check((select exchange_rate = 2600 and status = 'issued' from public.invoices where id = :'inv'),
  'an invoice keeps the rate of its quotation after the company rate moved by more than 10%');

select public.create_quotation(:'co', :'exempt', null) as q2 \gset
insert into public.quotation_lines (company_id, quotation_id, product_id, description, quantity, unit, unit_price)
values (:'co', :'q2', :'oil', 'Oil', 1, 'drum', 260000);
select public.submit_quotation(:'q2');
select public.record_quotation_outcome(:'q2', true, 'PO 2');
select public.create_invoice(:'co', null, :'q2', null) as inv2 \gset
select tests.check((select vat_amount = 0 from public.invoices where id = :'inv2'), 'no VAT for an exempt client');

-- ---- Money dates, credit notes and profit -------------------------------------------------------------
select tests.blocked(format('select public.record_payment(%L, current_date + 3, 10, %L, null, 2600, null)', :'inv', 'cash'), 'a payment cannot be dated in the future');
select tests.blocked(format('select public.issue_credit_note(%L, 10, %L, current_date + 3)', :'inv', 'Wrong'), 'a credit note cannot be dated in the future');
select revenue_base as rev0 from public.invoice_profit where invoice_id = :'inv' \gset
select total / 2 as half from public.invoices where id = :'inv' \gset
select public.issue_credit_note(:'inv', :half, 'One drum returned', null) as cn \gset
select tests.check((select round(revenue_base) = round(:rev0 / 2.0) from public.invoice_profit where invoice_id = :'inv'),
  'a credit note of half the invoice halves what the order earned');
select tests.blocked(format('select public.void_payment(p.id, %L) from public.payments p where p.invoice_id = %L', 'x', :'inv'),
  'a credit note is cancelled as a credit note, not voided as a payment');

-- ---- Import keeps what the sheet leaves out ------------------------------------------------------------
select public.import_master_data(:'co', jsonb_build_array(jsonb_build_object('code', :'supcode', 'name', 'Lube Ltd', 'city', 'Mwanza')), '[]',
  '[{"sku":"OIL","name":"Oil 200 L"}]');
select tests.check((select email = 'sales@lube.test' and phone = '0754000111' and city = 'Mwanza' from public.suppliers where id = :'sup'),
  'importing a sheet without email and phone keeps them');
select tests.check((select selling_price = 260000 and unit = 'drum' and name = 'Oil 200 L' from public.products where id = :'oil'),
  'importing a sheet without prices keeps the price and the unit');

-- ---- Books --------------------------------------------------------------------------------------------
select tests.blocked(format('select public.gl_close_books(%L, current_date)', :'co'), 'today cannot be closed before it has ended');
select tests.blocked(format('select public.post_depreciation(%L, (current_date + interval ''1 month'')::date)', :'co'), 'no depreciation for a month that has not begun');

-- ---- Meetings -----------------------------------------------------------------------------------------
select public.meeting_save_series(:'co', null, jsonb_build_object('title', 'Briefing', 'frequency', 'daily', 'start_time', '23:30', 'minutes', 20)) as series \gset
select public.meeting_schedule_series(:'co', 7);
select public.meeting_save_series(:'co', :'series', jsonb_build_object('title', 'Briefing', 'frequency', 'daily', 'start_time', '23:45', 'minutes', 20));
select tests.check((select count(*) > 3 and bool_and(to_char(starts_at at time zone 'Africa/Dar_es_Salaam', 'HH24:MI') = '23:45')
                      from public.meetings where series_id = :'series' and status = 'planned' and starts_at > now()),
  'a new time of the regular meeting reaches the meetings already planned');
select public.meeting_create(:'co', jsonb_build_object('title', 'Plan', 'starts_at', now() + interval '2 days', 'attendees', jsonb_build_array(:'sale'))) as m \gset
select public.meeting_update(:'m', jsonb_build_object('starts_at', now() + interval '3 days'));
reset role;
select tests.check((select count(*) = 1 from public.notifications where user_id = :'sale' and title = 'Meeting changed: Plan'),
  'the people invited are told when a meeting moves');

-- ---- Dates on documents -------------------------------------------------------------------------------
select tests.login('boss@a27.test'); set role authenticated;
select tests.blocked(format('insert into public.expenses (company_id, description, amount, spent_on) values (%L, %L, 1000, current_date + 20)', :'co', 'Fuel'),
  'an expense cannot be dated in the future');
select tests.blocked(format('insert into public.hse_inspections (company_id, inspected_on) values (%L, current_date + 5)', :'co'),
  'an inspection cannot be dated in the future');
select tests.blocked(format('update public.companies set base_currency = %L where id = %L', 'USD', :'co'),
  'the main currency is fixed once there are documents');
reset role;
