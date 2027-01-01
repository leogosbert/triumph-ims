import { ShowMore } from "@/components/ShowMore";
import { EmptyState } from "@/components/EmptyState";
import { primeLang, tr } from "@/lib/tr";
import Link from "next/link";
import { ListToolbar } from "@/components/ListToolbar";
import { Notice } from "@/components/Notice";
import { getAppContext } from "@/lib/context";
import { INDUSTRIES } from "@/lib/lists";
import { readNotice, type SearchParams } from "@/lib/messages";
import { formatMoney } from "@/lib/money";
import { cleanSearch, listLimit } from "@/lib/records";
import { can } from "@/lib/roles";
import { ListSort } from "@/components/lists/ListSort";
import { SwipeRow } from "@/components/lists/SwipeRow";
import { readSort, sortKeep, sortLinks, type SortOption } from "@/lib/list-view";

export const metadata = { title: "Clients" };

const SORTS: SortOption[] = [
  { key: "name", label: "Name", col: "name", dir: "asc" },
  { key: "code", label: "Client ID", col: "code", dir: "asc" },
  { key: "credit", label: "Credit limit", col: "credit_limit", dir: "desc" },
  { key: "newest", label: "Newest", col: "created_at", dir: "desc" },
];

type Row = {
  id: string;
  code: string;
  name: string;
  industry: string | null;
  region: string | null;
  currency: string;
  credit_limit: number;
  active: boolean;
};

export default async function ClientsPage({ searchParams }: { searchParams: SearchParams }) {
  await primeLang();
  const sp = (await searchParams) ?? {};
  const limit = listLimit(sp);
  const notice = await readNotice(searchParams);
  const q = cleanSearch(typeof sp.q === "string" ? sp.q : "");
  const industry = typeof sp.industry === "string" ? sp.industry : "";
  const archived = sp.archived === "1";
  const { supabase, company, roles } = await getAppContext();
  const sort = readSort(sp, SORTS, "name");
  const canQuote = can(roles, "editSales");

  let query = supabase
    .from("clients")
    .select("id, code, name, industry, region, currency, credit_limit, active", { count: "exact" })
    .eq("company_id", company.id)
    .order(sort.opt.col ?? "name", { ascending: sort.ascending, nullsFirst: false })
    .order("name")
    .limit(limit);
  if (!archived) query = query.eq("active", true);
  if (industry) query = query.eq("industry", industry);
  if (q) query = query.or(`name.ilike.%${q}%,code.ilike.%${q}%,region.ilike.%${q}%,tin.ilike.%${q}%`);
  const { data, count, error } = await query;
  if (error) throw new Error(error.message);
  const rows = (data ?? []) as Row[];

  return (
    <>
      <div className="page-head">
        <h1>{tr("Clients")}</h1>
        <span className="muted small">{count ?? 0}{" "}{tr("found")}</span>
      </div>
      <Notice {...notice} />
      <ListToolbar
        q={q}
        archived={archived}
        filter={{ name: "industry", label: "Industries", value: industry, options: INDUSTRIES }}
        addHref={can(roles, "editClients") ? "/clients/new" : undefined}
        addLabel="New client"
        keep={sortKeep(sort)}
      />
      {rows.length > 1 && <ListSort links={sortLinks("/clients", sp, SORTS, sort)} />}
      {rows.length === 0 ? (
        <EmptyState
          icon={q || industry ? "search" : "clients"}
          text={q || industry ? "No clients match your search." : "No clients yet."}
          action={!q && !industry && can(roles, "editClients") ? { href: "/clients/new", label: "Add your first client" } : undefined}
        >
          {can(roles, "importData") && !q && !industry && (
            <>{tr("Or")}{" "}<Link href="/import">{tr("import them from your spreadsheet")}</Link>.
            </>
          )}
        </EmptyState>
      ) : (
        <ul className="rec-list">
          {rows.map((c) => (
            <SwipeRow
              key={c.id}
              href={`/clients/${c.id}`}
              actions={canQuote && c.active ? [{ label: "Quote", href: `/quotations/new?client=${c.id}`, tone: "pay" }] : []}
            >
              <Link href={`/clients/${c.id}`}>
                <div className="main">
                  <div className="title">
                    {c.name} {!c.active && <span className="badge off">{tr("Archived")}</span>}
                  </div>
                  <div className="sub">
                    {c.code}
                    {c.industry ? ` · ${c.industry}` : ""}
                    {c.region ? ` · ${c.region}` : ""}
                  </div>
                </div>
                <div className="side muted">
                  {c.credit_limit > 0 ? (
                    <>
                      <div className="small">{tr("Credit limit")}</div>
                      {formatMoney(c.credit_limit, "TZS")}
                    </>
                  ) : (
                    c.currency
                  )}
                </div>
              </Link>
            </SwipeRow>
          ))}
        </ul>
      )}
      <ShowMore path="/clients" sp={sp} shown={rows.length} limit={limit} total={count ?? 0} />
    </>
  );
}
