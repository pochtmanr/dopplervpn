import { describe, expect, it } from "vitest";
import { MemoryReportingStore } from "./memory-store";
import { MoneyBook } from "./money";
import { readAllPages } from "./paged";
import { summarizeProduction } from "./summarize";
import type { Observation } from "./types";

function server(total: number, cap: number) {
  const rows = Array.from({ length: total }, (_, i) => i);
  const calls: Array<[number, number]> = [];
  return {
    calls,
    page: async (from: number, to: number) => {
      calls.push([from, to]);
      // Like PostgREST: never more than `cap` rows, whatever the range asks for.
      return { data: rows.slice(from, Math.min(to + 1, from + cap)), error: null };
    },
  };
}

describe("readAllPages", () => {
  it("reads past the server's row cap", async () => {
    const db = server(2500, 1000);
    const rows = await readAllPages(db.page, 1000);
    expect(rows).toHaveLength(2500);
    expect(rows[2499]).toBe(2499);
    expect(db.calls).toEqual([[0, 999], [1000, 1999], [2000, 2999]]);
  });

  it("asks once more when the last page is exactly full", async () => {
    const db = server(2000, 1000);
    expect(await readAllPages(db.page, 1000)).toHaveLength(2000);
    expect(db.calls).toHaveLength(3);
  });

  it("returns nothing for an empty table and throws on an error", async () => {
    expect(await readAllPages(server(0, 1000).page)).toEqual([]);
    await expect(readAllPages(async () => ({ data: null, error: { message: "boom" } }))).rejects.toThrow("boom");
  });
});

function sale(id: string, amount: string): Observation {
  return {
    sourceSystem: "invoice",
    transportId: `invoice.${id}`,
    environment: "production",
    externalObjectId: id,
    economicTransactionId: `econ.invoice.${id}`,
    eventKind: "sale",
    occurredAt: "2026-09-10T12:00:00Z",
    sourceAccountId: "revolut.unspecified",
    amount,
    currency: "USD",
    crypto: null,
    tax: null,
    fee: null,
    parentExternalObjectId: null,
    targetRecordId: null,
    aliasIds: [`invoice.${id}`],
    attribution: null,
    productId: "pro",
    processor: "revolut",
    store: "web",
    channel: "web",
    fx: null,
    amountReason: null,
    postingRole: null,
    feeComponentId: null,
  };
}

describe("live snapshot", () => {
  it("answers a page view without storing a snapshot", async () => {
    const store = new MemoryReportingStore();
    store.clock = () => new Date("2026-09-28T12:00:00Z");
    await store.apply(sale("a1", "10.00"));
    const created: string[] = [];
    const original = store.createSnapshot.bind(store);
    store.createSnapshot = async (now) => {
      const snap = await original(now);
      created.push(snap.snapshotId);
      return snap;
    };

    const live = await new MoneyBook(store).snapshot({
      from: "2026-09-01T00:00:00Z",
      to: "2026-10-01T00:00:00Z",
      basis: "purchase",
      ephemeral: true,
    });
    expect(created).toEqual([]);
    expect(live.snapshot_id.startsWith("live.")).toBe(true);
    expect(await store.getSnapshot(live.snapshot_id)).toBeNull();
    expect(live.native[0].metrics.gross_customer_sales.amount).toBe("10.00");

    // Without the flag nothing changes: a stored, re-askable snapshot.
    const stored = await summarizeProduction(store, { from: "2026-09-01T00:00:00Z", to: "2026-10-01T00:00:00Z", now: store.clock() });
    expect(created).toHaveLength(1);
    expect(await store.getSnapshot(stored.snapshot_id)).not.toBeNull();
  });
});
