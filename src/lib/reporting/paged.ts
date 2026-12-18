/**
 * Reads every row of a query one page at a time.
 *
 * PostgREST caps a single response (1,000 rows on our server), and a capped
 * read looks exactly like a complete one. The ledger read used to be one
 * request, so past the cap every figure built on it would have undercounted
 * without an error. `fetchPage` must use a stable order.
 */
export const LEDGER_PAGE = 1000;

export async function readAllPages<T>(
  fetchPage: (from: number, to: number) => PromiseLike<{ data: T[] | null; error: { message: string } | null }>,
  pageSize = LEDGER_PAGE,
): Promise<T[]> {
  const out: T[] = [];
  for (let from = 0; ; from += pageSize) {
    const result = await fetchPage(from, from + pageSize - 1);
    if (result.error) throw new Error(result.error.message);
    const rows = result.data ?? [];
    out.push(...rows);
    if (rows.length < pageSize) return out;
  }
}
