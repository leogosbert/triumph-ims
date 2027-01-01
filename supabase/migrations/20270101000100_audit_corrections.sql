-- Corrections from the January 2027 audit of LeMoSp.
-- Only functions, triggers and three new columns: no existing record is changed.
-- Safe to run more than once.

-- Base-currency prices (catalogue price, last cost) written into a document in another currency.
create or replace function public.from_base(p_amount numeric, p_rate numeric)
returns numeric language sql immutable set search_path = '' as $$
  select round(p_amount / coalesce(nullif(p_rate, 0), 1), 2)
$$;
revoke all on function public.from_base(numeric, numeric) from public, anon;
grant execute on function public.from_base(numeric, numeric) to authenticated, service_role;

create or replace function public.client_vat_rate(p_client uuid)
returns numeric language sql stable security definer set search_path = '' as $$
  select case when c.tax_status in ('Exempt', 'Zero-rated') then 0 else co.vat_rate end
    from public.clients c join public.companies co on co.id = c.company_id
   where c.id = p_client
$$;
revoke all on function public.client_vat_rate(uuid) from public, anon, authenticated;
grant execute on function public.client_vat_rate(uuid) to service_role;

-- A rate taken over from the document before it (quotation to invoice, invoice to payment, a revision) stays
-- valid, even when the company rate has moved more than 10% since.
CREATE OR REPLACE FUNCTION public.check_exchange_rate()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_base text;
  v_trusted numeric;
  v_row jsonb := to_jsonb(new);
  v_same boolean := false;
begin
  if tg_op = 'UPDATE' and new.currency is not distinct from old.currency
     and new.exchange_rate is not distinct from old.exchange_rate then
    return new;
  end if;
  select base_currency into v_base from public.companies where id = new.company_id;
  if new.currency = v_base then
    new.exchange_rate := 1;
    return new;
  end if;
  if tg_op = 'INSERT' and new.exchange_rate is not null and new.exchange_rate <> 1 then
    if tg_table_name = 'invoices' and v_row ->> 'quotation_id' is not null then
      select q.currency = new.currency and q.exchange_rate = new.exchange_rate into v_same
        from public.quotations q where q.id = (v_row ->> 'quotation_id')::uuid and q.company_id = new.company_id;
    elsif tg_table_name = 'payments' then
      select i.currency = new.currency and i.exchange_rate = new.exchange_rate into v_same
        from public.invoices i where i.id = (v_row ->> 'invoice_id')::uuid and i.company_id = new.company_id;
    elsif tg_table_name = 'supplier_payments' then
      select b.currency = new.currency and b.exchange_rate = new.exchange_rate into v_same
        from public.supplier_bills b where b.id = (v_row ->> 'bill_id')::uuid and b.company_id = new.company_id;
    elsif tg_table_name = 'quotations' and coalesce((v_row ->> 'revision')::int, 0) > 0 then
      select exists (select 1 from public.quotations q
                      where q.company_id = new.company_id and q.number = v_row ->> 'number'
                        and q.currency = new.currency and q.exchange_rate = new.exchange_rate) into v_same;
    end if;
    if coalesce(v_same, false) then
      return new;
    end if;
  end if;
  select rate into v_trusted from public.exchange_rates where company_id = new.company_id and currency = new.currency;
  if v_trusted is null then
    raise exception 'Set the % exchange rate first (Finance → Exchange rates; management or finance).', new.currency
      using errcode = '22023';
  end if;
  if new.exchange_rate is null or new.exchange_rate = 1 then
    new.exchange_rate := v_trusted;
  elsif abs(new.exchange_rate - v_trusted) / v_trusted > 0.10 then
    raise exception 'Exchange rate % for % is more than 10%% away from the company rate %. Ask finance to update the rate.',
      trim_scale(new.exchange_rate), new.currency, trim_scale(v_trusted) using errcode = '22023';
  end if;
  return new;
end;
$function$;

