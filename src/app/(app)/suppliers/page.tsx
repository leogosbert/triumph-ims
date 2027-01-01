import { ShowMore } from "@/components/ShowMore";
import { EmptyState } from "@/components/EmptyState";
import { primeLang, tr } from "@/lib/tr";
import Link from "next/link";
import { ListToolbar } from "@/components/ListToolbar";
import { Notice } from "@/components/Notice";
import { getAppContext, noAccess } from "@/lib/context";
import { CURRENCIES } from "@/lib/lists";
import { readNotice, type SearchParams } from "@/lib/messages";
import { cleanSearch, listLimit } from "@/lib/records";
import { can } from "@/lib/roles";
import { ListSort } from "@/components/lists/ListSort";
import { SwipeRow } from "@/components/lists/SwipeRow";
import { readSort, sortKeep, sortLinks, type SortOption } from "@/lib/list-view";

export const metadata = { title: "Suppliers" };

const SORTS: SortOption[] = [
  { key: "name", label: "Name", col: "name", dir: "asc" },
  { key: "code", label: "Supplier ID", col: "code", dir: "asc" },
  { key: "lead", label: "Lead time", col: "lead_time_days", dir: "asc" },
  { key: "newest", label: "Newest", col: "created_at", dir: "desc" },
];

type Row = {
  id: string;
  code: string;
  name: string;
  country: string | null;
  city: string | null;
  brands: string | null;
  currency: string;
  lead_time_days: number | null;
  active: boolean;
  phone: string | null;
};

export default async function SuppliersPage({ searchParams }: { searchParams: SearchParams }) {
  await primeLang();
  const sp = (await searchParams) ?? {};
  const limit = listLimit(sp);
  const notice = await readNotice(searchParams);
  const q = cleanSearch(typeof sp.q === "string" ? sp.q : "");
  const currency = typeof sp.currency === "string" ? sp.currency : "";
  const archived = sp.archived === "1";
  const { supabase, company, roles } = await getAppContext();
  if (!can(roles, "seeSuppliers")) noAccess();
  const sort = readSort(sp, SORTS, "name");

  let query = supabase
    .from("suppliers")
    .select("id, code, name, country, city, brands, currency, lead_time_days, active, phone", { count: "exact" })
    .eq("company_id", company.id)
    .order(sort.opt.col ?? "name", { ascending: sort.ascending, nullsFirst: false })
    .order("name")
    .limit(limit);
  if (!archived) query = query.eq("active", true);
  if (currency) query = query.eq("currency", currency);
  if (q)
    query = query.or(
      `name.ilike.%${q}%,code.ilike.%${q}%,brands.ilike.%${q}%,products_supplied.ilike.%${q}%,country.ilike.%${q}%`,
    );
  const { data, count, error } = await query;
  if (error) throw new Error(error.message);
  const rows = (data ?? []) as Row[];

  return (
    <>
      <div className="page-head">
        <h1>{tr("Suppliers")}</h1>
        <span className="muted small">{count ?? 0}{" "}{tr("found")}</span>
      </div>
      <Notice {...notice} />
      <ListToolbar
        q={q}
        archived={archived}
        filter={{ name: "currency", label: "Currencies", value: currency, options: CURRENCIES }}
        addHref={can(roles, "editSuppliers") ? "/suppliers/new" : undefined}
        addLabel="New supplier"
        keep={sortKeep(sort)}
      />
      {rows.length > 1 && <ListSort links={sortLinks("/suppliers", sp, SORTS, sort)} />}
      {rows.length === 0 ? (
        <EmptyState
          icon={q || currency ? "search" : "purchasing"}
          text={q || currency ? "No suppliers match your search." : "No suppliers yet."}
          action={!q && !currency && can(roles, "editSuppliers") ? { href: "/suppliers/new", label: "Add your first supplier" } : undefined}
        />
      ) : (
        <ul className="rec-list">
          {rows.map((s) => (
            <SwipeRow
              key={s.id}
              href={`/suppliers/${s.id}`}
              actions={s.phone ? [{ label: "Call", href: `tel:${s.phone.replace(/[^\d+]/g, "")}`, tone: "call" }] : []}
            >
              <Link href={`/suppliers/${s.id}`}>
                <div className="main">
                  <div className="title">
                    {s.name} {!s.active && <span className="badge off">{tr("Archived")}</span>}
                  </div>
                  <div className="sub">
                    {s.code}
                    {s.city || s.country ? ` · ${[s.city, s.country].filter(Boolean).join(", ")}` : ""}
                    {s.brands ? ` · ${s.brands}` : ""}
                  </div>
                </div>
                <div className="side muted">
                  {s.currency}
                  {s.lead_time_days !== null && <div className="small">{s.lead_time_days}{" "}{tr("days")}</div>}
                </div>
              </Link>
            </SwipeRow>
          ))}
        </ul>
      )}
      <ShowMore path="/suppliers" sp={sp} shown={rows.length} limit={limit} total={count ?? 0} />
    </>
  );
}
