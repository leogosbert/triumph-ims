import assert from "node:assert/strict";
import http from "node:http";
import type { AddressInfo } from "node:net";
import test from "node:test";
import { fetchAllRows } from "../src/lib/supabase/allRows";

/** A stand-in for the database service: never more than 1,000 rows per request, like the real one. */
async function withRows(total: number, run: (url: string, requests: () => number) => Promise<void>) {
  let requests = 0;
  const server = http.createServer((req, res) => {
    requests += 1;
    const u = new URL(req.url ?? "/", "http://x");
    const from = Number(u.searchParams.get("offset") ?? 0);
    const size = Math.max(0, Math.min(1000, Number(u.searchParams.get("limit") ?? 1000), total - from));
    res.setHeader("content-type", "application/json");
    res.end(JSON.stringify(Array.from({ length: size }, (_, i) => ({ id: from + i }))));
  });
  await new Promise<void>((done) => server.listen(0, done));
  try {
    await run(`http://localhost:${(server.address() as AddressInfo).port}/rest/v1/invoices?select=id`, () => requests);
  } finally {
    server.close();
  }
}

const rowsOf = async (url: string) => ((await (await fetchAllRows(url)).json()) as { id: number }[]).map((r) => r.id);

test("a list longer than 1,000 rows is read whole, each row once", () =>
  withRows(2350, async (url) => {
    const ids = await rowsOf(`${url}&limit=5000`);
    assert.equal(ids.length, 2350);
    assert.equal(new Set(ids).size, 2350);
  }));

test("the limit asked for is kept", () => withRows(7000, async (url) => assert.equal((await rowsOf(`${url}&limit=5000`)).length, 5000)));

test("a short list costs one request", () =>
  withRows(300, async (url, requests) => {
    assert.equal((await rowsOf(url)).length, 300);
    assert.equal(requests(), 1);
  }));

test("a page asked for by its place is left alone", () => withRows(2350, async (url) => assert.equal((await rowsOf(`${url}&offset=0&limit=1000`)).length, 1000)));
