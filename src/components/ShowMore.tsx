import Link from "next/link";
import { listHref } from "@/lib/list-view";
import { tr } from "@/lib/tr";

/** Under a list that stops at `limit`: says so, and offers the next ones. */
export function ShowMore({ path, sp, shown, limit, total }: { path: string; sp: Record<string, string | string[] | undefined>; shown: number; limit: number; total?: number | null }) {
  if (total == null ? shown < limit : total <= limit) return null;
  return (
    <p className="small muted" style={{ textAlign: "center" }}>
      {tr("Showing the first")} {shown}
      {total != null && (
        <>
          {" "}
          {tr("of")} {total}
        </>
      )}
      .{" "}
      <Link className="btn btn-small" href={listHref(path, sp, { n: String(limit + 200) })} scroll={false}>
        {tr("Show more")}
      </Link>
    </p>
  );
}
