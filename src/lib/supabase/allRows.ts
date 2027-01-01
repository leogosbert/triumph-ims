/**
 * The database service hands out at most 1,000 rows per request, whatever `.limit()` asks for. A list asking
 * for 5,000 would be cut at 1,000 without a word, and every total on the screen would be too low. This reads
 * the following pages too, until the limit asked for (or SAFETY rows when none was given).
 */
const CAP = 1000;
const SAFETY = 50_000;

/** Views and tables without an `id` column: what keeps their rows in one order from page to page. */
const TIE: Record<string, string> = {
  stock_on_hand: "product_id,warehouse_id,batch_no,expiry_date",
  invoice_profit: "invoice_id",
  app_secrets: "name",
  assistant_usage: "company_id,user_id,day",
  catalogue_documents: "document_id",
  catalogue_products: "product_id",
  catalogue_settings: "company_id",
  code_counters: "company_id,kind",
  company_backup_data: "backup_id",
  company_backup_state: "company_id",
  company_billing: "company_id",
  company_features: "company_id,feature_key",
  company_growth_state: "company_id",
  company_profiles: "company_id",
  compliance_catalogue: "code",
  employee_pay: "employee_id",
  feature_categories: "name",
  features: "key",
  fiscal_secrets: "company_id",
  fiscal_settings: "company_id",
  fixed_asset_depreciation: "asset_id,month",
  inbox_settings: "company_id",
  invoice_costs: "invoice_line_id",
  known_devices: "user_id,device_key",
  meeting_portal: "company_id",
  meeting_settings: "company_id",
  meeting_texts: "meeting_id",
  notification_settings: "user_id",
  order_stage_owners: "quotation_id,stage",
  pay_settings: "company_id",
  payroll_settings: "company_id",
  platform_admins: "user_id",
  platform_notification_reads: "user_id,notification_id",
  portal_threads: "portal_user_id",
  price_items: "key",
  product_costs: "product_id",
  quotation_margins: "quotation_id",
  recommendation_rules: "key",
  reminder_settings: "company_id",
  team_rates: "company_id,user_id",
  tender_alert_settings: "company_id",
};

export async function fetchAllRows(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  const method = (init?.method ?? "GET").toUpperCase();
  const href = typeof input === "string" ? input : input instanceof URL ? input.href : null;
  if (method !== "GET" || !href || !/\/rest\/v1\/[a-z0-9_]+(\?|$)/.test(href)) return fetch(input, init);
  const url = new URL(href);
  const headers = new Headers(init?.headers);
  const limit = url.searchParams.has("limit") ? Number(url.searchParams.get("limit")) : SAFETY;
  const accept = headers.get("accept") ?? "";
  if (limit <= CAP || url.searchParams.has("offset") || accept.includes("vnd.pgrst.object") || headers.has("range")) return fetch(input, init);

  const first = await fetch(input, init);
  if (!first.ok) return first;
  const body = await first.clone().text();
  let rows: unknown;
  try {
    rows = JSON.parse(body);
  } catch {
    return first;
  }
  if (!Array.isArray(rows) || rows.length === 0 || rows.length % CAP !== 0 || rows.length >= limit) return first;

  // More rows than one page: read them all again from the start, in an order that cannot change between pages.
  const table = url.pathname.split("/").pop() ?? "";
  const tie = table in TIE ? TIE[table] : "id";
  const order = [url.searchParams.get("order"), tie].filter(Boolean).join(",");
  if (order) url.searchParams.set("order", order);
  const all: unknown[] = [];
  while (all.length < limit) {
    const want = Math.min(CAP, limit - all.length);
    url.searchParams.set("limit", String(want));
    url.searchParams.set("offset", String(all.length));
    const res = await fetch(url.href, init);
    if (!res.ok) return res; // the screen shows the error instead of a wrong total
    const page = (await res.json()) as unknown[];
    all.push(...page);
    if (page.length < want) break;
  }
  const out = new Headers(first.headers);
  for (const h of ["content-length", "content-encoding", "transfer-encoding"]) out.delete(h);
  return new Response(JSON.stringify(all), { status: 200, headers: out });
}