-- Purchase orders in another currency: the last cost is kept in the base currency, so it is converted.
CREATE OR REPLACE FUNCTION public.create_purchase_order(p_company uuid, p_supplier uuid, p_quotation uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  sup public.suppliers;
  c public.companies;
  v_po uuid;
begin
  if not public.has_role(p_company, array['management', 'procurement']::public.app_role[]) then
    raise exception 'Only management and procurement can create purchase orders.' using errcode = '42501';
  end if;
  select * into sup from public.suppliers where id = p_supplier and company_id = p_company;
  if sup.id is null then raise exception 'Supplier not found.' using errcode = '22023'; end if;
  select * into c from public.companies where id = p_company;

  insert into public.purchase_orders (company_id, supplier_id, quotation_id, currency, exchange_rate, payment_terms,
         incoterms, vat_rate, terms, expected_date, created_by)
  values (p_company, p_supplier, p_quotation, sup.currency, 1, sup.payment_terms, sup.incoterms,
         case when coalesce(lower(sup.country), 'tanzania') in ('tanzania', 'tz') then c.vat_rate else 0 end,
         c.po_terms,
         case when sup.lead_time_days is not null then (now() at time zone 'Africa/Dar_es_Salaam')::date + sup.lead_time_days end,
         auth.uid())
  returning id into v_po;

  if p_quotation is not null then
    insert into public.po_lines (company_id, po_id, line_no, product_id, description, quantity, unit, unit_price)
    select p_company, v_po, l.line_no, l.product_id, l.description, l.quantity, l.unit,
           public.from_base(coalesce(pc.last_cost, 0), (select o.exchange_rate from public.purchase_orders o where o.id = v_po))
      from public.quotation_lines l
      left join public.product_costs pc on pc.product_id = l.product_id
     where l.quotation_id = p_quotation and l.company_id = p_company and not l.is_service
     order by l.line_no;
  end if;
  return v_po;
end;
$function$;
CREATE OR REPLACE FUNCTION public.requisition_to_po(p_id uuid, p_supplier uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r public.requisitions;
  v_po uuid;
begin
  select * into r from public.requisitions where id = p_id for update;
  if r.id is null or not public.has_role(r.company_id, array['management', 'procurement']::public.app_role[]) then
    raise exception 'Only management and procurement can order.' using errcode = '42501';
  end if;
  if r.status <> 'approved' then raise exception 'Only an approved request can be ordered.' using errcode = '22023'; end if;
  v_po := public.create_purchase_order(r.company_id, p_supplier, null);
  insert into public.po_lines (company_id, po_id, line_no, product_id, description, quantity, unit, unit_price)
  select r.company_id, v_po, row_number() over (order by l.created_at, l.id), l.product_id, l.description, l.quantity, l.unit,
         public.from_base(coalesce(pc.last_cost, 0), (select o.exchange_rate from public.purchase_orders o where o.id = v_po))
    from public.requisition_lines l
    left join public.product_costs pc on pc.product_id = l.product_id
   where l.requisition_id = p_id;
  update public.purchase_orders
     set notes = concat_ws(E'\n', notes, 'From purchase request ' || r.number),
         expected_date = coalesce(expected_date, r.needed_by)
   where id = v_po;
  perform set_config('ims.status_change', 'on', true);
  update public.requisitions set status = 'ordered', po_id = v_po where id = p_id;
  perform set_config('ims.status_change', 'off', true);
  update public.notifications set read_at = now()
   where company_id = r.company_id and read_at is null and dedupe_key = 'req-ok-' || p_id;
  perform public.notify(r.company_id, r.created_by, 'requisition', 'info', 'Your purchase request is being ordered',
    r.number || ' · ' || (select number from public.purchase_orders where id = v_po), '/requisitions/' || p_id, 'req-po-' || p_id);
  return v_po;
end;
$function$;
CREATE OR REPLACE FUNCTION public.create_quotation(p_company uuid, p_client uuid, p_rfq uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_client public.clients;
  v_company public.companies;
  v_id uuid;
  v_vat numeric;
  r record;
begin
  if not public.has_role(p_company, array['management', 'sales']::public.app_role[]) then
    raise exception 'Only management and sales can create quotations.' using errcode = '42501';
  end if;
  select * into v_company from public.companies where id = p_company;
  select * into v_client from public.clients where id = p_client and company_id = p_company;
  if v_client.id is null then
    raise exception 'Client not found.' using errcode = '22023';
  end if;
  if p_rfq is not null and not exists (select 1 from public.rfqs where id = p_rfq and company_id = p_company and client_id = p_client) then
    raise exception 'That RFQ belongs to a different client.' using errcode = '22023';
  end if;

  v_vat := case when v_client.tax_status in ('Exempt', 'Zero-rated') then 0 else v_company.vat_rate end;

  insert into public.quotations (company_id, rfq_id, client_id, contact_name, client_ref, currency, exchange_rate,
                                 valid_until, payment_terms, vat_rate, terms, created_by)
  select p_company, p_rfq, p_client, r2.contact_name, r2.client_ref, v_client.currency, 1,
         (now() at time zone 'Africa/Dar_es_Salaam')::date + v_company.quote_validity_days,
         v_client.payment_terms, v_vat, v_company.quote_terms, auth.uid()
  from (select (select contact_name from public.rfqs where id = p_rfq) as contact_name,
               (select client_ref from public.rfqs where id = p_rfq) as client_ref) r2
  returning id into v_id;

  if p_rfq is not null then
    -- Copy the requested items; prices start from the catalogue (base currency).
    for r in select l.*, p.selling_price from public.rfq_lines l
             left join public.products p on p.id = l.product_id
             where l.rfq_id = p_rfq order by l.line_no loop
      insert into public.quotation_lines (company_id, quotation_id, line_no, product_id, description, quantity, unit, unit_price)
      values (p_company, v_id, r.line_no, r.product_id, r.description, r.quantity, r.unit, public.from_base(coalesce(r.selling_price, 0), (select q.exchange_rate from public.quotations q where q.id = v_id)));
    end loop;
    perform set_config('ims.status_change', 'on', true);
    update public.rfqs set status = 'quoting' where id = p_rfq and status = 'new';
    perform set_config('ims.status_change', 'off', true);
  end if;
  return v_id;
end;
$function$;

-- Invoices: no VAT for exempt and zero-rated clients, catalogue prices converted, and goods already invoiced
-- through the quotation are not invoiced again from the delivery note.
CREATE OR REPLACE FUNCTION public.create_invoice(p_company uuid, p_client uuid, p_quotation uuid, p_delivery uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_id uuid;
  q public.quotations;
  d public.deliveries;
  cl public.clients;
  co public.companies;
  v_existing text;
begin
  if not public.has_role(p_company, array['management', 'finance']::public.app_role[]) then
    raise exception 'Only management and finance can create invoices.' using errcode = '42501';
  end if;
  select * into co from public.companies where id = p_company;

  if p_delivery is not null then
    select * into d from public.deliveries where id = p_delivery and company_id = p_company for update;
    if d.id is null then raise exception 'Delivery not found.' using errcode = '22023'; end if;
    if d.status <> 'delivered' then raise exception 'Only delivered goods can be invoiced from a delivery note.' using errcode = '22023'; end if;
    select coalesce(nullif(number, ''), 'a draft invoice') into v_existing from public.invoices
     where delivery_id = p_delivery and status <> 'cancelled' limit 1;
    if v_existing is not null then
      raise exception 'This delivery is already invoiced (%).', v_existing using errcode = '22023';
    end if;
    p_client := d.client_id;
    p_quotation := d.quotation_id;
  end if;

  if p_quotation is not null then
    select * into q from public.quotations where id = p_quotation and company_id = p_company for update;
    if q.id is null then raise exception 'Quotation not found.' using errcode = '22023'; end if;
    if q.status <> 'accepted' then raise exception 'Only accepted quotations can be invoiced.' using errcode = '22023'; end if;
    p_client := q.client_id;
  end if;

  select * into cl from public.clients where id = p_client and company_id = p_company;
  if cl.id is null then raise exception 'Client not found.' using errcode = '22023'; end if;

  insert into public.invoices (company_id, client_id, quotation_id, delivery_id, currency, exchange_rate, client_ref,
                               contact_name, payment_terms, vat_rate, terms, created_by)
  values (p_company, p_client, p_quotation, p_delivery,
          coalesce(q.currency, cl.currency, co.base_currency), coalesce(q.exchange_rate, 1),
          q.client_ref, q.contact_name, coalesce(q.payment_terms, cl.payment_terms),
          coalesce(q.vat_rate, public.client_vat_rate(p_client)), co.invoice_terms, auth.uid())
  returning id into v_id;

  if p_delivery is not null then
    insert into public.invoice_lines (company_id, invoice_id, line_no, product_id, quotation_line_id, description, quantity,
                                      unit, unit_price, discount_pct)
    select p_company, v_id, x.line_no, x.product_id, x.quotation_line_id, x.description, x.to_bill, x.unit, x.price, x.disc
      from (select dl.line_no, dl.product_id, dl.quotation_line_id, dl.description, dl.unit,
                   coalesce(ql.unit_price,
                            public.from_base(p.selling_price, (select i.exchange_rate from public.invoices i where i.id = v_id)), 0) as price,
                   coalesce(ql.discount_pct, 0) as disc,
                   case when ql.id is null then dl.quantity
                        else least(dl.quantity,
                               greatest(ql.quantity, (select coalesce(sum(o.quantity), 0) from public.delivery_lines o
                                                        join public.deliveries od on od.id = o.delivery_id
                                                       where o.quotation_line_id = ql.id and od.status not in ('failed', 'cancelled')))
                               - (select coalesce(sum(il.quantity), 0) from public.invoice_lines il
                                    join public.invoices i on i.id = il.invoice_id
                                   where il.quotation_line_id = ql.id and i.status <> 'cancelled' and i.id <> v_id)) end as to_bill
              from public.delivery_lines dl
              left join public.quotation_lines ql on ql.id = dl.quotation_line_id
              left join public.products p on p.id = dl.product_id
             where dl.delivery_id = p_delivery) x
     where x.to_bill > 0
     order by x.line_no;
    if not found and exists (select 1 from public.delivery_lines where delivery_id = p_delivery) then
      raise exception 'Everything on this delivery has already been invoiced through its quotation.' using errcode = '22023';
    end if;
  elsif p_quotation is not null then
    insert into public.invoice_lines (company_id, invoice_id, line_no, product_id, quotation_line_id, description, quantity,
                                      unit, unit_price, discount_pct)
    select p_company, v_id, x.line_no, x.product_id, x.id, x.description, x.remaining, x.unit, x.unit_price, x.discount_pct
      from (select ql.*, ql.quantity - coalesce((select sum(il.quantity) from public.invoice_lines il
                                                   join public.invoices i on i.id = il.invoice_id
                                                  where il.quotation_line_id = ql.id and i.status <> 'cancelled'
                                                    and i.id <> v_id), 0) as remaining
              from public.quotation_lines ql where ql.quotation_id = p_quotation) x
     where x.remaining > 0
     order by x.line_no;
    if not found then
      raise exception 'Everything on this quotation has already been invoiced.' using errcode = '22023';
    end if;
  end if;
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.invoice_project(p_project uuid, p_milestones uuid[], p_hours_until date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  p public.projects;
  co public.companies;
  cl public.clients;
  v_id uuid;
  n integer := 0;
  m record;
  l record;
begin
  select * into p from public.projects where id = p_project for update;
  if p.id is null or not public.has_role(p.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Only management and finance can invoice projects.' using errcode = '42501';
  end if;
  select * into co from public.companies where id = p.company_id;
  select * into cl from public.clients where id = p.client_id;

  insert into public.invoices (company_id, client_id, currency, exchange_rate, payment_terms, vat_rate, terms, notes, created_by)
  values (p.company_id, p.client_id, p.currency, 1, cl.payment_terms, public.client_vat_rate(p.client_id), co.invoice_terms, p.number || ' · ' || p.name, auth.uid())
  returning id into v_id;

  for m in select * from public.project_milestones
            where project_id = p_project and id = any (coalesce(p_milestones, '{}')) and status <> 'invoiced'
            order by sort, due_on nulls last loop
    if m.amount is null or m.amount <= 0 then
      raise exception 'Milestone "%" has no amount.', m.title using errcode = '22023';
    end if;
    n := n + 1;
    insert into public.invoice_lines (company_id, invoice_id, line_no, description, quantity, unit, unit_price, is_service)
    values (p.company_id, v_id, n, p.name || ': ' || m.title, 1, 'milestone', m.amount, true);
    update public.project_milestones set status = 'invoiced', invoice_id = v_id where id = m.id;
  end loop;

  if p_hours_until is not null then
    for l in select t.rate, sum(t.hours) as hours, coalesce(nullif(btrim(pr.full_name), ''), pr.email, 'Team') as who
               from public.timesheets t left join public.profiles pr on pr.id = t.user_id
              where t.project_id = p_project and t.billable and t.invoice_id is null and t.work_date <= p_hours_until
                and coalesce(t.rate, 0) > 0
              group by t.rate, t.user_id, pr.full_name, pr.email
              order by who loop
      n := n + 1;
      insert into public.invoice_lines (company_id, invoice_id, line_no, description, quantity, unit, unit_price, is_service)
      values (p.company_id, v_id, n, p.name || ': ' || l.who || ' (to ' || to_char(p_hours_until, 'DD Mon YYYY') || ')',
              l.hours, 'hour', l.rate, true);
    end loop;
    update public.timesheets set invoice_id = v_id
     where project_id = p_project and billable and invoice_id is null and work_date <= p_hours_until and coalesce(rate, 0) > 0;
  end if;

  if n = 0 then
    raise exception 'Nothing to invoice: choose a milestone with an amount, or hours with a rate.' using errcode = '22023';
  end if;
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.invoice_service_job(p_job uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  j public.service_jobs;
  co public.companies;
  cl public.clients;
  v_id uuid;
  n integer := 0;
  l record;
begin
  select * into j from public.service_jobs where id = p_job for update;
  if j.id is null or not public.has_role(j.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Only management and finance can invoice jobs.' using errcode = '42501';
  end if;
  if j.status <> 'completed' then
    raise exception 'Complete the job before invoicing it.' using errcode = '22023';
  end if;
  select * into co from public.companies where id = j.company_id;
  select * into cl from public.clients where id = j.client_id;

  insert into public.invoices (company_id, client_id, quotation_id, currency, exchange_rate, payment_terms, vat_rate, terms, notes, created_by)
  values (j.company_id, j.client_id, null, j.currency, 1, cl.payment_terms, public.client_vat_rate(j.client_id), co.invoice_terms,
          j.number || ' · ' || j.title || coalesce(' · ' || j.site, ''), auth.uid())
  returning id into v_id;

  if j.price is not null then
    n := 1;
    insert into public.invoice_lines (company_id, invoice_id, line_no, description, quantity, unit, unit_price, is_service)
    values (j.company_id, v_id, n, j.title || ' (' || j.number || ')', 1, 'job', j.price, true);
  else
    for l in select sl.*, coalesce(p.item_type, case when sl.kind = 'material' then 'goods' else 'service' end) as itype
               from public.service_job_lines sl left join public.products p on p.id = sl.product_id
              where sl.job_id = p_job order by (sl.kind = 'labour') desc, sl.created_at loop
      n := n + 1;
      insert into public.invoice_lines (company_id, invoice_id, line_no, product_id, description, quantity, unit, unit_price, is_service)
      values (j.company_id, v_id, n, l.product_id, l.description, l.quantity, l.unit, l.unit_price, l.itype <> 'goods');
    end loop;
    for l in select t.rate, sum(t.hours) as hours, string_agg(distinct coalesce(nullif(btrim(pr.full_name), ''), pr.email), ', ') as who
               from public.timesheets t left join public.profiles pr on pr.id = t.user_id
              where t.job_id = p_job and t.billable and t.invoice_id is null and coalesce(t.rate, 0) > 0
              group by t.rate loop
      n := n + 1;
      insert into public.invoice_lines (company_id, invoice_id, line_no, description, quantity, unit, unit_price, is_service)
      values (j.company_id, v_id, n, 'Labour: ' || coalesce(l.who, 'team'), l.hours, 'hour', l.rate, true);
    end loop;
    update public.timesheets set invoice_id = v_id
     where job_id = p_job and billable and invoice_id is null and coalesce(rate, 0) > 0;
  end if;
  if n = 0 then
    raise exception 'Nothing to invoice: give the job a price or add labour and materials.' using errcode = '22023';
  end if;

  perform set_config('ims.status_change', 'on', true);
  update public.service_jobs set status = 'invoiced', invoice_id = v_id where id = p_job;
  perform set_config('ims.status_change', 'off', true);
  return v_id;
end;
$function$;
alter table public.hire_agreements add column if not exists last_invoice_id uuid references public.invoices (id) on delete set null;
alter table public.hire_agreements add column if not exists prev_invoiced_until date;
create index if not exists hire_agreements_last_invoice_idx on public.hire_agreements (last_invoice_id) where last_invoice_id is not null;
CREATE OR REPLACE FUNCTION public.invoice_hire(p_id uuid, p_until date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.hire_agreements;
  co public.companies;
  cl public.clients;
  v_id uuid;
  v_from date;
  v_to date;
  v_periods integer;
  n integer := 0;
  l record;
  v_unit text;
begin
  select * into a from public.hire_agreements where id = p_id for update;
  if a.id is null or not public.has_role(a.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Only management and finance can invoice hires.' using errcode = '42501';
  end if;
  if a.status not in ('out', 'returned') then
    raise exception 'This hire has nothing left to invoice.' using errcode = '22023';
  end if;
  v_from := coalesce(a.invoiced_until + 1, a.out_on);
  v_to := case when a.status = 'returned' then a.returned_on
               else least(coalesce(p_until, (now() at time zone 'Africa/Dar_es_Salaam')::date),
                          (now() at time zone 'Africa/Dar_es_Salaam')::date) end;
  if v_to < v_from then
    raise exception 'The time up to that day is already invoiced.' using errcode = '22023';
  end if;
  v_periods := public.hire_periods(v_from, v_to, a.rate_period);
  v_unit := a.rate_period;
  select * into co from public.companies where id = a.company_id;
  select * into cl from public.clients where id = a.client_id;

  insert into public.invoices (company_id, client_id, currency, exchange_rate, payment_terms, vat_rate, terms, notes, created_by)
  values (a.company_id, a.client_id, a.currency, 1, cl.payment_terms, public.client_vat_rate(a.client_id), co.invoice_terms,
          a.number || ' · hire ' || to_char(v_from, 'DD Mon YYYY') || ' to ' || to_char(v_to, 'DD Mon YYYY') || coalesce(' · ' || a.site, ''),
          auth.uid())
  returning id into v_id;

  for l in select * from public.hire_lines where agreement_id = p_id and rate > 0 order by created_at loop
    n := n + 1;
    insert into public.invoice_lines (company_id, invoice_id, line_no, product_id, description, quantity, unit, unit_price, is_service)
    values (a.company_id, v_id, n, l.product_id,
            l.description || ' × ' || trim_scale(l.quantity) || ' (' || to_char(v_from, 'DD Mon') || ' to ' || to_char(v_to, 'DD Mon YYYY') || ')',
            l.quantity * v_periods, v_unit, l.rate, true);
  end loop;
  if n = 0 then
    raise exception 'Nothing to invoice: give the items a hire rate.' using errcode = '22023';
  end if;

  perform set_config('ims.status_change', 'on', true);
  update public.hire_agreements
     set prev_invoiced_until = invoiced_until, last_invoice_id = v_id, invoiced_until = v_to,
         status = case when status = 'returned' then 'invoiced' else status end
   where id = p_id;
  perform set_config('ims.status_change', 'off', true);
  return v_id;
end;
$function$;

-- A cancelled invoice gives back what it billed: the job, the milestones, the hours and the hire can be
-- invoiced again. Before, they stayed marked as invoiced for ever.
CREATE OR REPLACE FUNCTION public.prepare_timesheet()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r public.team_rates;
begin
  if tg_op = 'UPDATE' and old.invoice_id is not null
     and current_setting('ims.status_change', true) is distinct from 'on' then
    raise exception 'These hours are already invoiced and cannot be changed.' using errcode = '22023';
  end if;
  if tg_op = 'INSERT' then
    if not public.is_active_member(new.company_id, new.user_id) then
      raise exception 'Hours can only be recorded for active team members.' using errcode = '22023';
    end if;
    select * into r from public.team_rates where company_id = new.company_id and user_id = new.user_id;
    new.rate := coalesce(new.rate,
                         (select p.default_rate from public.projects p where p.id = new.project_id and p.default_rate is not null),
                         (select case when c.base_currency = t.ccy then r.bill_rate
                                      else public.from_base(r.bill_rate, (select x.rate from public.exchange_rates x
                                             where x.company_id = c.id and x.currency = t.ccy)) end
                            from public.companies c,
                                 lateral (select coalesce((select j.currency from public.service_jobs j where j.id = new.job_id),
                                                          (select p.currency from public.projects p where p.id = new.project_id),
                                                          c.base_currency) as ccy) t
                           where c.id = new.company_id));
    new.cost_rate := coalesce(new.cost_rate, r.cost_rate);
    new.invoice_id := null;
  end if;
  if new.client_id is null then
    new.client_id := coalesce((select j.client_id from public.service_jobs j where j.id = new.job_id),
                              (select p.client_id from public.projects p where p.id = new.project_id));
  end if;
  if new.work_date > (now() at time zone 'Africa/Dar_es_Salaam')::date + 7 then
    raise exception 'Hours cannot be recorded more than a week ahead.' using errcode = '22023';
  end if;
  return new;
end;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_invoice(p_id uuid, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  inv public.invoices;
begin
  select * into inv from public.invoices where id = p_id for update;
  if inv.id is null or not public.has_role(inv.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Invoice not found.' using errcode = '42501';
  end if;
  if inv.status = 'cancelled' then return; end if;
  if inv.status <> 'draft' then
    if not public.is_manager(inv.company_id) then
      raise exception 'Only management can cancel an issued invoice.' using errcode = '42501';
    end if;
    if inv.amount_paid > 0 then
      raise exception 'This invoice has payments. Void the payments first.' using errcode = '22023';
    end if;
    if coalesce(btrim(p_reason), '') = '' then
      raise exception 'Give a reason for cancelling an issued invoice.' using errcode = '22023';
    end if;
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.invoices set status = 'cancelled', cancelled_reason = nullif(btrim(p_reason), '') where id = p_id;
  update public.timesheets set invoice_id = null where invoice_id = p_id;
  update public.project_milestones set invoice_id = null, status = 'done' where invoice_id = p_id and status = 'invoiced';
  update public.service_jobs set invoice_id = null, status = 'completed' where invoice_id = p_id and status = 'invoiced';
  update public.hire_agreements
     set invoiced_until = prev_invoiced_until, last_invoice_id = null, prev_invoiced_until = null,
         status = case when status = 'invoiced' then 'returned' else status end
   where last_invoice_id = p_id;
  perform set_config('ims.status_change', 'off', true);
end;
$function$;

-- A month of hire is a calendar month: 1 to 31 January was charged as two months of 30 days.
create or replace function public.hire_periods(p_from date, p_to date, p_period text)
returns integer language sql immutable set search_path = '' as $$
  select case
    when p_to < p_from then 0
    when p_period = 'month' then
      (select min(n)::integer from generate_series(1, greatest(ceil((p_to - p_from + 1) / 28.0)::integer, 1)) n
        where greatest((p_from + make_interval(months => n))::date - 1, ((p_from - 1) + make_interval(months => n))::date) >= p_to)
    else greatest(ceil((p_to - p_from + 1)::numeric / case p_period when 'week' then 7 else 1 end)::integer, 0)
  end
$$;

-- Quotations: a second tap cannot make two revisions, and a revision of an expired quotation is valid again.
CREATE OR REPLACE FUNCTION public.revise_quotation(p_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  q public.quotations;
  v_id uuid;
  v_rev int;
begin
  select * into q from public.quotations where id = p_id for update;
  if q.id is null or not public.has_role(q.company_id, array['management', 'sales']::public.app_role[]) then
    raise exception 'Quotation not found.' using errcode = '42501';
  end if;
  if q.status not in ('pending_approval', 'approved', 'sent', 'rejected') then
    raise exception 'This quotation cannot be revised.' using errcode = '22023';
  end if;
  select max(revision) + 1 into v_rev from public.quotations where company_id = q.company_id and number = q.number;

  insert into public.quotations (company_id, number, revision, rfq_id, client_id, contact_name, client_ref, currency,
         exchange_rate, valid_until, delivery_time, payment_terms, incoterms, vat_rate, notes, terms, created_by)
  values (q.company_id, q.number, v_rev, q.rfq_id, q.client_id, q.contact_name, q.client_ref, q.currency,
         q.exchange_rate, case when q.valid_until >= (now() at time zone 'Africa/Dar_es_Salaam')::date then q.valid_until
              else (now() at time zone 'Africa/Dar_es_Salaam')::date
                   + (select c.quote_validity_days from public.companies c where c.id = q.company_id) end, q.delivery_time,
         q.payment_terms, q.incoterms, q.vat_rate, q.notes, q.terms, auth.uid())
  returning id into v_id;

  insert into public.quotation_lines (company_id, quotation_id, line_no, product_id, description, quantity, unit,
                                      unit_price, discount_pct)
  select company_id, v_id, line_no, product_id, description, quantity, unit, unit_price, discount_pct
    from public.quotation_lines where quotation_id = p_id;

  perform set_config('ims.status_change', 'on', true);
  update public.quotations set status = 'superseded' where id = p_id;
  perform set_config('ims.status_change', 'off', true);
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.submit_quotation(p_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  q public.quotations;
  c public.companies;
  v_rev numeric := 0;
  v_cost numeric := 0;
  v_missing int := 0;
  v_lines int := 0;
  v_margin numeric;
  v_reasons text[] := '{}';
  v_status text;
begin
  select * into q from public.quotations where id = p_id for update;
  if q.id is null or not public.has_role(q.company_id, array['management', 'sales']::public.app_role[]) then
    raise exception 'Quotation not found.' using errcode = '42501';
  end if;
  if q.status <> 'draft' then
    raise exception 'Only a draft can be submitted.' using errcode = '22023';
  end if;
  if coalesce(current_setting('ims.demo_seed', true), '') <> 'on'
     and q.valid_until < (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The valid-until date has passed. Choose a later date first.' using errcode = '22023';
  end if;
  select * into c from public.companies where id = q.company_id;

  select count(*),
         count(*) filter (where pc.last_cost is null),
         coalesce(sum(l.line_total * q.exchange_rate) filter (where pc.last_cost is not null), 0),
         coalesce(sum(l.quantity * pc.last_cost) filter (where pc.last_cost is not null), 0)
    into v_lines, v_missing, v_rev, v_cost
    from public.quotation_lines l
    left join public.product_costs pc on pc.product_id = l.product_id
   where l.quotation_id = p_id;

  if v_lines = 0 then
    raise exception 'Add at least one line before submitting.' using errcode = '22023';
  end if;
  if q.total <= 0 then
    raise exception 'The quotation total is zero. Check the prices.' using errcode = '22023';
  end if;

  v_margin := case when v_rev > 0 then round((v_rev - v_cost) / v_rev * 100, 2) end;

  insert into public.quotation_margins (quotation_id, company_id, revenue_base, cost_base, margin_pct, lines_without_cost, calculated_at)
  values (p_id, q.company_id, v_rev, v_cost, v_margin, v_missing, now())
  on conflict (quotation_id) do update set revenue_base = excluded.revenue_base, cost_base = excluded.cost_base,
    margin_pct = excluded.margin_pct, lines_without_cost = excluded.lines_without_cost, calculated_at = now();

  if v_margin is not null and v_margin < c.quote_min_margin_pct then
    v_reasons := v_reasons || format('margin below %s%%', trim(to_char(c.quote_min_margin_pct, 'FM990.##')));
  end if;
  if v_missing > 0 then
    v_reasons := v_reasons || format('%s line(s) without a known cost', v_missing);
  end if;
  if q.total * q.exchange_rate > c.quote_approval_above then
    v_reasons := v_reasons || 'value above the approval limit'::text;
  end if;

  perform set_config('ims.status_change', 'on', true);
  if cardinality(v_reasons) = 0 or public.is_manager(q.company_id) then
    v_status := 'approved';
    update public.quotations
       set status = 'approved', submitted_at = now(), submitted_by = auth.uid(),
           approved_at = now(), approved_by = case when cardinality(v_reasons) > 0 then auth.uid() end,
           approval_reason = nullif(array_to_string(v_reasons, '; '), ''), review_note = null
     where id = p_id;
  else
    v_status := 'pending_approval';
    update public.quotations
       set status = 'pending_approval', submitted_at = now(), submitted_by = auth.uid(),
           approval_reason = array_to_string(v_reasons, '; '), review_note = null
     where id = p_id;
  end if;
  perform set_config('ims.status_change', 'off', true);
  return v_status;
end;
$function$;
CREATE OR REPLACE FUNCTION public.demo_quote(p_company uuid, p_client uuid, p_rfq uuid, p_lines jsonb, p_issue date, p_valid_days integer, p_stage text, p_delivery text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_q uuid;
  r record;
  v_at timestamptz := (p_issue + time '09:30') at time zone 'Africa/Dar_es_Salaam';
begin
  v_q := public.create_quotation(p_company, p_client, p_rfq);
  if p_rfq is null then
    for r in select e.value as l from jsonb_array_elements(p_lines) with ordinality e order by e.ordinality loop
      insert into public.quotation_lines (company_id, quotation_id, product_id, description, quantity, unit, unit_price)
      select p_company, v_q, p.id, p.name, (r.l ->> 'q')::numeric, p.unit,
             coalesce((r.l ->> 'price')::numeric, p.selling_price)
        from public.products p where p.id = (r.l ->> 'p')::uuid and p.company_id = p_company;
    end loop;
  end if;
  update public.quotations
     set issue_date = p_issue, valid_until = p_issue + p_valid_days, delivery_time = p_delivery, created_at = v_at
   where id = v_q;
  if p_stage = 'draft' then
    return v_q;
  end if;

  perform set_config('ims.demo_seed', 'on', true);  -- examples are dated in the past
  perform public.submit_quotation(v_q);  -- the demo user is management: approved straight away
  perform set_config('ims.demo_seed', '', true);
  if p_stage = 'pending' then
    -- Shown as submitted by a (former) sales person, so the demo user can approve it.
    perform set_config('ims.status_change', 'on', true);
    update public.quotations
       set status = 'pending_approval', submitted_by = null, approved_at = null, approved_by = null,
           submitted_at = v_at + interval '1 hour'
     where id = v_q;
    perform set_config('ims.status_change', 'off', true);
    return v_q;
  end if;

  perform public.mark_quotation_sent(v_q);
  if p_stage = 'accepted' then
    perform public.record_quotation_outcome(v_q, true, 'Client purchase order received');
  elsif p_stage = 'rejected' then
    perform public.record_quotation_outcome(v_q, false, 'Client chose another supplier on price');
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.quotations
     set submitted_at = v_at + interval '1 hour', approved_at = v_at + interval '1 hour',
         sent_at = v_at + interval '2 hours',
         decided_at = case when decided_at is not null then least(v_at + interval '3 days', now()) end
   where id = v_q;
  perform set_config('ims.status_change', 'off', true);
  return v_q;
end;
$function$;

-- Money: no dates in the future, the same supplier payment is refused twice, and a credit note can only be
-- made and cancelled as a credit note.
CREATE OR REPLACE FUNCTION public.record_payment(p_invoice uuid, p_received_on date, p_amount numeric, p_method text, p_reference text, p_exchange_rate numeric, p_notes text, p_provider text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  inv public.invoices;
  v_id uuid;
  v_open numeric;
  v_method text := coalesce(nullif(p_method, ''), 'bank_transfer');
begin
  select * into inv from public.invoices where id = p_invoice for update;
  if inv.id is null or not public.has_role(inv.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Invoice not found.' using errcode = '42501';
  end if;
  if inv.status not in ('issued', 'partly_paid') then
    raise exception 'Payments can only be recorded on an issued, unpaid invoice.' using errcode = '22023';
  end if;
  if v_method = 'credit_note' then
    raise exception 'Use the credit note button to reduce what the client owes.' using errcode = '22023';
  end if;
  if p_received_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The payment date cannot be in the future.' using errcode = '22023';
  end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'Enter the amount received.' using errcode = '22023'; end if;
  v_open := inv.total - inv.amount_paid;
  if round(p_amount, 2) > v_open then
    raise exception 'Only % % is still owed on this invoice.', inv.currency, to_char(v_open, 'FM999,999,999,990.00')
      using errcode = '22023';
  end if;
  -- The same transfer typed twice (a double tap, or two people): refused, with a clear message.
  if public.payment_ref_key(p_reference) is not null and exists (
       select 1 from public.payments
        where invoice_id = p_invoice and voided_at is null and method <> 'credit_note'
          and public.payment_ref_key(reference) = public.payment_ref_key(p_reference)) then
    raise exception 'This payment reference is already recorded on this invoice.' using errcode = '22023';
  end if;

  begin
    insert into public.payments (company_id, invoice_id, client_id, received_on, amount, currency, exchange_rate, method,
                                 provider, reference, notes)
    values (inv.company_id, p_invoice, inv.client_id,
            coalesce(p_received_on, (now() at time zone 'Africa/Dar_es_Salaam')::date), round(p_amount, 2), inv.currency,
            coalesce(nullif(p_exchange_rate, 0), inv.exchange_rate), v_method,
            case when v_method = 'mobile_money' then nullif(p_provider, '') end,
            nullif(btrim(p_reference), ''), nullif(btrim(p_notes), ''))
    returning id into v_id;
  exception when unique_violation then
    raise exception 'This payment reference is already recorded on this invoice.' using errcode = '22023';
  end;

  perform set_config('ims.status_change', 'on', true);
  update public.invoices
     set amount_paid = amount_paid + round(p_amount, 2),
         status = case when amount_paid + round(p_amount, 2) >= total then 'paid' else 'partly_paid' end
   where id = p_invoice;
  perform set_config('ims.status_change', 'off', true);
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.void_payment(p_id uuid, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  pm public.payments;
begin
  select * into pm from public.payments where id = p_id for update;
  if pm.id is null or not public.is_manager(pm.company_id) then
    raise exception 'Only management can void a payment.' using errcode = '42501';
  end if;
  if pm.voided_at is not null then return; end if;
  if pm.method = 'credit_note' then
    raise exception 'This is a credit note. Cancel the credit note instead.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Give a reason for voiding the payment.' using errcode = '22023'; end if;
  update public.payments set voided_at = now(), voided_by = auth.uid(), void_reason = btrim(p_reason) where id = p_id;
  perform set_config('ims.status_change', 'on', true);
  update public.invoices
     set amount_paid = amount_paid - pm.amount,
         status = case when amount_paid - pm.amount <= 0 then 'issued' else 'partly_paid' end
   where id = pm.invoice_id;
  perform set_config('ims.status_change', 'off', true);
end;
$function$;
CREATE OR REPLACE FUNCTION public.pay_supplier_bill(p_bill uuid, p_paid_on date, p_amount numeric, p_method text, p_reference text, p_exchange_rate numeric, p_notes text, p_provider text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  b public.supplier_bills;
  v_id uuid;
  v_open numeric;
  v_method text := coalesce(nullif(p_method, ''), 'bank_transfer');
begin
  select * into b from public.supplier_bills where id = p_bill for update;
  if b.id is null or not public.has_role(b.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Bill not found.' using errcode = '42501';
  end if;
  if b.status not in ('open', 'partly_paid') then raise exception 'This bill is not open for payment.' using errcode = '22023'; end if;
  if p_paid_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The payment date cannot be in the future.' using errcode = '22023';
  end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'Enter the amount paid.' using errcode = '22023'; end if;
  v_open := b.total - b.amount_paid;
  if round(p_amount, 2) > v_open then
    raise exception 'Only % % is still owed on this bill.', b.currency, to_char(v_open, 'FM999,999,999,990.00') using errcode = '22023';
  end if;

  if public.payment_ref_key(p_reference) is not null and exists (
       select 1 from public.supplier_payments
        where bill_id = p_bill and voided_at is null
          and public.payment_ref_key(reference) = public.payment_ref_key(p_reference)) then
    raise exception 'This payment reference is already recorded on this bill.' using errcode = '22023';
  end if;
  insert into public.supplier_payments (company_id, bill_id, supplier_id, paid_on, amount, currency, exchange_rate, method,
                                        provider, reference, notes)
  values (b.company_id, p_bill, b.supplier_id, coalesce(p_paid_on, (now() at time zone 'Africa/Dar_es_Salaam')::date),
          round(p_amount, 2), b.currency, coalesce(nullif(p_exchange_rate, 0), b.exchange_rate), v_method,
          case when v_method = 'mobile_money' then nullif(p_provider, '') end,
          nullif(btrim(p_reference), ''), nullif(btrim(p_notes), ''))
  returning id into v_id;

  perform set_config('ims.status_change', 'on', true);
  update public.supplier_bills
     set amount_paid = amount_paid + round(p_amount, 2),
         status = case when amount_paid + round(p_amount, 2) >= total then 'paid' else 'partly_paid' end
   where id = p_bill;
  perform set_config('ims.status_change', 'off', true);
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.receive_goods(p_po uuid, p_warehouse uuid, p_received_on date, p_supplier_dn text, p_notes text, p_lines jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  po public.purchase_orders;
  r jsonb;
  pl public.po_lines;
  v_grn uuid;
  v_qty numeric;
  v_count int := 0;
  v_open numeric;
begin
  select * into po from public.purchase_orders where id = p_po for update;
  if po.id is null or not public.has_role(po.company_id, array['management', 'warehouse', 'procurement']::public.app_role[]) then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if po.status not in ('approved', 'sent', 'confirmed', 'partially_received') then
    raise exception 'Goods can only be received against an approved purchase order.' using errcode = '22023';
  end if;
  if not exists (select 1 from public.warehouses where id = p_warehouse and company_id = po.company_id and active) then
    raise exception 'Choose an active store.' using errcode = '22023';
  end if;

  if p_received_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The date received cannot be in the future.' using errcode = '22023';
  end if;
  insert into public.goods_receipts (company_id, po_id, warehouse_id, received_on, supplier_delivery_note, notes)
  values (po.company_id, p_po, p_warehouse,
          coalesce(p_received_on, (now() at time zone 'Africa/Dar_es_Salaam')::date),
          nullif(btrim(p_supplier_dn), ''), nullif(btrim(p_notes), ''))
  returning id into v_grn;

  perform set_config('ims.status_change', 'on', true);
  for r in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    v_qty := coalesce((r ->> 'quantity')::numeric, 0);
    continue when v_qty = 0;
    if v_qty < 0 then raise exception 'Quantities cannot be negative.' using errcode = '22023'; end if;
    select * into pl from public.po_lines where id = (r ->> 'po_line_id')::uuid and po_id = p_po for update;
    if pl.id is null then raise exception 'A line does not belong to this purchase order.' using errcode = '22023'; end if;
    v_open := pl.quantity - pl.received_qty;
    if v_qty > v_open then
      raise exception 'Line %: receiving % but only % still to come.', pl.line_no, trim_scale(v_qty), trim_scale(v_open) using errcode = '22023';
    end if;

    insert into public.grn_lines (company_id, grn_id, po_line_id, product_id, description, quantity, unit, batch_no,
                                  expiry_date, condition, note)
    values (po.company_id, v_grn, pl.id, pl.product_id, pl.description, v_qty, pl.unit,
            coalesce(btrim(r ->> 'batch_no'), ''), nullif(r ->> 'expiry_date', '')::date,
            coalesce(nullif(r ->> 'condition', ''), 'good'), nullif(btrim(r ->> 'note'), ''));
    update public.po_lines set received_qty = received_qty + v_qty where id = pl.id;

    if pl.product_id is not null and coalesce(r ->> 'condition', 'good') = 'good' then
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, grn_id)
      values (po.company_id, pl.product_id, p_warehouse, v_qty, 'receipt', coalesce(btrim(r ->> 'batch_no'), ''),
              nullif(r ->> 'expiry_date', '')::date, v_grn);
    end if;
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'Enter at least one quantity received.' using errcode = '22023';
  end if;

  update public.purchase_orders
     set status = case when exists (select 1 from public.po_lines where po_id = p_po and received_qty < quantity)
                       then 'partially_received' else 'received' end
   where id = p_po;
  perform set_config('ims.status_change', 'off', true);
  return v_grn;
end;
$function$;
CREATE OR REPLACE FUNCTION public.issue_credit_note(p_invoice uuid, p_amount numeric, p_reason text, p_issued_on date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  inv     public.invoices;
  v_open  numeric;
  v_amt   numeric := round(coalesce(p_amount, 0), 2);
  v_year  text := to_char(coalesce(p_issued_on, public.fiscal_today()), 'YYYY');
  v_no    text;
  v_pay   uuid;
  v_id    uuid;
  v_vat   numeric;
begin
  select * into inv from public.invoices where id = p_invoice for update;
  if inv.id is null or not public.has_role(inv.company_id, public.finance_roles()) then
    raise exception 'Invoice not found.' using errcode = '42501';
  end if;
  if inv.status not in ('issued', 'partly_paid') then
    raise exception 'A credit note can only reduce what is still owed on an issued invoice.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Give the reason for the credit note.' using errcode = '22023'; end if;
  if p_issued_on > public.fiscal_today() then raise exception 'The credit note date cannot be in the future.' using errcode = '22023'; end if;
  if p_issued_on < inv.issue_date then raise exception 'The credit note cannot be dated before the invoice.' using errcode = '22023'; end if;
  if v_amt <= 0 then raise exception 'Enter the amount of the credit note.' using errcode = '22023'; end if;
  v_open := inv.total - inv.amount_paid;
  if v_amt > v_open then
    raise exception 'Only % % is still owed on this invoice. To give back money already paid, void the payment first.',
      inv.currency, to_char(v_open, 'FM999,999,999,990.00') using errcode = '22023';
  end if;
  v_vat := case when inv.total > 0 then round(v_amt * inv.vat_amount / inv.total, 2) else 0 end;
  v_no := public.next_code(inv.company_id, 'credit_notes-' || v_year, 'CN-' || v_year || '-', 4);

  insert into public.payments (company_id, invoice_id, client_id, received_on, amount, currency, exchange_rate, method,
                               reference, notes, reconciled_at, reconciled_by)
  values (inv.company_id, p_invoice, inv.client_id, coalesce(p_issued_on, public.fiscal_today()), v_amt, inv.currency,
          inv.exchange_rate, 'credit_note', v_no, left('Credit note: ' || btrim(p_reason), 300), now(), auth.uid())
  returning id into v_pay;

  perform set_config('ims.status_change', 'on', true);
  update public.invoices
     set amount_paid = amount_paid + v_amt,
         status = case when amount_paid + v_amt >= total then 'paid' else 'partly_paid' end
   where id = p_invoice;
  perform set_config('ims.status_change', 'off', true);

  insert into public.credit_notes (company_id, number, invoice_id, payment_id, issued_on, amount, vat_amount, reason)
  values (inv.company_id, v_no, p_invoice, v_pay, coalesce(p_issued_on, public.fiscal_today()), v_amt, v_vat, btrim(p_reason))
  returning id into v_id;

  if exists (select 1 from public.fiscal_settings where company_id = inv.company_id) and public.feature_on(inv.company_id, 'tra_fiscal') then
    insert into public.fiscal_receipts (company_id, invoice_id, credit_note_id, kind, mode, status, total_excl, vat_amount, total_incl)
    values (inv.company_id, p_invoice, v_id, 'credit_note', 'manual', 'pending',
            -round((v_amt - v_vat) * inv.exchange_rate, 2), -round(v_vat * inv.exchange_rate, 2), -round(v_amt * inv.exchange_rate, 2))
    on conflict do nothing;
  end if;
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.pay_payroll_run(p_run uuid, p_paid_on date, p_method text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r public.payroll_runs;
  v_on date := coalesce(p_paid_on, (now() at time zone 'Africa/Dar_es_Salaam')::date);
begin
  select * into r from public.payroll_runs where id = p_run for update;
  if r.id is null or not public.has_role(r.company_id, public.finance_roles()) then
    raise exception 'Only management or finance can do this.' using errcode = '42501';
  end if;
  if r.status <> 'approved' then
    raise exception 'Only an approved pay run can be paid.' using errcode = '22023';
  end if;
  if coalesce(p_method, 'bank_transfer') not in ('bank_transfer', 'cash', 'mobile_money', 'cheque') then
    raise exception 'Unknown payment method.' using errcode = '22023';
  end if;
  if v_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The payment date cannot be in the future.' using errcode = '22023';
  end if;
  if r.net > 0 then
    perform public.gl_post(r.company_id, public.gl_open_date(r.company_id, v_on), v_on, 'Salaries paid ' || to_char(r.period, 'FMMonth YYYY'),
      'payroll_payment', r.id, r.number, null,
      jsonb_build_array(jsonb_build_object('a', public.gl_acct(r.company_id, 'salaries_payable'), 'd', r.net),
                        jsonb_build_object('a', public.gl_money_account(r.company_id, coalesce(p_method, 'bank_transfer')), 'c', r.net)));
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.payroll_runs set status = 'paid', paid_by = auth.uid(), paid_at = now(), paid_method = coalesce(p_method, 'bank_transfer')
   where id = p_run;
  perform set_config('ims.status_change', '', true);
end;
$function$;
CREATE OR REPLACE FUNCTION public.pay_statutory(p_company uuid, p_kind text, p_amount numeric, p_paid_on date, p_method text, p_reference text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_key  text;
  v_on   date := coalesce(p_paid_on, (now() at time zone 'Africa/Dar_es_Salaam')::date);
begin
  if not public.has_role(p_company, public.finance_roles()) then
    raise exception 'Only management or finance can do this.' using errcode = '42501';
  end if;
  v_key := case p_kind when 'paye' then 'paye_payable' when 'nssf' then 'nssf_payable' when 'sdl' then 'sdl_payable'
                       when 'wcf' then 'wcf_payable' when 'deductions' then 'deductions_payable' end;
  if v_key is null then
    raise exception 'Choose PAYE, NSSF, SDL, WCF or other deductions.' using errcode = '22023';
  end if;
  if coalesce(p_amount, 0) <= 0 then
    raise exception 'Enter the amount paid.' using errcode = '22023';
  end if;
  if v_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The payment date cannot be in the future.' using errcode = '22023';
  end if;
  return public.gl_post(p_company, v_on, v_on, upper(p_kind) || ' paid' || coalesce(' (' || nullif(btrim(p_reference), '') || ')', ''),
    'payroll_payment', null, left(nullif(btrim(coalesce(p_reference, '')), ''), 60), null,
    jsonb_build_array(jsonb_build_object('a', public.gl_acct(p_company, v_key), 'd', p_amount),
                      jsonb_build_object('a', public.gl_money_account(p_company, coalesce(p_method, 'bank_transfer')), 'c', p_amount)));
end;
$function$;
CREATE OR REPLACE FUNCTION public.dispose_fixed_asset(p_asset uuid, p_on date, p_amount numeric, p_method text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a      public.fixed_assets;
  v_book numeric;
  v_amt  numeric := coalesce(p_amount, 0);
  v_ln   jsonb;
begin
  select * into a from public.fixed_assets where id = p_asset for update;
  if a.id is null or not public.has_role(a.company_id, public.finance_roles()) then
    raise exception 'Only management or finance can do this.' using errcode = '42501';
  end if;
  if a.status <> 'active' then
    raise exception 'This asset is already disposed of.' using errcode = '22023';
  end if;
  if v_amt < 0 then
    raise exception 'The amount cannot be negative.' using errcode = '22023';
  end if;
  if p_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The date cannot be in the future.' using errcode = '22023';
  end if;
  if p_on < a.bought_on then
    raise exception 'The date cannot be before the asset was bought.' using errcode = '22023';
  end if;
  v_book := a.cost - a.accumulated_dep;
  v_ln := jsonb_build_array(
    jsonb_build_object('a', public.gl_acct(a.company_id, 'accum_depreciation'), 'd', a.accumulated_dep),
    jsonb_build_object('a', public.gl_acct(a.company_id, 'fixed_assets'), 'c', a.cost, 't', a.name),
    jsonb_build_object('a', public.gl_money_account(a.company_id, coalesce(p_method, 'bank')), 'd', v_amt),
    jsonb_build_object('a', public.gl_acct(a.company_id, 'disposal_gain_loss'),
                       'd', greatest(v_book - v_amt, 0), 'c', greatest(v_amt - v_book, 0), 't', 'Gain or loss on ' || a.number));
  perform public.gl_post(a.company_id, public.gl_open_date(a.company_id, coalesce(p_on, (now() at time zone 'Africa/Dar_es_Salaam')::date)),
    p_on, 'Asset disposed: ' || a.number || ' ' || a.name, 'asset_disposal', a.id, a.number, null, v_ln);
  perform set_config('ims.status_change', 'on', true);
  update public.fixed_assets set status = 'disposed', disposed_on = coalesce(p_on, (now() at time zone 'Africa/Dar_es_Salaam')::date),
         disposal_amount = v_amt where id = p_asset;
  perform set_config('ims.status_change', '', true);
end;
$function$;

-- Two people issuing invoices to one client at the same moment: the credit limit counts both.
CREATE OR REPLACE FUNCTION public.issue_invoice(p_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  inv public.invoices;
  cl public.clients;
  co public.companies;
  v_owed numeric;
  v_this numeric;
  v_override uuid;
  v_year text := to_char(now() at time zone 'Africa/Dar_es_Salaam', 'YYYY');
  v_number text;
  v_issue date;
begin
  select * into inv from public.invoices where id = p_id for update;
  if inv.id is null or not public.has_role(inv.company_id, array['management', 'finance']::public.app_role[]) then
    raise exception 'Invoice not found.' using errcode = '42501';
  end if;
  if inv.status <> 'draft' then raise exception 'This invoice has already been issued.' using errcode = '22023'; end if;
  if not exists (select 1 from public.invoice_lines where invoice_id = p_id) then
    raise exception 'Add at least one item before issuing.' using errcode = '22023';
  end if;
  if inv.total <= 0 then raise exception 'The invoice total must be more than zero.' using errcode = '22023'; end if;

  select * into cl from public.clients where id = inv.client_id for no key update;
  select * into co from public.companies where id = inv.company_id;

  -- Credit limit (0 = no limit set). Amounts in base currency.
  if cl.credit_limit > 0 then
    select coalesce(sum(round((total - amount_paid) * exchange_rate, 2)), 0) into v_owed
      from public.invoices where client_id = inv.client_id and status in ('issued', 'partly_paid');
    v_this := round(inv.total * inv.exchange_rate, 2);
    if v_owed + v_this > cl.credit_limit then
      if not public.is_manager(inv.company_id) then
        raise exception 'Credit limit exceeded: % already owes % and this invoice adds %, above the limit of %. A manager must issue it.',
          cl.name, to_char(v_owed, 'FM999,999,999,990'), to_char(v_this, 'FM999,999,999,990'),
          to_char(cl.credit_limit, 'FM999,999,999,990') using errcode = '22023';
      end if;
      v_override := auth.uid();
    end if;
  end if;

  v_issue := coalesce(inv.issue_date, (now() at time zone 'Africa/Dar_es_Salaam')::date);
  v_number := public.next_code(inv.company_id, 'invoices-' || v_year, 'INV-' || v_year || '-', 4);

  perform set_config('ims.status_change', 'on', true);
  update public.invoices
     set status = 'issued', number = v_number, issue_date = v_issue,
         due_date = coalesce(due_date, v_issue + co.invoice_due_days),
         issued_at = now(), issued_by = auth.uid(), credit_override_by = v_override
   where id = p_id;
  perform set_config('ims.status_change', 'off', true);

  insert into public.invoice_costs (invoice_line_id, company_id, invoice_id, unit_cost)
  select l.id, inv.company_id, p_id, pc.last_cost
    from public.invoice_lines l
    left join public.product_costs pc on pc.product_id = l.product_id
   where l.invoice_id = p_id
  on conflict (invoice_line_id) do update set unit_cost = excluded.unit_cost;
  return v_number;
end;
$function$;

-- Dates and supplier invoice numbers that cannot be right are refused when they are typed.
-- Records already saved are left as they are.
create or replace function public.check_document_dates()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_today date := (now() at time zone 'Africa/Dar_es_Salaam')::date;
  n jsonb := to_jsonb(new);
  o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  v_start text := tg_argv[0];
  v_end text := tg_argv[1];
  v_other text;
begin
  if (select c.is_demo from public.companies c where c.id = (n ->> 'company_id')::uuid) then
    return new;  -- example companies are filled with dates around today
  end if;
  if v_end <> '' and (n ->> v_start, n ->> v_end) is distinct from (o ->> v_start, o ->> v_end)
     and (n ->> v_end)::date < (n ->> v_start)::date then
    raise exception '%', tg_argv[2] using errcode = '22023';
  end if;
  if tg_table_name = 'expenses' and n ->> v_start is distinct from o ->> v_start and (n ->> v_start)::date > v_today then
    raise exception 'The expense date cannot be in the future.' using errcode = '22023';
  end if;
  if tg_table_name = 'supplier_bills' and n ->> v_start is distinct from o ->> v_start and (n ->> v_start)::date > v_today then
    raise exception 'The bill date cannot be in the future.' using errcode = '22023';
  end if;
  if tg_table_name = 'supplier_bills' and nullif(btrim(n ->> 'supplier_invoice_no'), '') is not null
     and (n ->> 'supplier_invoice_no', n ->> 'supplier_id') is distinct from (o ->> 'supplier_invoice_no', o ->> 'supplier_id') then
    perform pg_advisory_xact_lock(hashtextextended('bill:' || (n ->> 'supplier_id'), 0));
    select b.number into v_other from public.supplier_bills b
     where b.company_id = (n ->> 'company_id')::uuid and b.supplier_id = (n ->> 'supplier_id')::uuid and b.status <> 'cancelled'
       and b.id <> (n ->> 'id')::uuid and lower(btrim(b.supplier_invoice_no)) = lower(btrim(n ->> 'supplier_invoice_no')) limit 1;
    if v_other is not null then
      raise exception 'This supplier invoice number is already entered (bill %).', v_other using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;
revoke all on function public.check_document_dates() from public, anon, authenticated;
drop trigger if exists z_quotations_dates on public.quotations;
create trigger z_quotations_dates before insert or update on public.quotations
  for each row execute function public.check_document_dates('issue_date', 'valid_until', 'The valid-until date cannot be before the quotation date.');
drop trigger if exists z_invoices_dates on public.invoices;
create trigger z_invoices_dates before insert or update on public.invoices
  for each row execute function public.check_document_dates('issue_date', 'due_date', 'The due date cannot be before the invoice date.');
drop trigger if exists z_purchase_orders_dates on public.purchase_orders;
create trigger z_purchase_orders_dates before insert or update on public.purchase_orders
  for each row execute function public.check_document_dates('order_date', 'expected_date', 'The expected date cannot be before the order date.');
drop trigger if exists z_supplier_bills_dates on public.supplier_bills;
create trigger z_supplier_bills_dates before insert or update on public.supplier_bills
  for each row execute function public.check_document_dates('bill_date', 'due_date', 'The due date cannot be before the bill date.');
drop trigger if exists z_expenses_dates on public.expenses;
create trigger z_expenses_dates before insert or update on public.expenses
  for each row execute function public.check_document_dates('spent_on', '', '');

-- The base currency is the currency of every amount already saved, so it stays once there are documents.
create or replace function public.guard_base_currency()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.second_currency = new.base_currency then
    new.second_currency := null;
  end if;
  if new.base_currency is distinct from old.base_currency
     and (exists (select 1 from public.quotations where company_id = new.id)
          or exists (select 1 from public.invoices where company_id = new.id)
          or exists (select 1 from public.purchase_orders where company_id = new.id)
          or exists (select 1 from public.supplier_bills where company_id = new.id)
          or exists (select 1 from public.expenses where company_id = new.id)) then
    raise exception 'The main currency cannot be changed once there are documents: every saved amount is in %.', old.base_currency
      using errcode = '22023';
  end if;
  return new;
end;
$$;
revoke all on function public.guard_base_currency() from public, anon, authenticated;
drop trigger if exists companies_base_currency on public.companies;
create trigger companies_base_currency before update of base_currency, second_currency on public.companies
  for each row execute function public.guard_base_currency();

-- Stock: one movement out of a store at a time, and expired goods never go to a client.
CREATE OR REPLACE FUNCTION public.dispatch_delivery(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d public.deliveries;
  l record;
  b record;
  v_need numeric;
  v_take numeric;
  v_have numeric;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not public.has_role(d.company_id, array['management', 'warehouse']::public.app_role[]) then
    raise exception 'Only management and warehouse can dispatch.' using errcode = '42501';
  end if;
  if d.status <> 'draft' then raise exception 'This delivery note has already been dispatched.' using errcode = '22023'; end if;
  if not exists (select 1 from public.delivery_lines where delivery_id = p_id) then
    raise exception 'Add at least one item before dispatching.' using errcode = '22023';
  end if;

  perform 1 from public.warehouses where id = d.warehouse_id for no key update;  -- one at a time per store
  -- Only goods leave the store (a service added by hand is ignored here).
  for l in select dl.*, p.name as product_name from public.delivery_lines dl
           join public.products p on p.id = dl.product_id
           where dl.delivery_id = p_id and p.item_type = 'goods' order by dl.line_no loop
    select coalesce(sum(quantity), 0) into v_have from public.stock_movements
     where product_id = l.product_id and warehouse_id = d.warehouse_id;
    if v_have < l.quantity then
      raise exception 'Not enough stock of % in this store: need %, have %.', l.product_name, trim_scale(l.quantity), trim_scale(v_have)
        using errcode = '22023';
    end if;
    select coalesce(sum(x.q), 0) into v_have
      from (select sum(quantity) as q from public.stock_movements
             where product_id = l.product_id and warehouse_id = d.warehouse_id
               and (expiry_date is null or expiry_date >= (now() at time zone 'Africa/Dar_es_Salaam')::date)
             group by batch_no, expiry_date having sum(quantity) > 0) x;
    if v_have < l.quantity then
      raise exception 'Not enough % that is still in date: need %, have %. The rest has expired; take it out of stock.',
        l.product_name, trim_scale(l.quantity), trim_scale(v_have) using errcode = '22023';
    end if;
    v_need := l.quantity;
    for b in select batch_no, expiry_date, sum(quantity) as qty from public.stock_movements
              where product_id = l.product_id and warehouse_id = d.warehouse_id
                and (expiry_date is null or expiry_date >= (now() at time zone 'Africa/Dar_es_Salaam')::date)
              group by batch_no, expiry_date having sum(quantity) > 0
              order by expiry_date nulls last, batch_no loop
      exit when v_need <= 0;
      v_take := least(v_need, b.qty);
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, delivery_id)
      values (d.company_id, l.product_id, d.warehouse_id, -v_take, 'dispatch', b.batch_no, b.expiry_date, p_id);
      v_need := v_need - v_take;
    end loop;
  end loop;

  perform set_config('ims.status_change', 'on', true);
  update public.deliveries set status = 'dispatched', dispatched_at = now() where id = p_id;
  perform set_config('ims.status_change', 'off', true);
end;
$function$;
CREATE OR REPLACE FUNCTION public.complete_service_job(p_job uuid, p_findings text, p_signed_by text, p_signature_path text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  j public.service_jobs;
  l record;
  b record;
  v_wh uuid;
  v_need numeric;
  v_take numeric;
  v_have numeric;
  v_today date := (now() at time zone 'Africa/Dar_es_Salaam')::date;
begin
  select * into j from public.service_jobs where id = p_job for update;
  if j.id is null or not public.can_work_job(p_job) then
    raise exception 'Job not found.' using errcode = '42501';
  end if;
  if j.status not in ('scheduled', 'in_progress', 'on_hold') then
    raise exception 'This job is already closed.' using errcode = '22023';
  end if;
  if p_signature_path is not null and p_signature_path !~ ('^' || j.company_id::text || '/jobs/[A-Za-z0-9._/-]+$') then
    raise exception 'Invalid signature file.' using errcode = '22023';
  end if;
  v_wh := coalesce(j.warehouse_id,
                   (select id from public.warehouses where company_id = j.company_id and active order by (code = 'MAIN') desc, created_at limit 1));

  perform 1 from public.warehouses where id = v_wh for no key update;  -- one at a time per store
  for l in select sl.*, p.name as product_name from public.service_job_lines sl
             join public.products p on p.id = sl.product_id
            where sl.job_id = p_job and sl.kind = 'material' and sl.posted_at is null and p.item_type = 'goods'
            order by sl.created_at loop
    if v_wh is null then
      raise exception 'Add a store first: materials have to come from a store.' using errcode = '22023';
    end if;
    select coalesce(sum(quantity), 0) into v_have from public.stock_movements where product_id = l.product_id and warehouse_id = v_wh;
    if v_have < l.quantity then
      raise exception 'Not enough stock of % in the store: need %, have %.', l.product_name, trim_scale(l.quantity), trim_scale(v_have)
        using errcode = '22023';
    end if;
    select coalesce(sum(x.q), 0) into v_have
      from (select sum(quantity) as q from public.stock_movements
             where product_id = l.product_id and warehouse_id = v_wh
               and (expiry_date is null or expiry_date >= (now() at time zone 'Africa/Dar_es_Salaam')::date)
             group by batch_no, expiry_date having sum(quantity) > 0) x;
    if v_have < l.quantity then
      raise exception 'Not enough % that is still in date: need %, have %. The rest has expired; take it out of stock.',
        l.product_name, trim_scale(l.quantity), trim_scale(v_have) using errcode = '22023';
    end if;
    v_need := l.quantity;
    for b in select batch_no, expiry_date, sum(quantity) as qty from public.stock_movements
              where product_id = l.product_id and warehouse_id = v_wh
                and (expiry_date is null or expiry_date >= (now() at time zone 'Africa/Dar_es_Salaam')::date)
              group by batch_no, expiry_date having sum(quantity) > 0
              order by expiry_date nulls last, batch_no loop
      exit when v_need <= 0;
      v_take := least(v_need, b.qty);
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, job_id, note)
      values (j.company_id, l.product_id, v_wh, -v_take, 'job', b.batch_no, b.expiry_date, p_job, j.number);
      v_need := v_need - v_take;
    end loop;
    update public.service_job_lines set posted_at = now() where id = l.id;
  end loop;

  perform set_config('ims.status_change', 'on', true);
  update public.service_jobs
     set status = 'completed', completed_at = now(), started_at = coalesce(started_at, now()), warehouse_id = coalesce(warehouse_id, v_wh),
         findings = coalesce(nullif(btrim(coalesce(p_findings, '')), ''), findings),
         signed_by_name = left(nullif(btrim(coalesce(p_signed_by, '')), ''), 120),
         signature_path = coalesce(p_signature_path, signature_path)
   where id = p_job;
  perform set_config('ims.status_change', 'off', true);

  if j.equipment_id is not null then
    update public.client_equipment
       set last_service_on = v_today,
           next_service_on = case when service_every_months is not null
                                  then (v_today + make_interval(months => service_every_months))::date else next_service_on end
     where id = j.equipment_id;
  end if;

  perform public.notify_roles(j.company_id, array['management', 'finance']::public.app_role[], auth.uid(), 'service', 'info',
    'Job completed: ' || j.number || ' · ' || j.title, 'Ready to invoice.', '/jobs/' || p_job, 'job-' || p_job::text || '-done');
end;
$function$;
CREATE OR REPLACE FUNCTION public.stock_transfer_send(p_id uuid, p_user uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  t public.stock_transfers;
  l record;
  b record;
  v_need numeric;
  v_take numeric;
  v_have numeric;
begin
  select * into t from public.stock_transfers where id = p_id for update;
  if t.id is null then raise exception 'Transfer not found.' using errcode = '22023'; end if;
  if t.status <> 'draft' then raise exception 'This transfer has already been sent.' using errcode = '22023'; end if;
  if not exists (select 1 from public.stock_transfer_lines where transfer_id = p_id) then
    raise exception 'Add at least one item before sending.' using errcode = '22023';
  end if;
  perform 1 from public.warehouses where id = t.from_warehouse_id for no key update;  -- one at a time per store
  for l in select tl.*, p.name as product_name, p.unit from public.stock_transfer_lines tl
             join public.products p on p.id = tl.product_id
            where tl.transfer_id = p_id order by p.name loop
    select coalesce(sum(quantity), 0) into v_have from public.stock_movements
     where product_id = l.product_id and warehouse_id = t.from_warehouse_id;
    if v_have < l.quantity then
      raise exception 'Not enough % in the sending store: need %, have %.', l.product_name, trim_scale(l.quantity), trim_scale(v_have)
        using errcode = '22023';
    end if;
    v_need := l.quantity;
    for b in select batch_no, expiry_date, sum(quantity) as qty from public.stock_movements
              where product_id = l.product_id and warehouse_id = t.from_warehouse_id
              group by batch_no, expiry_date having sum(quantity) > 0
              order by expiry_date nulls last, batch_no loop
      exit when v_need <= 0;
      v_take := least(v_need, b.qty);
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, transfer_id, note)
      values (t.company_id, l.product_id, t.from_warehouse_id, -v_take, 'transfer', b.batch_no, b.expiry_date, p_id, 'Sent: ' || t.number);
      v_need := v_need - v_take;
    end loop;
  end loop;
  perform set_config('ims.status_change', 'on', true);
  update public.stock_transfers set status = 'in_transit', sent_at = now(), sent_by = p_user where id = p_id;
  perform set_config('ims.status_change', 'off', true);
  perform public.notify_roles(t.company_id, array['warehouse']::public.app_role[], p_user, 'transfer', 'info',
    'Stock on the way: ' || (select name from public.warehouses where id = t.to_warehouse_id),
    t.number || ' from ' || (select name from public.warehouses where id = t.from_warehouse_id) || ' · receive it when it arrives',
    '/transfers/' || p_id, 'trf-sent-' || p_id);
end;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_delivery(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  d public.deliveries;
begin
  select * into d from public.deliveries where id = p_id for update;
  if d.id is null or not public.has_role(d.company_id, array['management', 'sales', 'warehouse']::public.app_role[]) then
    raise exception 'Delivery not found.' using errcode = '42501';
  end if;
  if d.status <> 'draft' then raise exception 'Only a draft delivery note can be cancelled.' using errcode = '22023'; end if;
  perform set_config('ims.status_change', 'on', true);
  update public.deliveries set status = 'cancelled' where id = p_id;
  perform set_config('ims.status_change', 'off', true);
end;
$function$;
CREATE OR REPLACE FUNCTION public.create_delivery(p_company uuid, p_client uuid, p_quotation uuid, p_warehouse uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_id uuid;
  q public.quotations;
  cl public.clients;
  v_wh uuid := p_warehouse;
begin
  if not public.has_role(p_company, array['management', 'sales', 'warehouse']::public.app_role[]) then
    raise exception 'You cannot create delivery notes.' using errcode = '42501';
  end if;
  if p_quotation is not null then
    select * into q from public.quotations where id = p_quotation and company_id = p_company;
    if q.id is null then raise exception 'Quotation not found.' using errcode = '22023'; end if;
    if q.status <> 'accepted' then raise exception 'Only accepted quotations can be delivered.' using errcode = '22023'; end if;
    p_client := q.client_id;
  end if;
  select * into cl from public.clients where id = p_client and company_id = p_company;
  if cl.id is null then raise exception 'Client not found.' using errcode = '22023'; end if;
  if v_wh is null then
    select id into v_wh from public.warehouses where company_id = p_company and active order by (code = 'MAIN') desc, created_at limit 1;
  end if;

  insert into public.deliveries (company_id, client_id, quotation_id, warehouse_id, delivery_site, contact_name, created_by)
  values (p_company, p_client, p_quotation, v_wh, cl.delivery_sites, q.contact_name, auth.uid())
  returning id into v_id;

  if p_quotation is not null then
    -- Services (installation, labour, consultancy) are done, not delivered: they stay off the delivery note.
    insert into public.delivery_lines (company_id, delivery_id, line_no, product_id, quotation_line_id, description, quantity, unit)
    select p_company, v_id, ql.line_no, ql.product_id, ql.id, ql.description,
           ql.quantity - coalesce((select sum(dl.quantity) from public.delivery_lines dl
                                   join public.deliveries d on d.id = dl.delivery_id
                                  where dl.quotation_line_id = ql.id and d.status not in ('failed', 'cancelled')
                                    and d.id <> v_id), 0),
           ql.unit
      from public.quotation_lines ql
     where ql.quotation_id = p_quotation
       and not ql.is_service
       and ql.quantity - coalesce((select sum(dl.quantity) from public.delivery_lines dl
                                   join public.deliveries d on d.id = dl.delivery_id
                                  where dl.quotation_line_id = ql.id and d.status not in ('failed', 'cancelled')
                                    and d.id <> v_id), 0) > 0
     order by ql.line_no;
    if not found then
      raise exception 'Everything on this quotation is already on a delivery note.' using errcode = '22023';
    end if;
  end if;
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.adjust_stock(p_company uuid, p_product uuid, p_warehouse uuid, p_quantity numeric, p_batch text, p_expiry date, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_have numeric;
  v_need numeric;
  v_take numeric;
  b record;
begin
  if not public.has_role(p_company, array['management', 'warehouse']::public.app_role[]) then
    raise exception 'Only management and warehouse can adjust stock.' using errcode = '42501';
  end if;
  if coalesce(p_quantity, 0) = 0 then raise exception 'Enter a quantity to add or remove.' using errcode = '22023'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Give a reason for the adjustment.' using errcode = '22023'; end if;
  if not exists (select 1 from public.products where id = p_product and company_id = p_company) then
    raise exception 'Product not found.' using errcode = '22023';
  end if;
  if not exists (select 1 from public.warehouses where id = p_warehouse and company_id = p_company) then
    raise exception 'Store not found.' using errcode = '22023';
  end if;
  perform 1 from public.warehouses where id = p_warehouse for no key update;  -- one at a time per store
  if p_quantity < 0 then
    select coalesce(sum(quantity), 0) into v_have from public.stock_movements
     where product_id = p_product and warehouse_id = p_warehouse and batch_no = coalesce(btrim(p_batch), '')
       and (p_expiry is null or expiry_date = p_expiry);
    if v_have + p_quantity < 0 then
      raise exception 'Only % in stock for that store and batch.', trim_scale(v_have) using errcode = '22023';
    end if;
    -- Taken from the batch as it was received, earliest expiry first, so no expiry date keeps a false balance.
    v_need := -p_quantity;
    for b in select expiry_date, sum(quantity) as qty from public.stock_movements
              where product_id = p_product and warehouse_id = p_warehouse and batch_no = coalesce(btrim(p_batch), '')
                and (p_expiry is null or expiry_date = p_expiry)
              group by expiry_date having sum(quantity) > 0 order by expiry_date nulls last loop
      exit when v_need <= 0;
      v_take := least(v_need, b.qty);
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, note)
      values (p_company, p_product, p_warehouse, -v_take, 'adjustment', coalesce(btrim(p_batch), ''), b.expiry_date, btrim(p_reason));
      v_need := v_need - v_take;
    end loop;
    return;
  end if;
  insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, note)
  values (p_company, p_product, p_warehouse, p_quantity, 'adjustment', coalesce(btrim(p_batch), ''), p_expiry, btrim(p_reason));
end;
$function$;

-- Purchasing: one product on two lines, lines without a product, and two taps on Award.
CREATE OR REPLACE FUNCTION public.record_direct_supply(p_po uuid, p_delivered_on date, p_received_by text, p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  po public.purchase_orders;
  q public.quotations;
  cl public.clients;
  v_wh uuid;
  v_id uuid;
  v_day date := coalesce(p_delivered_on, (now() at time zone 'Africa/Dar_es_Salaam')::date);
  l record;
  n integer := 0;
begin
  select * into po from public.purchase_orders where id = p_po for update;
  if po.id is null or not public.has_role(po.company_id, array['management', 'procurement', 'warehouse', 'sales']::public.app_role[]) then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if not po.direct_to_client then
    raise exception 'This order is not marked for direct delivery to the client.' using errcode = '22023';
  end if;
  if po.status not in ('approved', 'sent', 'confirmed', 'partially_received') then
    raise exception 'Only an approved purchase order can be recorded as delivered.' using errcode = '22023';
  end if;
  if po.quotation_id is null then
    raise exception 'Link the order to the client''s quotation first: that is how LeMoSp knows the client.' using errcode = '22023';
  end if;
  if v_day > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'The delivery date cannot be in the future.' using errcode = '22023';
  end if;
  select * into q from public.quotations where id = po.quotation_id;
  select * into cl from public.clients where id = q.client_id;
  select id into v_wh from public.warehouses where company_id = po.company_id and active order by (code = 'MAIN') desc, created_at limit 1;
  if v_wh is null then
    raise exception 'Add a store first.' using errcode = '22023';
  end if;

  perform set_config('ims.status_change', 'on', true);
  insert into public.deliveries (company_id, client_id, quotation_id, warehouse_id, delivery_site, contact_name, planned_date,
                                 status, dispatched_at, delivered_at, received_by_name, pod_notes, pod_recorded_by, notes, created_by)
  values (po.company_id, q.client_id, q.id, v_wh, coalesce(po.delivery_location, cl.delivery_sites), q.contact_name, v_day,
          'delivered', (v_day + time '08:00') at time zone 'Africa/Dar_es_Salaam', (v_day + time '12:00') at time zone 'Africa/Dar_es_Salaam',
          left(nullif(btrim(coalesce(p_received_by, '')), ''), 120), left(nullif(btrim(coalesce(p_note, '')), ''), 1000), auth.uid(),
          'Delivered direct by the supplier on ' || po.number, auth.uid())
  returning id into v_id;

  for l in select pl.*,
                  (select ql.id from public.quotation_lines ql
                    where ql.quotation_id = q.id and ql.product_id is not distinct from pl.product_id and not ql.is_service
                      and (pl.product_id is not null or lower(btrim(ql.description)) = lower(btrim(pl.description)))
                    order by (lower(btrim(ql.description)) = lower(btrim(pl.description))) desc, (ql.quantity = pl.quantity) desc, ql.line_no limit 1) as ql_id
             from public.po_lines pl where pl.po_id = p_po and pl.received_qty < pl.quantity order by pl.line_no loop
    n := n + 1;
    insert into public.delivery_lines (company_id, delivery_id, line_no, product_id, quotation_line_id, description, quantity, unit)
    values (po.company_id, v_id, n, l.product_id, l.ql_id, l.description, l.quantity - l.received_qty, l.unit);
    update public.po_lines set received_qty = quantity where id = l.id;
  end loop;
  if n = 0 then
    raise exception 'Everything on this order has already arrived.' using errcode = '22023';
  end if;
  update public.purchase_orders set status = 'received' where id = p_po;
  perform set_config('ims.status_change', 'off', true);

  perform public.notify_roles(po.company_id, array['management', 'finance', 'sales']::public.app_role[], auth.uid(), 'delivery', 'info',
    'Delivered direct: ' || po.number || ' to ' || cl.name, 'Ready to invoice the client.', '/deliveries/' || v_id, 'direct-' || p_po::text);
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.apply_po_confirmation(p_id uuid, p_supplier_ref text, p_expected date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  po public.purchase_orders;
begin
  select * into po from public.purchase_orders where id = p_id for update;
  if po.id is null then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if po.status not in ('approved', 'sent') then raise exception 'Only an approved or sent purchase order can be confirmed.' using errcode = '22023'; end if;
  perform set_config('ims.status_change', 'on', true);
  update public.purchase_orders
     set status = 'confirmed', confirmed_at = now(), sent_at = coalesce(sent_at, now()),
         supplier_ref = coalesce(nullif(btrim(p_supplier_ref), ''), supplier_ref),
         expected_date = coalesce(p_expected, expected_date)
   where id = p_id;
  perform set_config('ims.status_change', 'off', true);

  -- Latest confirmed price becomes the product's last cost (in base currency).
  insert into public.product_costs (product_id, company_id, main_supplier_id, last_cost)
  select distinct on (l.product_id) l.product_id, po.company_id, po.supplier_id, round(l.unit_price * po.exchange_rate, 2)
    from public.po_lines l where l.po_id = p_id and l.product_id is not null and l.unit_price > 0
   order by l.product_id, l.line_no desc
  on conflict (product_id) do update
    set last_cost = excluded.last_cost,
        main_supplier_id = coalesce(public.product_costs.main_supplier_id, excluded.main_supplier_id);
end;
$function$;
CREATE OR REPLACE FUNCTION public.apply_landed_cost(p_po uuid)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  po public.purchase_orders;
  v_extras numeric;
  v_spread numeric;
  v_total numeric;
begin
  select * into po from public.purchase_orders where id = p_po;
  if po.id is null or not public.has_role(po.company_id, array['management', 'procurement', 'finance']::public.app_role[]) then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if po.status not in ('confirmed', 'partially_received', 'received', 'closed') then
    raise exception 'Landed cost can be applied once the supplier has confirmed the order.' using errcode = '22023';
  end if;
  if po.subtotal <= 0 then raise exception 'The purchase order has no value.' using errcode = '22023'; end if;

  select coalesce(sum(round(amount * exchange_rate, 2)), 0) into v_extras from public.order_costs where po_id = p_po;
  v_spread := round(po.freight * po.exchange_rate, 2) + v_extras;
  v_total := round(po.subtotal * po.exchange_rate, 2) + v_spread;

  insert into public.product_costs (product_id, company_id, main_supplier_id, last_cost)
  select l.product_id, po.company_id, po.supplier_id,
         round(sum(l.line_total * po.exchange_rate + v_spread * l.line_total / po.subtotal) / sum(l.quantity), 2)
    from public.po_lines l
   where l.po_id = p_po and l.product_id is not null and l.quantity > 0
   group by l.product_id
  on conflict (product_id) do update
    set last_cost = excluded.last_cost,
        main_supplier_id = coalesce(public.product_costs.main_supplier_id, excluded.main_supplier_id);

  update public.purchase_orders set landed_cost_base = v_total, landed_applied_at = now() where id = p_po;
  return v_total;
end;
$function$;
CREATE OR REPLACE FUNCTION public.award_supplier_rfq(p_srfq_supplier uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s public.supplier_rfq_suppliers;
  r public.supplier_rfqs;
  sup public.suppliers;
  c public.companies;
  v_po uuid;
  v_count int;
begin
  select * into s from public.supplier_rfq_suppliers where id = p_srfq_supplier;
  if s.id is null or not public.has_role(s.company_id, array['management', 'procurement']::public.app_role[]) then
    raise exception 'Supplier quote not found.' using errcode = '42501';
  end if;
  select * into r from public.supplier_rfqs where id = s.srfq_id for update;
  if r.status <> 'open' then
    raise exception 'This supplier RFQ is already %.', r.status using errcode = '22023';
  end if;
  select count(*) into v_count from public.supplier_quote_lines where srfq_supplier_id = s.id and unit_price is not null;
  if v_count = 0 then
    raise exception 'Record this supplier''s prices before awarding.' using errcode = '22023';
  end if;
  select * into sup from public.suppliers where id = s.supplier_id;
  select * into c from public.companies where id = s.company_id;

  insert into public.purchase_orders (company_id, supplier_id, srfq_id, quotation_id, currency, exchange_rate,
         expected_date, delivery_location, payment_terms, incoterms, supplier_ref, freight, vat_rate, terms, created_by)
  values (s.company_id, s.supplier_id, r.id, r.quotation_id, s.currency, s.exchange_rate,
         case when s.lead_time_days is not null then (now() at time zone 'Africa/Dar_es_Salaam')::date + s.lead_time_days end,
         r.delivery_location, coalesce(s.payment_terms, sup.payment_terms), coalesce(s.incoterms, sup.incoterms),
         s.supplier_ref, s.freight,
         case when coalesce(lower(sup.country), 'tanzania') in ('tanzania', 'tz') then c.vat_rate else 0 end,
         c.po_terms, auth.uid())
  returning id into v_po;

  insert into public.po_lines (company_id, po_id, line_no, product_id, description, quantity, unit, unit_price)
  select s.company_id, v_po, l.line_no, l.product_id, l.description, l.quantity, l.unit, ql.unit_price
    from public.supplier_rfq_lines l
    join public.supplier_quote_lines ql on ql.srfq_line_id = l.id and ql.srfq_supplier_id = s.id
   where ql.unit_price is not null
   order by l.line_no;

  update public.supplier_rfqs set status = 'awarded', awarded_supplier_id = s.supplier_id where id = r.id;
  return v_po;
end;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_purchase_order(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  po public.purchase_orders;
begin
  select * into po from public.purchase_orders where id = p_id for update;
  if po.id is null or not public.has_role(po.company_id, array['management', 'procurement']::public.app_role[]) then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if po.status in ('partially_received', 'received', 'closed', 'cancelled') then
    raise exception 'This purchase order can no longer be cancelled.' using errcode = '22023';
  end if;
  if exists (select 1 from public.supplier_bills where po_id = p_id and status <> 'cancelled') then
    raise exception 'This order has a supplier bill. Cancel the bill first.' using errcode = '22023';
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.purchase_orders set status = 'cancelled' where id = p_id;
  perform set_config('ims.status_change', 'off', true);
end;
$function$;
-- The supplier will not send the rest: close the order, so the missing goods stop counting as on the way.
alter table public.purchase_orders add column if not exists close_note text;
create or replace function public.close_purchase_order(p_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  po public.purchase_orders;
begin
  select * into po from public.purchase_orders where id = p_id for update;
  if po.id is null or not public.has_role(po.company_id, array['management', 'procurement']::public.app_role[]) then
    raise exception 'Purchase order not found.' using errcode = '42501';
  end if;
  if po.status <> 'partially_received' then
    raise exception 'Only an order that has partly arrived can be closed short.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'Say why the rest is not coming.' using errcode = '22023';
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.purchase_orders set status = 'closed', close_note = left(btrim(p_reason), 500) where id = p_id;
  perform set_config('ims.status_change', 'off', true);
end;
$$;
revoke all on function public.close_purchase_order(uuid, text) from public, anon;
grant execute on function public.close_purchase_order(uuid, text) to authenticated, service_role;

-- Purchase planning: a failed delivery that came back is not a sale, and parts used on jobs are.
CREATE OR REPLACE FUNCTION public.demand_plan(p_company uuid, p_days integer DEFAULT 90)
 RETURNS TABLE(product_id uuid, sku text, name text, unit text, sold numeric, per_day numeric, on_hand numeric, on_order numeric, lead_days integer, cover_days numeric, reorder_point numeric, order_qty numeric, supplier_id uuid, supplier_name text, reorder_level numeric, max_level numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_days int := least(greatest(coalesce(p_days, 90), 14), 365);
begin
  if not public.has_role(p_company, array['management', 'procurement', 'warehouse']::public.app_role[]) then
    raise exception 'Only management, procurement and warehouse can see purchase planning.' using errcode = '42501';
  end if;
  return query
  with sold as (
    select m.product_id, -sum(m.quantity) as qty
      from public.stock_movements m
     where m.company_id = p_company and m.kind in ('dispatch', 'return', 'job') and m.created_at >= now() - make_interval(days => v_days)
     group by m.product_id
    having -sum(m.quantity) > 0
  ), stock as (
    select m.product_id, sum(m.quantity) as qty from public.stock_movements m where m.company_id = p_company group by m.product_id
  ), ordered as (
    select l.product_id, sum(greatest(l.quantity - l.received_qty, 0)) as qty
      from public.po_lines l join public.purchase_orders o on o.id = l.po_id
     where o.company_id = p_company and o.status in ('draft', 'pending_approval', 'approved', 'sent', 'confirmed', 'partially_received')
       and l.product_id is not null
     group by l.product_id
  ), requested as (
    select rl.product_id, sum(rl.quantity) as qty
      from public.requisition_lines rl join public.requisitions r on r.id = rl.requisition_id
     where r.company_id = p_company and r.status in ('draft', 'submitted', 'approved') and rl.product_id is not null
     group by rl.product_id
  ), last_po as (
    select distinct on (l.product_id) l.product_id, o.supplier_id, s.name as supplier_name, s.lead_time_days
      from public.po_lines l
      join public.purchase_orders o on o.id = l.po_id
      join public.suppliers s on s.id = o.supplier_id
     where o.company_id = p_company and o.status not in ('cancelled', 'draft') and l.product_id is not null
     order by l.product_id, o.order_date desc, o.created_at desc
  ), base as (
    select p.id, p.sku, p.name, p.unit, so.qty as sold, so.qty / v_days as per_day,
           coalesce(st.qty, 0) as on_hand, coalesce(od.qty, 0) + coalesce(rq.qty, 0) as on_order,
           coalesce(lp.lead_time_days, 14) as lead_days, lp.supplier_id, lp.supplier_name, p.reorder_level, p.max_level
      from sold so
      join public.products p on p.id = so.product_id
      left join stock st on st.product_id = p.id
      left join ordered od on od.product_id = p.id
      left join requested rq on rq.product_id = p.id
      left join last_po lp on lp.product_id = p.id
     where p.company_id = p_company and p.active
  )
  select b.id, b.sku, b.name, b.unit, round(b.sold, 3), round(b.per_day, 3), b.on_hand, b.on_order, b.lead_days,
         case when b.per_day > 0 then round(b.on_hand / b.per_day, 1) end,
         ceil(b.per_day * (b.lead_days + 7)),
         greatest(ceil(b.per_day * (b.lead_days + 7 + 30)) - b.on_hand - b.on_order, 0),
         b.supplier_id, b.supplier_name, b.reorder_level, b.max_level
    from base b
   order by (b.on_hand + b.on_order) / nullif(b.per_day, 0) nulls last, b.name;
end;
$function$;

-- Payroll: someone who starts or leaves during the month is paid for the days worked (shown as unpaid days,
-- which finance can still change). Leave that runs over New Year counts in each year for its own days.
CREATE OR REPLACE FUNCTION public.payroll_fill(p_run uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r       public.payroll_runs;
  s       public.payroll_settings;
  v_end   date;
  e       record;
  v_id    uuid;
  v_wdays integer;
  v_unpaid numeric;
  v_ot    numeric;
begin
  select * into r from public.payroll_runs where id = p_run;
  s := public.payroll_settings_of(r.company_id);
  v_end := (r.period + interval '1 month - 1 day')::date;
  v_wdays := public.weekdays_between(r.period, v_end);
  for e in
    select em.*, p.basic_salary, p.housing_allowance + p.transport_allowance + p.other_allowance allowances,
           p.monthly_deduction, p.deduction_label, p.nssf_member, p.paye_exempt, p.pays_overtime, p.pay_method,
           case p.pay_method when 'bank_transfer' then nullif(concat_ws(' ', p.bank_name, p.bank_account), '')
                             when 'mobile_money' then p.mobile_number end pay_account
      from public.employees em join public.employee_pay p on p.employee_id = em.id
     where em.company_id = r.company_id
       and coalesce(em.start_date, r.period) <= v_end and (em.end_date is null or em.end_date >= r.period)
  loop
    -- Unpaid leave approved in this month (working days inside the month).
    select coalesce(sum(public.weekdays_between(greatest(l.starts_on, r.period), least(l.ends_on, v_end))), 0) into v_unpaid
      from public.leave_requests l
     where l.employee_id = e.id and l.status = 'approved' and l.kind = 'unpaid' and l.starts_on <= v_end and l.ends_on >= r.period;
    -- Working days before the first day or after the last day of work.
    v_unpaid := v_unpaid
      + case when e.start_date > r.period then public.weekdays_between(r.period, e.start_date - 1) else 0 end
      + case when e.end_date < v_end then public.weekdays_between(e.end_date + 1, v_end) else 0 end;
    -- Overtime: hours above the weekly limit in approved timesheet weeks starting in this month.
    v_ot := 0;
    if e.pays_overtime and e.user_id is not null then
      select coalesce(sum(greatest(w.hours - s.overtime_after_hours, 0)), 0) into v_ot
        from public.timesheet_weeks w
       where w.company_id = r.company_id and w.user_id = e.user_id and w.status = 'approved'
         and w.week_start between r.period and v_end;
    end if;
    select id into v_id from public.payroll_lines where run_id = p_run and employee_id = e.id;
    if v_id is null then
      insert into public.payroll_lines (company_id, run_id, employee_id, employee_name, employee_no, job_title, basic, allowances,
                                        overtime_hours, unpaid_days, unpaid_deduction, other_deductions, deduction_label,
                                        nssf_member, paye_exempt, pay_method, pay_account)
      values (r.company_id, p_run, e.id, e.full_name, e.employee_no, e.job_title, e.basic_salary, e.allowances,
              v_ot, v_unpaid, case when v_wdays > 0 then round(e.basic_salary * least(v_unpaid, v_wdays) / v_wdays, 0) else 0 end,
              e.monthly_deduction, e.deduction_label, e.nssf_member, e.paye_exempt, e.pay_method, e.pay_account)
      returning id into v_id;
    else
      update public.payroll_lines
         set employee_name = e.full_name, employee_no = e.employee_no, job_title = e.job_title, basic = e.basic_salary,
             allowances = e.allowances, nssf_member = e.nssf_member, paye_exempt = e.paye_exempt, pay_method = e.pay_method,
             pay_account = e.pay_account
       where id = v_id;
    end if;
    perform public.payroll_calc_line(v_id);
  end loop;
  perform public.payroll_totals(p_run);
end;
$function$;
CREATE OR REPLACE FUNCTION public.create_payroll_run(p_company uuid, p_period date, p_pay_date date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_period date := date_trunc('month', p_period)::date;
  v_id     uuid;
begin
  if not public.has_role(p_company, public.finance_roles()) then
    raise exception 'Only management or finance can run payroll.' using errcode = '42501';
  end if;
  if p_period is null or v_period > date_trunc('month', (now() at time zone 'Africa/Dar_es_Salaam')::date + 31)::date then
    raise exception 'Choose next month, this month or an earlier one.' using errcode = '22023';
  end if;
  if exists (select 1 from public.payroll_runs where company_id = p_company and period = v_period and status <> 'cancelled') then
    raise exception 'There is already a pay run for %.', to_char(v_period, 'FMMonth YYYY') using errcode = '22023';
  end if;
  if not exists (select 1 from public.employee_pay p join public.employees e on e.id = p.employee_id
                  where p.company_id = p_company and (e.end_date is null or e.end_date >= v_period)
                    and coalesce(e.start_date, v_period) <= (v_period + interval '1 month - 1 day')::date) then
    raise exception 'Enter the pay details of your employees first.' using errcode = '22023';
  end if;
  insert into public.payroll_runs (company_id, number, period, pay_date)
  values (p_company, public.next_code(p_company, 'payroll_runs', 'PR-', 4), v_period,
          coalesce(p_pay_date, (v_period + interval '1 month - 1 day')::date))
  returning id into v_id;
  perform public.payroll_fill(v_id);
  return v_id;
end;
$function$;
CREATE OR REPLACE FUNCTION public.leave_balance(p_employee uuid, p_year integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  e        public.employees;
  v_taken  numeric;
  v_wait   numeric;
  v_by     jsonb;
begin
  select * into e from public.employees where id = p_employee;
  if e.id is null or not (public.can_see_employee(p_employee)) then
    raise exception 'Employee not found.' using errcode = '42501';
  end if;
  select coalesce(sum(public.weekdays_between(greatest(starts_on, make_date(p_year, 1, 1)), least(ends_on, make_date(p_year, 12, 31)))) filter (where status = 'approved' and kind = 'annual'), 0),
         coalesce(sum(public.weekdays_between(greatest(starts_on, make_date(p_year, 1, 1)), least(ends_on, make_date(p_year, 12, 31)))) filter (where status = 'requested' and kind = 'annual'), 0)
    into v_taken, v_wait
    from public.leave_requests
   where employee_id = p_employee and starts_on <= make_date(p_year, 12, 31) and ends_on >= make_date(p_year, 1, 1);
  select coalesce(jsonb_object_agg(kind, d), '{}'::jsonb) into v_by from (
    select kind, sum(public.weekdays_between(greatest(starts_on, make_date(p_year, 1, 1)), least(ends_on, make_date(p_year, 12, 31)))) d from public.leave_requests
     where employee_id = p_employee and status = 'approved' and starts_on <= make_date(p_year, 12, 31) and ends_on >= make_date(p_year, 1, 1)
     group by kind) x;
  return jsonb_build_object('year', p_year, 'entitled', e.annual_leave_days, 'taken', v_taken, 'waiting', v_wait,
                            'left', e.annual_leave_days - v_taken, 'by_kind', v_by);
end;
$function$;
CREATE OR REPLACE FUNCTION public.decide_leave(p_request uuid, p_approve boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  l public.leave_requests;
  e public.employees;
begin
  select * into l from public.leave_requests where id = p_request for update;
  if l.id is null or not public.is_manager(l.company_id) then
    raise exception 'Only management can approve leave.' using errcode = '42501';
  end if;
  if l.status <> 'requested' then
    raise exception 'This request has already been answered.' using errcode = '22023';
  end if;
  update public.leave_requests
     set status = case when p_approve then 'approved' else 'declined' end,
         decided_by = auth.uid(), decided_at = now(),
         decision_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = p_request;
  select * into e from public.employees where id = l.employee_id;
  perform public.notify(l.company_id, e.user_id, 'leave_decided', 'info',
    case when p_approve then 'Leave approved' else 'Leave declined' end,
    to_char(l.starts_on, 'DD Mon') || ' – ' || to_char(l.ends_on, 'DD Mon YYYY') || coalesce(': ' || nullif(btrim(p_note), ''), ''),
    '/hr/leave', 'leave-decided:' || l.id);
end;
$function$;

-- Hours: a person's own rate is in the main currency; on a project or job in another currency it is converted.

-- Profit: a credit note lowers what was earned on its invoice.
create or replace view public.invoice_profit with (security_invoker = true) as
select i.id as invoice_id, i.company_id, i.client_id, i.quotation_id, i.issue_date, i.currency, i.status,
  round((i.subtotal - coalesce((select sum(cn.amount - cn.vat_amount) from public.credit_notes cn
                                where cn.invoice_id = i.id and cn.status <> 'cancelled'), 0)) * i.exchange_rate, 2) as revenue_base,
  coalesce(sum(round(l.quantity * c.unit_cost, 2)), 0::numeric) as cost_base,
  count(l.id) filter (where c.unit_cost is null) as lines_without_cost
from public.invoices i
join public.invoice_lines l on l.invoice_id = i.id
left join public.invoice_costs c on c.invoice_line_id = l.id
where i.status in ('issued', 'partly_paid', 'paid')
group by i.id;

-- Online offers and invoices from suppliers: a currency without a rate is refused instead of being counted 1 to 1.
CREATE OR REPLACE FUNCTION public.portal_answer_rfq(p_session text, p_account uuid, p_id uuid, p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  u         public.portal_users := public.portal_account(p_session, p_account);
  rs        public.supplier_rfq_suppliers;
  r         public.supplier_rfqs;
  c         public.companies;
  v_cur     text := upper(coalesce(nullif(btrim(p ->> 'currency'), ''), ''));
  v_rate    numeric;
  v_lead    integer;
  v_valid   date;
  v_freight numeric := 0;
  v_terms   text := nullif(left(btrim(coalesce(p ->> 'payment_terms', '')), 200), '');
  v_inco    text := nullif(left(btrim(coalesce(p ->> 'incoterms', '')), 40), '');
  v_ref     text := nullif(left(btrim(coalesce(p ->> 'supplier_ref', '')), 120), '');
  v_notes   text := nullif(btrim(coalesce(p ->> 'notes', '')), '');
  e         jsonb;
  v_price   numeric;
  v_priced  integer := 0;
  v_party   text := public.portal_party_name(u);
begin
  select * into rs from public.supplier_rfq_suppliers
   where id = p_id and company_id = u.company_id and supplier_id = u.supplier_id and u.party = 'supplier' for update;
  if rs.id is null then raise exception 'Request not found.' using errcode = '42501'; end if;
  select * into r from public.supplier_rfqs where id = rs.srfq_id;
  if r.status <> 'open' then
    raise exception 'This request is closed. Please contact us.' using errcode = '22023';
  end if;
  if v_notes is not null and char_length(v_notes) > 2000 then
    raise exception 'The notes are too long.' using errcode = '22023';
  end if;

  if coalesce((p ->> 'decline')::boolean, false) then
    update public.supplier_rfq_suppliers
       set status = 'declined', notes = coalesce(v_notes, notes), received_on = public.portal_today()
     where id = rs.id;
    perform public.portal_notify(u, array['management', 'procurement']::public.app_role[],
      coalesce(v_party, 'A supplier') || ' cannot quote ' || r.number, coalesce(v_notes, 'Declined through the supplier portal.'),
      '/supplier-rfqs/' || r.id::text, 'portal-srfq:' || rs.id::text || ':declined');
    perform public.portal_log(u, 'rfq_declined', 'supplier_rfqs', r.id::text, jsonb_build_object('number', r.number));
    return;
  end if;

  if v_cur = '' then v_cur := rs.currency; end if;
  if v_cur !~ '^[A-Z]{3}$' then raise exception 'Choose a currency such as TZS or USD.' using errcode = '22023'; end if;
  if nullif(p ->> 'lead_time_days', '') is not null then
    if (p ->> 'lead_time_days') !~ '^\d{1,3}$' or (p ->> 'lead_time_days')::integer > 730 then
      raise exception 'Lead time is in days (0 to 730).' using errcode = '22023';
    end if;
    v_lead := (p ->> 'lead_time_days')::integer;
  end if;
  if nullif(p ->> 'valid_until', '') is not null then
    begin
      v_valid := (p ->> 'valid_until')::date;
    exception when others then
      raise exception 'Enter the date your prices are valid until.' using errcode = '22023';
    end;
    if v_valid < public.portal_today() then
      raise exception 'The validity date is in the past.' using errcode = '22023';
    end if;
  end if;
  if nullif(p ->> 'freight', '') is not null then
    if (p ->> 'freight') !~ '^\d{1,15}(\.\d{1,2})?$' then raise exception 'Enter freight as a number.' using errcode = '22023'; end if;
    v_freight := (p ->> 'freight')::numeric;
  end if;

  for e in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]'::jsonb)) limit 500 loop
    if not exists (select 1 from public.supplier_rfq_lines l where l.id = (e ->> 'line_id')::uuid and l.srfq_id = r.id) then
      raise exception 'A line does not belong to this request.' using errcode = '42501';
    end if;
    v_price := null;
    if nullif(btrim(coalesce(e ->> 'unit_price', '')), '') is not null then
      if btrim(e ->> 'unit_price') !~ '^\d{1,15}(\.\d{1,2})?$' then
        raise exception 'Enter prices as numbers (for example 12500 or 12.50).' using errcode = '22023';
      end if;
      v_price := btrim(e ->> 'unit_price')::numeric;
      v_priced := v_priced + 1;
    end if;
    if char_length(coalesce(e ->> 'notes', '')) > 500 then
      raise exception 'A line note is too long.' using errcode = '22023';
    end if;
    insert into public.supplier_quote_lines (company_id, srfq_supplier_id, srfq_line_id, unit_price, notes)
    values (u.company_id, rs.id, (e ->> 'line_id')::uuid, v_price, nullif(btrim(coalesce(e ->> 'notes', '')), ''))
    on conflict (srfq_supplier_id, srfq_line_id) do update set unit_price = excluded.unit_price, notes = excluded.notes;
  end loop;
  if v_priced = 0 then
    raise exception 'Enter a price for at least one line, or choose that you cannot quote.' using errcode = '22023';
  end if;

  select * into c from public.companies where id = u.company_id;
  v_rate := case when v_cur = rs.currency then rs.exchange_rate
                 when v_cur = c.base_currency then 1
                 else (select x.rate from public.exchange_rates x where x.company_id = u.company_id and x.currency = v_cur) end;
  if v_rate is null then
    raise exception 'We cannot compare prices in %. Please quote in % or %.', v_cur, rs.currency, c.base_currency using errcode = '22023';
  end if;
  update public.supplier_rfq_suppliers
     set status = 'quoted', currency = v_cur, exchange_rate = v_rate, lead_time_days = v_lead, payment_terms = v_terms,
         incoterms = v_inco, freight = v_freight, valid_until = v_valid, supplier_ref = v_ref, notes = v_notes,
         received_on = public.portal_today()
   where id = rs.id;
  perform public.portal_notify(u, array['management', 'procurement']::public.app_role[],
    coalesce(v_party, 'A supplier') || ' quoted ' || r.number || ' online',
    v_priced || ' line(s) priced in ' || v_cur || coalesce(', lead time ' || v_lead || ' days', '') || '. Compare the offers.',
    '/supplier-rfqs/' || r.id::text, 'portal-srfq:' || rs.id::text || ':' || extract(epoch from now())::bigint);
  perform public.portal_log(u, 'rfq_quoted', 'supplier_rfqs', r.id::text,
                            jsonb_build_object('number', r.number, 'currency', v_cur, 'lines_priced', v_priced));
end;
$function$;
CREATE OR REPLACE FUNCTION public.portal_review_submission(p_id uuid, p_action text, p_note text, p_due date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s      public.portal_submissions;
  po     public.purchase_orders;
  v_note text := nullif(left(btrim(coalesce(p_note, '')), 1000), '');
  v_bill uuid;
  v_rate numeric := 1;
  c      public.companies;
begin
  select * into s from public.portal_submissions where id = p_id for update;
  if s.id is null or not public.has_role(s.company_id,
       case when p_action = 'bill' then array['management', 'finance']::public.app_role[]
            else array['management', 'finance', 'procurement']::public.app_role[] end) then
    raise exception 'Document not found.' using errcode = '42501';
  end if;
  if s.status <> 'submitted' then raise exception 'This document was already checked.' using errcode = '22023'; end if;
  if p_action = 'reject' then
    if v_note is null then raise exception 'Say why it is sent back.' using errcode = '22023'; end if;
    update public.portal_submissions set status = 'rejected', review_note = v_note, reviewed_by = auth.uid(), reviewed_at = now() where id = s.id;
    return null;
  elsif p_action = 'accept' then
    update public.portal_submissions set status = 'accepted', review_note = v_note, reviewed_by = auth.uid(), reviewed_at = now() where id = s.id;
    return null;
  elsif p_action <> 'bill' then
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  if s.kind <> 'invoice' then raise exception 'Only an invoice becomes a bill.' using errcode = '22023'; end if;
  select * into c from public.companies where id = s.company_id;
  if s.po_id is not null then
    select * into po from public.purchase_orders where id = s.po_id;
  end if;
  v_rate := case when s.currency = c.base_currency then 1
                 when po.id is not null and po.currency = s.currency then po.exchange_rate
                 else (select x.rate from public.exchange_rates x where x.company_id = s.company_id and x.currency = s.currency) end;
  if v_rate is null then
    raise exception 'Set the % exchange rate first (Settings, then Exchange rates).', s.currency using errcode = '22023';
  end if;
  insert into public.supplier_bills (company_id, supplier_id, po_id, supplier_invoice_no, bill_date, due_date, currency, exchange_rate,
                                     subtotal, vat_amount, notes, created_by)
  values (s.company_id, s.supplier_id, s.po_id, s.supplier_invoice_no, s.doc_date, coalesce(p_due, s.due_date), s.currency, v_rate,
          s.subtotal, s.vat_amount, left('From the supplier portal' || coalesce('. ' || s.notes, '') || coalesce('. ' || v_note, ''), 2000),
          auth.uid())
  returning id into v_bill;
  update public.portal_submissions set status = 'billed', bill_id = v_bill, review_note = v_note, reviewed_by = auth.uid(), reviewed_at = now()
   where id = s.id;
  return v_bill;
end;
$function$;

-- Books: a journal is reversed once even when two people press it, no journal dated far ahead, and a day or a
-- month can only be closed or depreciated once it has come.
CREATE OR REPLACE FUNCTION public.gl_reverse_journal(p_journal uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  j public.gl_journals;
begin
  select * into j from public.gl_journals where id = p_journal for update;
  if j.id is null or not public.has_role(j.company_id, public.finance_roles()) then
    raise exception 'Journal not found.' using errcode = '42501';
  end if;
  if j.source not in ('manual', 'opening') then
    raise exception 'This entry comes from a document. Change or cancel the document instead.' using errcode = '22023';
  end if;
  if j.reversed_by is not null or j.reverses is not null then
    raise exception 'This journal is already reversed.' using errcode = '22023';
  end if;
  return public.gl_reverse(p_journal, 'Reversal of ' || j.number);
end;
$function$;
CREATE OR REPLACE FUNCTION public.gl_manual_journal(p_company uuid, p_date date, p_memo text, p_lines jsonb, p_opening boolean)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  l jsonb;
begin
  if not public.has_role(p_company, public.finance_roles()) then
    raise exception 'Only management or finance can post journals.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_memo), '') = '' then
    raise exception 'Say what the journal is for.' using errcode = '22023';
  end if;
  if p_date > (now() at time zone 'Africa/Dar_es_Salaam')::date + 31 then
    raise exception 'The journal date is more than a month ahead. Check the date.' using errcode = '22023';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 or jsonb_array_length(p_lines) > 200 then
    raise exception 'A journal needs between 2 and 200 lines.' using errcode = '22023';
  end if;
  for l in select * from jsonb_array_elements(p_lines) loop
    if not exists (select 1 from public.gl_accounts a where a.id = (l ->> 'a')::uuid and a.company_id = p_company and a.active) then
      raise exception 'Choose an account on every line.' using errcode = '22023';
    end if;
  end loop;
  return public.gl_post(p_company, p_date, p_date, btrim(p_memo), case when p_opening then 'opening' else 'manual' end,
                        null, null, null, p_lines);
end;
$function$;
CREATE OR REPLACE FUNCTION public.gl_close_books(p_company uuid, p_until date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_old date;
begin
  if not public.is_manager(p_company) then
    raise exception 'Only management can close the books.' using errcode = '42501';
  end if;
  if p_until is not null and p_until >= (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'You cannot close days that have not ended.' using errcode = '22023';
  end if;
  select books_closed_until into v_old from public.companies where id = p_company;
  update public.companies set books_closed_until = p_until where id = p_company;
  insert into public.audit_log (company_id, actor_id, action, entity, entity_id, details)
  values (p_company, auth.uid(), 'update', 'books', p_company::text,
          jsonb_build_object('closed until', jsonb_build_object('from', v_old, 'to', p_until)));
end;
$function$;
CREATE OR REPLACE FUNCTION public.post_depreciation(p_company uuid, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_month date := date_trunc('month', p_month)::date;
  v_end   date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
  a       record;
  v_amt   numeric;
  v_total numeric := 0;
  v_count integer := 0;
  v_jid   uuid;
  v_list  jsonb := '[]'::jsonb;
begin
  if not public.has_role(p_company, public.finance_roles()) then
    raise exception 'Only management or finance can post depreciation.' using errcode = '42501';
  end if;
  if v_month > (now() at time zone 'Africa/Dar_es_Salaam')::date then
    raise exception 'That month has not come yet.' using errcode = '22023';
  end if;
  for a in
    select f.* from public.fixed_assets f
     where f.company_id = p_company and f.status = 'active' and f.bought_on <= v_end
       and not exists (select 1 from public.fixed_asset_depreciation d where d.asset_id = f.id and d.month = v_month)
     for update
  loop
    v_amt := least(round((a.cost - a.residual_value) / a.life_months, 2), a.cost - a.residual_value - a.accumulated_dep);
    if v_amt > 0 then
      v_list := v_list || jsonb_build_array(jsonb_build_object('id', a.id, 'amount', v_amt));
      v_total := v_total + v_amt;
      v_count := v_count + 1;
    end if;
  end loop;
  if v_count = 0 then
    return jsonb_build_object('assets', 0, 'amount', 0);
  end if;
  v_jid := public.gl_post(p_company, public.gl_open_date(p_company, v_end), v_end,
    'Depreciation ' || to_char(v_month, 'Mon YYYY'), 'depreciation', null, to_char(v_month, 'YYYY-MM'), null,
    jsonb_build_array(jsonb_build_object('a', public.gl_acct(p_company, 'depreciation'), 'd', v_total),
                      jsonb_build_object('a', public.gl_acct(p_company, 'accum_depreciation'), 'c', v_total)));
  insert into public.fixed_asset_depreciation (asset_id, company_id, month, amount, journal_id)
  select (x ->> 'id')::uuid, p_company, v_month, (x ->> 'amount')::numeric, v_jid from jsonb_array_elements(v_list) x;
  perform set_config('ims.status_change', 'on', true);
  update public.fixed_assets f set accumulated_dep = f.accumulated_dep + (x ->> 'amount')::numeric
    from jsonb_array_elements(v_list) x where f.id = (x ->> 'id')::uuid;
  perform set_config('ims.status_change', '', true);
  return jsonb_build_object('assets', v_count, 'amount', v_total, 'journal', v_jid);
end;
$function$;

-- Bank financing: the dates follow each other.
CREATE OR REPLACE FUNCTION public.financing_set_status(p_id uuid, p_status text, p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  f       public.financing_requests;
  v_on    date;
  v_today date := (now() at time zone 'Africa/Dar_es_Salaam')::date;
  v_amt   numeric;
  v_ok    boolean;
begin
  select * into f from public.financing_requests where id = p_id for update;
  if f.id is null or not public.has_role(f.company_id, public.finance_roles()) then
    raise exception 'Financing request not found.' using errcode = '42501';
  end if;
  v_ok := case p_status
            when 'submitted' then f.status = 'draft'
            when 'approved' then f.status = 'submitted'
            when 'disbursed' then f.status = 'approved'
            when 'repaid' then f.status = 'disbursed'
            when 'declined' then f.status in ('submitted', 'approved')
            when 'cancelled' then f.status in ('draft', 'submitted', 'approved')
            when 'draft' then f.status in ('declined', 'cancelled')
            else null end;
  if v_ok is null then
    raise exception 'Unknown status.' using errcode = '22023';
  end if;
  if not v_ok then
    raise exception 'A % request cannot be marked %.', f.status, p_status using errcode = '22023';
  end if;
  begin
    v_on := coalesce(nullif(p ->> 'on', '')::date, v_today);
    v_amt := nullif(btrim(coalesce(p ->> 'approved_amount', '')), '')::numeric;
  exception when others then
    raise exception 'Check the date and the amount.' using errcode = '22023';
  end;
  if v_on > v_today + 1 then
    raise exception 'The date cannot be in the future.' using errcode = '22023';
  end if;
  if p_status <> 'draft' and v_on < greatest(f.submitted_on, f.approved_on, f.disbursed_on) then
    raise exception 'The date is before the step that came before it.' using errcode = '22023';
  end if;
  if p_status = 'approved' and v_amt is not null and v_amt <= 0 then
    raise exception 'The approved amount must be more than zero.' using errcode = '22023';
  end if;
  if p_status = 'declined' and nullif(btrim(coalesce(p ->> 'note', '')), '') is null then
    raise exception 'Write the bank''s reason.' using errcode = '22023';
  end if;
  if (p ->> 'invoice_id') is not null and not exists (select 1 from public.invoices i where i.id = (p ->> 'invoice_id')::uuid
                                                       and i.company_id = f.company_id and i.client_id = f.client_id) then
    raise exception 'The invoice must be one of this client''s invoices.' using errcode = '22023';
  end if;
  perform set_config('ims.status_change', 'on', true);
  update public.financing_requests
     set status = p_status,
         submitted_on = case when p_status = 'submitted' then v_on when p_status = 'draft' then null else submitted_on end,
         approved_amount = case when p_status = 'approved' then coalesce(v_amt, f.amount) when p_status = 'draft' then null else approved_amount end,
         approved_on = case when p_status = 'approved' then v_on when p_status = 'draft' then null else approved_on end,
         disbursed_on = case when p_status = 'disbursed' then v_on when p_status = 'draft' then null else disbursed_on end,
         repayment_due = case when p_status = 'disbursed' then v_on + f.tenor_days when p_status = 'draft' then null else repayment_due end,
         repaid_on = case when p_status = 'repaid' then v_on else repaid_on end,
         bank_reference = coalesce(nullif(left(btrim(coalesce(p ->> 'bank_reference', '')), 120), ''), bank_reference),
         decision_note = case when p_status in ('declined', 'cancelled', 'approved') then
                                coalesce(nullif(left(btrim(coalesce(p ->> 'note', '')), 500), ''), decision_note)
                              when p_status = 'draft' then null else decision_note end,
         invoice_id = coalesce(nullif(p ->> 'invoice_id', '')::uuid, invoice_id)
   where id = f.id;
  perform set_config('ims.status_change', '', true);
end;
$function$;

-- Inspections and quality reports are not dated in the future.
CREATE OR REPLACE FUNCTION public.prepare_admin_record()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if tg_op = 'INSERT' and tg_table_name in ('hse_incidents', 'hse_inspections', 'quality_ncrs') then
    if coalesce(new.number, '') = '' then
      new.number := case tg_table_name
        when 'hse_incidents' then public.next_code(new.company_id, 'hse_incidents', 'INC-', 4)
        when 'hse_inspections' then public.next_code(new.company_id, 'hse_inspections', 'INSP-', 4)
        else public.next_code(new.company_id, 'quality_ncrs', 'NCR-', 4) end;
    end if;
  end if;
  if tg_op = 'INSERT' and tg_table_name in ('hse_incidents', 'quality_ncrs') then
    new.status := 'open';
    new.closed_by := null;
    new.closed_at := null;
  end if;
  if tg_op = 'INSERT' and tg_table_name = 'corrective_actions' then
    new.status := 'open';
    new.done_by := null;
    new.done_at := null;
    if not exists (
      select 1 from public.hse_incidents i where new.source_kind = 'incident' and i.id = new.source_id and i.company_id = new.company_id
      union all
      select 1 from public.hse_inspections s where new.source_kind = 'inspection' and s.id = new.source_id and s.company_id = new.company_id
      union all
      select 1 from public.quality_ncrs n where new.source_kind = 'ncr' and n.id = new.source_id and n.company_id = new.company_id) then
      raise exception 'Record not found.' using errcode = '22023';
    end if;
  end if;
  if tg_table_name = 'corrective_actions' then
    if new.owner_id is not null and (tg_op = 'INSERT' or new.owner_id is distinct from old.owner_id) then
      if not public.is_active_member(new.company_id, new.owner_id) then
        raise exception 'Only active team members can own an action.' using errcode = '22023';
      end if;
    end if;
  end if;
  if tg_table_name = 'hse_inspections' then
    if new.inspected_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
      raise exception 'The inspection cannot be in the future.' using errcode = '22023';
    end if;
  end if;
  if tg_table_name = 'quality_ncrs' then
    if new.raised_on > (now() at time zone 'Africa/Dar_es_Salaam')::date then
      raise exception 'The date cannot be in the future.' using errcode = '22023';
    end if;
  end if;
  if tg_table_name = 'hse_incidents' then
    if new.occurred_at > now() + interval '1 hour' then
      raise exception 'The incident cannot be in the future.' using errcode = '22023';
    end if;
  end if;
  if tg_op = 'UPDATE' and tg_table_name <> 'hse_inspections' then
    if to_jsonb(new) -> 'status' is distinct from to_jsonb(old) -> 'status'
       and coalesce(current_setting('ims.status_change', true), '') <> 'on' then
      raise exception 'Use the buttons to change the status.' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$function$;

-- Import: a column that is missing or empty in the sheet no longer wipes what is already recorded.
CREATE OR REPLACE FUNCTION public.import_master_data(p_company uuid, p_suppliers jsonb, p_clients jsonb, p_products jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r jsonb;
  v_id uuid;
  v_new boolean;
  v_supplier uuid;
  k text;
  c jsonb;
  v_out jsonb := jsonb_build_object(
    'suppliers_added', 0, 'suppliers_updated', 0,
    'clients_added', 0, 'clients_updated', 0,
    'products_added', 0, 'products_updated', 0,
    'unmatched_suppliers', '[]'::jsonb);
begin
  if not public.is_manager(p_company) then
    raise exception 'Only management can import data.' using errcode = '42501';
  end if;

  -- Suppliers first, so products can be linked to them by name.
  for r in select * from jsonb_array_elements(coalesce(p_suppliers, '[]'::jsonb)) loop
    insert into public.suppliers as s (
      company_id, code, name, country, city, contact_person, email, phone, products_supplied, brands,
      currency, payment_terms, incoterms, lead_time_days, minimum_order, tax_no, bank_details_received,
      certificates, notes)
    values (
      p_company, coalesce(r ->> 'code', ''), r ->> 'name', r ->> 'country', r ->> 'city', r ->> 'contact_person',
      r ->> 'email', r ->> 'phone', r ->> 'products_supplied', r ->> 'brands',
      coalesce(r ->> 'currency', (select base_currency from public.companies where id = p_company)), r ->> 'payment_terms', r ->> 'incoterms',
      (r ->> 'lead_time_days')::int, r ->> 'minimum_order', r ->> 'tax_no',
      coalesce((r ->> 'bank_details_received')::boolean, false), r ->> 'certificates', r ->> 'notes')
    on conflict (company_id, code) do update set
      name = excluded.name, country = coalesce(excluded.country, s.country), city = coalesce(excluded.city, s.city),
      contact_person = coalesce(excluded.contact_person, s.contact_person), email = coalesce(excluded.email, s.email), phone = coalesce(excluded.phone, s.phone),
      products_supplied = coalesce(excluded.products_supplied, s.products_supplied), brands = coalesce(excluded.brands, s.brands), currency = case when r ->> 'currency' is not null then excluded.currency else s.currency end,
      payment_terms = coalesce(excluded.payment_terms, s.payment_terms), incoterms = coalesce(excluded.incoterms, s.incoterms),
      lead_time_days = coalesce(excluded.lead_time_days, s.lead_time_days), minimum_order = coalesce(excluded.minimum_order, s.minimum_order),
      tax_no = coalesce(excluded.tax_no, s.tax_no), bank_details_received = case when r ->> 'bank_details_received' is not null then excluded.bank_details_received else s.bank_details_received end,
      certificates = coalesce(excluded.certificates, s.certificates), notes = coalesce(excluded.notes, s.notes), active = true
    returning (xmax = 0) into v_new;
    k := case when v_new then 'suppliers_added' else 'suppliers_updated' end;
    v_out := jsonb_set(v_out, array[k], to_jsonb((v_out ->> k)::int + 1));
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p_clients, '[]'::jsonb)) loop
    insert into public.clients as cl (
      company_id, code, name, industry, tin, vrn, registration_no, address, region, delivery_sites,
      payment_terms, currency, credit_limit, tax_status, vendor_status, notes)
    values (
      p_company, coalesce(r ->> 'code', ''), r ->> 'name', r ->> 'industry', r ->> 'tin', r ->> 'vrn',
      r ->> 'registration_no', r ->> 'address', r ->> 'region', r ->> 'delivery_sites', r ->> 'payment_terms',
      coalesce(r ->> 'currency', (select base_currency from public.companies where id = p_company)), coalesce((r ->> 'credit_limit')::numeric, 0), r ->> 'tax_status',
      r ->> 'vendor_status', r ->> 'notes')
    on conflict (company_id, code) do update set
      name = excluded.name, industry = coalesce(excluded.industry, cl.industry), tin = coalesce(excluded.tin, cl.tin), vrn = coalesce(excluded.vrn, cl.vrn),
      registration_no = coalesce(excluded.registration_no, cl.registration_no), address = coalesce(excluded.address, cl.address), region = coalesce(excluded.region, cl.region),
      delivery_sites = coalesce(excluded.delivery_sites, cl.delivery_sites), payment_terms = coalesce(excluded.payment_terms, cl.payment_terms),
      currency = case when r ->> 'currency' is not null then excluded.currency else cl.currency end, credit_limit = case when r ->> 'credit_limit' is not null then excluded.credit_limit else cl.credit_limit end, tax_status = coalesce(excluded.tax_status, cl.tax_status),
      vendor_status = coalesce(excluded.vendor_status, cl.vendor_status), notes = coalesce(excluded.notes, cl.notes), active = true
    returning id, (xmax = 0) into v_id, v_new;
    k := case when v_new then 'clients_added' else 'clients_updated' end;
    v_out := jsonb_set(v_out, array[k], to_jsonb((v_out ->> k)::int + 1));

    -- Up to three contacts per client: purchasing, finance, technical.
    for c in select * from jsonb_array_elements(coalesce(r -> 'contacts', '[]'::jsonb)) loop
      if coalesce(c ->> 'name', '') = '' and coalesce(c ->> 'email', '') = '' and coalesce(c ->> 'phone', '') = '' then
        continue;
      end if;
      update public.client_contacts
         set name = coalesce(nullif(c ->> 'name', ''), name), email = coalesce(nullif(c ->> 'email', ''), email),
             phone = coalesce(nullif(c ->> 'phone', ''), phone)
       where id = (select id from public.client_contacts
                   where client_id = v_id and kind = c ->> 'kind' order by created_at limit 1);
      if not found then
        insert into public.client_contacts (company_id, client_id, kind, name, email, phone)
        values (p_company, v_id, c ->> 'kind', c ->> 'name', c ->> 'email', c ->> 'phone');
      end if;
    end loop;
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p_products, '[]'::jsonb)) loop
    insert into public.products as p (
      company_id, sku, name, category, subcategory, brand, manufacturer, mfr_part_no, specification, unit,
      pack_size, selling_price, reorder_level, hazardous, un_number, cas_number, shelf_life_months,
      warranty_months, sds_on_file, country_of_origin, notes)
    values (
      p_company, coalesce(r ->> 'sku', ''), r ->> 'name', r ->> 'category', r ->> 'subcategory', r ->> 'brand',
      r ->> 'manufacturer', r ->> 'mfr_part_no', r ->> 'specification', coalesce(r ->> 'unit', 'pcs'),
      r ->> 'pack_size', (r ->> 'selling_price')::numeric, (r ->> 'reorder_level')::numeric,
      coalesce((r ->> 'hazardous')::boolean, false), r ->> 'un_number', r ->> 'cas_number',
      (r ->> 'shelf_life_months')::int, (r ->> 'warranty_months')::int,
      coalesce((r ->> 'sds_on_file')::boolean, false), r ->> 'country_of_origin', r ->> 'notes')
    on conflict (company_id, sku) do update set
      name = excluded.name, category = coalesce(excluded.category, p.category), subcategory = coalesce(excluded.subcategory, p.subcategory),
      brand = coalesce(excluded.brand, p.brand), manufacturer = coalesce(excluded.manufacturer, p.manufacturer), mfr_part_no = coalesce(excluded.mfr_part_no, p.mfr_part_no),
      specification = coalesce(excluded.specification, p.specification), unit = case when r ->> 'unit' is not null then excluded.unit else p.unit end, pack_size = coalesce(excluded.pack_size, p.pack_size),
      selling_price = coalesce(excluded.selling_price, p.selling_price), reorder_level = coalesce(excluded.reorder_level, p.reorder_level),
      hazardous = case when r ->> 'hazardous' is not null then excluded.hazardous else p.hazardous end, un_number = coalesce(excluded.un_number, p.un_number), cas_number = coalesce(excluded.cas_number, p.cas_number),
      shelf_life_months = coalesce(excluded.shelf_life_months, p.shelf_life_months), warranty_months = coalesce(excluded.warranty_months, p.warranty_months),
      sds_on_file = case when r ->> 'sds_on_file' is not null then excluded.sds_on_file else p.sds_on_file end, country_of_origin = coalesce(excluded.country_of_origin, p.country_of_origin),
      notes = coalesce(excluded.notes, p.notes), active = true
    returning id, (xmax = 0) into v_id, v_new;
    k := case when v_new then 'products_added' else 'products_updated' end;
    v_out := jsonb_set(v_out, array[k], to_jsonb((v_out ->> k)::int + 1));

    v_supplier := null;
    if coalesce(r ->> 'main_supplier', '') <> '' then
      select id into v_supplier from public.suppliers
      where company_id = p_company and lower(btrim(name)) = lower(btrim(r ->> 'main_supplier'))
      order by created_at limit 1;
      if v_supplier is null then
        v_out := jsonb_set(v_out, '{unmatched_suppliers}', (v_out -> 'unmatched_suppliers') || to_jsonb(r ->> 'main_supplier'));
      end if;
    end if;
    if v_supplier is not null or r ? 'last_cost' then
      insert into public.product_costs (product_id, company_id, main_supplier_id, last_cost)
      values (v_id, p_company, v_supplier, (r ->> 'last_cost')::numeric)
      on conflict (product_id) do update set
        main_supplier_id = coalesce(excluded.main_supplier_id, public.product_costs.main_supplier_id),
        last_cost = coalesce(excluded.last_cost, public.product_costs.last_cost);
    end if;
  end loop;

  return v_out;
end;
$function$;
CREATE OR REPLACE FUNCTION public.import_opening_stock(p_company uuid, p_rows jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r jsonb;
  v_i int := 0;
  v_ok int := 0;
  v_errors text[] := '{}';
  v_product uuid;
  v_store uuid;
  v_qty numeric;
  v_expiry date;
begin
  if not public.has_role(p_company, array['management', 'warehouse']::public.app_role[]) then
    raise exception 'Only management and warehouse can load stock.' using errcode = '42501';
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'The file has no rows.' using errcode = '22023';
  end if;
  if jsonb_array_length(p_rows) > 5000 then
    raise exception 'Load at most 5,000 rows at a time.' using errcode = '22023';
  end if;

  for r in select * from jsonb_array_elements(p_rows) loop
    v_i := v_i + 1;
    select id into v_product from public.products where company_id = p_company and lower(sku) = lower(btrim(r ->> 'sku'));
    select id into v_store from public.warehouses
     where company_id = p_company and active and lower(code) = lower(coalesce(nullif(btrim(r ->> 'store'), ''), 'MAIN'));
    begin
      v_qty := (r ->> 'quantity')::numeric;
      v_expiry := nullif(btrim(r ->> 'expiry_date'), '')::date;
    exception when others then
      v_qty := null;
      v_errors := v_errors || format('Row %s: quantity or expiry date is not valid', v_i + 1);
      continue;
    end;
    if v_product is null then
      v_errors := v_errors || format('Row %s: no product with SKU "%s"', v_i + 1, r ->> 'sku');
    elsif v_store is null then
      v_errors := v_errors || format('Row %s: no active store with code "%s"', v_i + 1, r ->> 'store');
    elsif v_qty is null or v_qty <= 0 then
      v_errors := v_errors || format('Row %s: quantity must be more than zero', v_i + 1);
    elsif exists (select 1 from public.stock_movements m where m.company_id = p_company and m.product_id = v_product
                     and m.warehouse_id = v_store and m.batch_no = coalesce(btrim(r ->> 'batch_no'), '') and m.note = 'Opening stock'
                     and m.created_at < now()) then
      v_errors := v_errors || format('Row %s: opening stock of "%s" is already loaded (use a stock correction to change it)', v_i + 1, r ->> 'sku');
    else
      insert into public.stock_movements (company_id, product_id, warehouse_id, quantity, kind, batch_no, expiry_date, note)
      values (p_company, v_product, v_store, v_qty, 'adjustment', coalesce(btrim(r ->> 'batch_no'), ''), v_expiry, 'Opening stock');
      v_ok := v_ok + 1;
    end if;
  end loop;

  if array_length(v_errors, 1) > 0 then
    raise exception 'Nothing was loaded. Fix these rows and try again: %',
      array_to_string(v_errors[1:10], '; ') || case when array_length(v_errors, 1) > 10
        then format(' (and %s more)', array_length(v_errors, 1) - 10) else '' end
      using errcode = '22023';
  end if;
  return v_ok;
end;
$function$;

-- Meetings: everyone invited hears about a new time or place, people added later are invited, and a change to a
-- regular meeting also changes the ones already on the calendar.
CREATE OR REPLACE FUNCTION public.meeting_update(p_meeting uuid, p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  m        public.meetings;
  v_tmp    uuid;
  v_new    public.meetings;
  v_people uuid[];
  u        uuid;
begin
  select * into m from public.meetings where id = p_meeting for update;
  if m.id is null or not public.meeting_can_manage(p_meeting) then
    raise exception 'Meeting not found.' using errcode = '42501';
  end if;
  if m.status not in ('planned', 'live') then
    raise exception 'Only a planned meeting can be changed.' using errcode = '22023';
  end if;
  -- Check every value the same way as a new meeting (in a throwaway row, left out of the activity log).
  perform set_config('ims.quiet_audit', 'on', true);
  v_tmp := public.meeting_insert(m.company_id,
             jsonb_build_object('title', m.title, 'kind', m.kind, 'starts_at', m.starts_at, 'minutes', m.minutes, 'place', m.place,
                                'topics', to_jsonb(m.topics), 'chair_id', m.chair_id, 'presenter_id', m.presenter_id,
                                'client_id', m.client_id, 'supplier_id', m.supplier_id, 'open_to_team', m.open_to_team,
                                'record', m.record, 'language', m.language, 'external_link', m.external_link, 'purpose', m.purpose)
             || (p - 'attendees'), null, m.created_by);
  select * into v_new from public.meetings where id = v_tmp;
  delete from public.meetings where id = v_tmp;
  perform set_config('ims.quiet_audit', 'off', true);
  update public.meetings
     set title = v_new.title, purpose = v_new.purpose, kind = v_new.kind, starts_at = v_new.starts_at, minutes = v_new.minutes,
         place = v_new.place, topics = v_new.topics, chair_id = v_new.chair_id, presenter_id = v_new.presenter_id,
         client_id = v_new.client_id, supplier_id = v_new.supplier_id, open_to_team = v_new.open_to_team, record = v_new.record,
         language = v_new.language, external_link = v_new.external_link,
         video_provider = case when v_new.external_link is not null then 'external'
                               when m.video_provider = 'external' then 'jitsi' else m.video_provider end
   where id = p_meeting;
  if jsonb_typeof(p -> 'attendees') = 'array' then
    select coalesce(array_agg(distinct x::uuid), '{}') into v_people
      from jsonb_array_elements_text(p -> 'attendees') x where x ~ '^[0-9a-f-]{36}$';
    -- The organiser, the chair and the presenter always stay on the list.
    v_people := v_people || array_remove(array[v_new.chair_id, v_new.presenter_id, m.created_by], null);
    delete from public.meeting_attendees
     where meeting_id = p_meeting and user_id is not null and not (user_id = any (v_people)) and joined_at is null;
    foreach u in array v_people loop
      continue when not public.is_active_member(m.company_id, u);
      insert into public.meeting_attendees (company_id, meeting_id, user_id, role)
      values (m.company_id, p_meeting, u, 'member')
      on conflict (meeting_id, user_id) where user_id is not null do nothing;
      if found and u <> auth.uid() then
        perform public.notify(m.company_id, u, 'meeting_invited', 'attention', 'Meeting: ' || v_new.title,
          to_char(v_new.starts_at at time zone 'Africa/Dar_es_Salaam', 'Dy DD Mon HH24:MI') || coalesce(' · ' || v_new.place, ''),
          '/meetings/' || p_meeting, 'meeting-inv:' || p_meeting || ':' || u);
      end if;
    end loop;
  end if;
  if m.starts_at is distinct from v_new.starts_at or m.place is distinct from v_new.place then
    for u in select user_id from public.meeting_attendees
              where meeting_id = p_meeting and user_id is not null and user_id <> auth.uid() loop
      perform public.notify(m.company_id, u, 'meeting_invited', 'attention', 'Meeting changed: ' || v_new.title,
        'Now ' || to_char(v_new.starts_at at time zone 'Africa/Dar_es_Salaam', 'Dy DD Mon HH24:MI') || coalesce(' · ' || v_new.place, ''),
        '/meetings/' || p_meeting, 'meeting-moved:' || p_meeting || ':' || u || ':' || extract(epoch from v_new.starts_at)::bigint || ':' || md5(coalesce(v_new.place, '')));
    end loop;
  end if;
  update public.meeting_attendees
     set role = case when user_id = v_new.chair_id then 'chair' when user_id = v_new.presenter_id then 'presenter' else 'member' end
   where meeting_id = p_meeting and user_id is not null;
end;
$function$;
CREATE OR REPLACE FUNCTION public.meeting_save_series(p_company uuid, p_series uuid, p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_id     uuid := p_series;
  v_freq   text := coalesce(nullif(p ->> 'frequency', ''), 'weekly');
  v_aud    text := coalesce(nullif(p ->> 'audience', ''), 'everyone');
  v_mode   text := coalesce(nullif(p ->> 'presenter_mode', ''), 'chosen');
  v_topics text[];
  v_roles  public.app_role[];
  v_people uuid[];
  v_rot    uuid[];
  v_chair  uuid := nullif(p ->> 'chair_id', '')::uuid;
  v_pres   uuid := nullif(p ->> 'presenter_id', '')::uuid;
  v_title  text := btrim(coalesce(p ->> 'title', ''));
  v_start  date := coalesce(nullif(p ->> 'start_date', '')::date, public.meeting_today());
  v_end    date := nullif(p ->> 'end_date', '')::date;
  v_wd     integer := nullif(p ->> 'weekday', '')::integer;
  v_md     integer := nullif(p ->> 'month_day', '')::integer;
  u        uuid;
  v_old    public.meeting_series;
  s        public.meeting_series;
  mt       public.meetings;
begin
  if not public.is_manager(p_company) then
    raise exception 'Only management can set regular meetings.' using errcode = '42501';
  end if;
  if p_series is not null and not exists (select 1 from public.meeting_series where id = p_series and company_id = p_company) then
    raise exception 'Regular meeting not found.' using errcode = '42501';
  end if;
  if char_length(v_title) not between 2 and 160 then
    raise exception 'Give the meeting a title (2 to 160 letters).' using errcode = '22023';
  end if;
  if v_freq not in ('daily', 'weekly', 'fortnightly', 'monthly', 'once') then
    raise exception 'Choose how often the meeting happens.' using errcode = '22023';
  end if;
  if v_freq in ('weekly', 'fortnightly') and (v_wd is null or v_wd not between 0 and 6) then
    raise exception 'Choose the day of the week.' using errcode = '22023';
  end if;
  if v_freq = 'monthly' and (v_md is null or v_md not between 1 and 31) then
    raise exception 'Choose the day of the month (1 to 31).' using errcode = '22023';
  end if;
  if v_aud not in ('everyone', 'roles', 'people') or v_mode not in ('chosen', 'fixed', 'rotate') then
    raise exception 'Unknown choice.' using errcode = '22023';
  end if;
  select coalesce(array_agg(distinct t), '{}') into v_topics
    from jsonb_array_elements_text(case when jsonb_typeof(p -> 'topics') = 'array' then p -> 'topics' else '[]' end) t;
  if not (v_topics <@ public.meeting_topics()) then
    raise exception 'Unknown topic.' using errcode = '22023';
  end if;
  begin
    select coalesce(array_agg(distinct t::public.app_role), '{}') into v_roles
      from jsonb_array_elements_text(case when jsonb_typeof(p -> 'audience_roles') = 'array' then p -> 'audience_roles' else '[]' end) t;
  exception when others then
    raise exception 'Unknown role.' using errcode = '22023';
  end;
  select coalesce(array_agg(x::uuid), '{}') into v_people
    from (select distinct x from jsonb_array_elements_text(case when jsonb_typeof(p -> 'audience_people') = 'array' then p -> 'audience_people' else '[]' end) x
           where x ~ '^[0-9a-f-]{36}$') y;
  select coalesce(array_agg(x::uuid order by n), '{}') into v_rot
    from jsonb_array_elements_text(case when jsonb_typeof(p -> 'rotation') = 'array' then p -> 'rotation' else '[]' end) with ordinality r(x, n)
   where x ~ '^[0-9a-f-]{36}$';
  foreach u in array v_people || v_rot || array_remove(array[v_chair, v_pres], null) loop
    if not public.is_active_member(p_company, u) then
      raise exception 'Only active team members can be chosen.' using errcode = '22023';
    end if;
  end loop;
  if v_aud = 'roles' and cardinality(v_roles) = 0 then
    raise exception 'Choose at least one role.' using errcode = '22023';
  end if;
  if v_aud = 'people' and cardinality(v_people) = 0 then
    raise exception 'Choose at least one person.' using errcode = '22023';
  end if;
  if v_mode = 'fixed' and v_pres is null then
    raise exception 'Choose the presenter.' using errcode = '22023';
  end if;
  if v_mode = 'rotate' and cardinality(v_rot) < 2 then
    raise exception 'Choose at least two people to take turns.' using errcode = '22023';
  end if;
  if v_end is not null and v_end < v_start then
    raise exception 'The end date must be after the start date.' using errcode = '22023';
  end if;
  select * into v_old from public.meeting_series where id = p_series;
  if v_id is null then
    insert into public.meeting_series (company_id, title) values (p_company, v_title) returning id into v_id;
  end if;
  update public.meeting_series
     set title = v_title, purpose = nullif(left(btrim(coalesce(p ->> 'purpose', '')), 1000), ''), frequency = v_freq,
         weekday = case when v_freq in ('weekly', 'fortnightly') then v_wd end,
         month_day = case when v_freq = 'monthly' then v_md end,
         start_date = v_start, end_date = v_end,
         start_time = coalesce(nullif(p ->> 'start_time', '')::time, '09:00'),
         minutes = coalesce(nullif(p ->> 'minutes', '')::integer, 30),
         place = nullif(left(btrim(coalesce(p ->> 'place', '')), 200), ''),
         topics = v_topics, audience = v_aud,
         audience_roles = case when v_aud = 'roles' then v_roles else '{}' end,
         audience_people = case when v_aud = 'people' then v_people else '{}' end,
         chair_id = v_chair, presenter_mode = v_mode,
         presenter_id = case when v_mode = 'fixed' then v_pres end,
         rotation = case when v_mode = 'rotate' then v_rot else '{}' end,
         record = coalesce((p ->> 'record')::boolean, true),
         language = case when p ->> 'language' in ('both', 'sw', 'en') then p ->> 'language' else 'both' end,
         active = coalesce((p ->> 'active')::boolean, true)
   where id = v_id;
  if v_old.id is not null then
    select * into s from public.meeting_series where id = v_id;
    for mt in select * from public.meetings where series_id = v_id and status = 'planned' and starts_at > now() for update loop
      if not public.meeting_series_occurs(s, mt.meeting_date) then
        perform public.meeting_cancel(mt.id, case when s.active then 'The regular meeting moved to another day.' else 'The regular meeting was stopped.' end);
      else
        -- What someone changed on one meeting by hand stays.
        update public.meetings
           set title = case when mt.title = v_old.title then s.title else mt.title end,
               starts_at = case when (mt.starts_at at time zone 'Africa/Dar_es_Salaam')::time = v_old.start_time
                                then (mt.meeting_date + s.start_time) at time zone 'Africa/Dar_es_Salaam' else mt.starts_at end,
               minutes = case when mt.minutes = v_old.minutes then s.minutes else mt.minutes end,
               place = case when mt.place is not distinct from v_old.place then s.place else mt.place end,
               chair_id = case when mt.chair_id is not distinct from v_old.chair_id then s.chair_id else mt.chair_id end
         where id = mt.id;
      end if;
    end loop;
  end if;
  return v_id;
end;
$function$;
