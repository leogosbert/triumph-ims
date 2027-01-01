import { primeLang, tr } from "@/lib/tr";
import Link from "next/link";
import { getAppContext, stage13Ready, noAccess } from "@/lib/context";
import { methodLabel, monthRange, n } from "@/lib/finance";
import { formatDate } from "@/lib/format";
import { type SearchParams } from "@/lib/messages";
import { formatMoney } from "@/lib/money";
import { can } from "@/lib/roles";
import { BackLink } from "@/components/BackLink";
import { ListSort } from "@/components/lists/ListSort";
import { readSort, sortLinks, sortRows, type SortOption } from "@/lib/list-view";

export const metadata = { title: "Payments received" };

const SORTS: SortOption[] = [
  { key: "date", label: "Date", col: "received_on", dir: "desc" },
  { key: "amount", label: "Amount", col: "amount", dir: "desc" },
  { key: "client", label: "Client", dir: "asc" },
  { key: "method", label: "Method", col: "method", dir: "asc" },
];

type Row = {
  id: string;
  number: string;
  received_on: string;
  amount: number;
  currency: string;
  exchange_rate: number;
  method: string;
  provider?: string | null;
  reference: string | null;
  voided_at: string | null;
  client: { name: string } | null;
  invoice: { id: string; number: string } | null;
};

export default async function PaymentsPage({ searchParams }: { searchParams: SearchParams }) {
  await primeLang();
  const sp = (await searchParams) ?? {};
  const m = monthRange(typeof sp.m === "string" ? sp.m : null);
  const { supabase, company, roles } = await getAppContext();
  if (!can(roles, "seeInvoices")) noAccess();
  const sort = readSort(sp, SORTS, "date");

  const { data, error } = await supabase
    .from("payments")
    .select(`id, number, received_on, amount, currency, exchange_rate, method, reference, voided_at, client:clients(name), invoice:invoices(id, number)${stage13Ready(company) ? ", provider" : ""}`)
    .eq("company_id", company.id)
    .gte("received_on", m.start)
    .lt("received_on", m.next)
    .order(sort.opt.col ?? "received_on", { ascending: sort.opt.col ? sort.ascending : false })
    .order("received_on", { ascending: false })
    .limit(5000);
  if (error) throw new Error(error.message);
  const loaded = (data ?? []) as unknown as Row[];
  const rows = sort.key === "client" ? sortRows(loaded, (r) => r.client?.name, sort.dir) : loaded;
  const money = rows.filter((r) => !r.voided_at && r.method !== "credit_note"); // a credit note lowers the debt, no money came in
  const total = money.reduce((s, r) => s + n(r.amount) * n(r.exchange_rate), 0);

  return (
    <>
      <BackLink href="/finance" label="Finance" />
      <h1>{tr("Payments received")}</h1>
      <nav className="tabs-row" aria-label={tr("Month")}>
        <Link href={`/payments?m=${m.prev}`}>{tr("← Earlier")}</Link>
        <Link href={`/payments?m=${m.month}`} aria-current="page">
          {tr(String(m.label ?? ""))}
        </Link>
        {!m.isCurrent && <Link href={`/payments?m=${m.after}`}>{tr("Later →")}</Link>}
      </nav>
      <div className="stat-grid">
        <div className="stat">
          <div className="n">{formatMoney(total, company.base_currency)}</div>
          <div className="l">{tr("Collected in")}{" "}{tr(String(m.label ?? ""))}</div>
        </div>
        <div className="stat">
          <div className="n">{money.length}</div>
          <div className="l">{tr("Payments")}</div>
        </div>
      </div>
      {rows.length > 1 && <ListSort links={sortLinks("/payments", sp, SORTS, sort)} />}
      {rows.length === 0 ? (
        <p className="card muted">{tr("No payments recorded in")}{" "}{tr(String(m.label ?? ""))}{tr(". Record payments on the invoice they pay.")}</p>
      ) : (
        <ul className="rec-list">
          {rows.map((r) => (
            <li key={r.id}>
              <Link href={r.invoice ? `/invoices/${r.invoice.id}#payments` : "#"}>
                <div className="main">
                  <div className="title" style={r.voided_at ? { textDecoration: "line-through" } : undefined}>
                    {r.client?.name}
                  </div>
                  <div className="sub">
                    {formatDate(r.received_on)} · {r.number} · {r.invoice?.number} · {tr(methodLabel(r.method, r.provider))}
                    {r.reference ? ` · ${r.reference}` : ""}
                    {r.voided_at ? tr(" · voided") : ""}
                  </div>
                </div>
                <div className="side">{formatMoney(r.amount, r.currency)}</div>
              </Link>
            </li>
          ))}
        </ul>
      )}
    </>
  );
}
