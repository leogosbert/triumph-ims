import { ShowMore } from "@/components/ShowMore";
import { EmptyState } from "@/components/EmptyState";
import { primeLang, tr } from "@/lib/tr";
import Link from "next/link";
import { ListToolbar } from "@/components/ListToolbar";
import { Notice } from "@/components/Notice";
import { getAppContext } from "@/lib/context";
import { CATEGORIES } from "@/lib/lists";
import { readNotice, type SearchParams } from "@/lib/messages";
import { formatMoney, marginPercent } from "@/lib/money";
import { cleanSearch, listLimit } from "@/lib/records";
import { can } from "@/lib/roles";
import { ListSort } from "@/components/lists/ListSort";
import { readSort, sortKeep, sortLinks, type SortOption } from "@/lib/list-view";

export const metadata = { title: "Products" };

const SORTS: SortOption[] = [
  { key: "name", label: "Name", col: "name", dir: "asc" },
  { key: "sku", label: "SKU", col: "sku", dir: "asc" },
  { key: "price", label: "Price", col: "selling_price", dir: "desc" },
  { key: "newest", label: "Newest", col: "created_at", dir: "desc" },
];

type Row = {
  id: string;
  sku: string;
  name: string;
  category: string | null;
  brand: string | null;
  mfr_part_no: string | null;
  unit: string;
  pack_size: string | null;
  selling_price: number | null;
  hazardous: boolean;
  active: boolean;
};

export default async function ProductsPage({ searchParams }: { searchParams: SearchParams }) {
  await primeLang();
  const sp = (await searchParams) ?? {};
  const limit = listLimit(sp);
  const notice = await readNotice(searchParams);
  const q = cleanSearch(typeof sp.q === "string" ? sp.q : "");
  const category = typeof sp.category === "string" ? sp.category : "";
  const archived = sp.archived === "1";
  const { supabase, company, roles, features } = await getAppContext();
  const showCosts = can(roles, "seeCosts");
  const sort = readSort(sp, SORTS, "name");

  let query = supabase
    .from("products")
    .select("id, sku, name, category, brand, mfr_part_no, unit, pack_size, selling_price, hazardous, active", {
      count: "exact",
    })
    .eq("company_id", company.id)
    .order(sort.opt.col ?? "name", { ascending: sort.ascending, nullsFirst: false })
    .order("name")
    .limit(limit);
  if (!archived) query = query.eq("active", true);
  if (category) query = query.eq("category", category);
  if (q)
    query = query.or(
      `name.ilike.%${q}%,sku.ilike.%${q}%,brand.ilike.%${q}%,mfr_part_no.ilike.%${q}%,specification.ilike.%${q}%`,
    );
  const { data, count, error } = await query;
  if (error) throw new Error(error.message);
  const rows = (data ?? []) as Row[];

  const costs = new Map<string, number | null>();
  if (showCosts && rows.length) {
    const { data: costData } = await supabase
      .from("product_costs")
      .select("product_id, last_cost")
      .in(
        "product_id",
        rows.map((r) => r.id),
      );
    for (const c of (costData ?? []) as { product_id: string; last_cost: number | null }[]) {
      costs.set(c.product_id, c.last_cost);
    }
  }

  return (
    <>
      <div className="page-head">
        <h1>{tr("Products")}</h1>
        <span className="muted small">{count ?? 0}{" "}{tr("found")}</span>
      </div>
      {features.ready && features.list.some((f) => f.key === "online_catalogue" && f.enabled) && (
        <p className="small" style={{ margin: "0 0 8px" }}>
          <Link href="/catalogue">{tr("Online catalogue: choose what buyers see and share the link")}</Link>
        </p>
      )}
      <Notice {...notice} />
      <ListToolbar
        q={q}
        archived={archived}
        filter={{ name: "category", label: "Categories", value: category, options: CATEGORIES }}
        addHref={can(roles, "editProducts") ? "/products/new" : undefined}
        scan
        addLabel="New product"
        keep={sortKeep(sort)}
      />
      {rows.length > 1 && <ListSort links={sortLinks("/products", sp, SORTS, sort)} />}
      {rows.length === 0 ? (
        <EmptyState
          icon={q || category ? "search" : "products"}
          text={q || category ? "No products match your search." : "No products yet."}
          action={!q && !category && can(roles, "editProducts") ? { href: "/products/new", label: "Add your first product" } : undefined}
        >
          {can(roles, "importData") && !q && !category && (
            <>{tr("Or")}{" "}<Link href="/import">{tr("import them from your spreadsheet")}</Link>.
            </>
          )}
        </EmptyState>
      ) : (
        <ul className="rec-list">
          {rows.map((p) => {
            const m = marginPercent(p.selling_price, costs.get(p.id));
            return (
              <li key={p.id}>
                <Link href={`/products/${p.id}`}>
                  <div className="main">
                    <div className="title">
                      {p.name} {p.hazardous && <span className="badge warn">{tr("Hazardous")}</span>}{" "}
                      {!p.active && <span className="badge off">{tr("Archived")}</span>}
                    </div>
                    <div className="sub">
                      {p.sku}
                      {p.brand ? ` · ${p.brand}` : ""}
                      {p.mfr_part_no ? ` · ${p.mfr_part_no}` : ""}
                      {p.category ? ` · ${p.category}` : ""}
                    </div>
                  </div>
                  <div className="side">
                    {formatMoney(p.selling_price, company.base_currency)}
                    <div className="small muted">{tr("per")}{" "}{p.unit}
                      {p.pack_size ? ` (${p.pack_size})` : ""}
                    </div>
                    {showCosts && m !== null && (
                      <div className={`small ${m < 12 ? "text-warn" : "muted"}`}>{m.toFixed(1)}{tr("% margin")}</div>
                    )}
                  </div>
                </Link>
              </li>
            );
          })}
        </ul>
      )}
      <ShowMore path="/products" sp={sp} shown={rows.length} limit={limit} total={count ?? 0} />
    </>
  );
}
