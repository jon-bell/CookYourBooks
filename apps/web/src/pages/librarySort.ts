/** `recent` is the query's native order (filled first, then updated_at). */
export type LibrarySortMode = 'recent' | 'name' | 'made';

export function isLibrarySortMode(v: string): v is LibrarySortMode {
  return v === 'recent' || v === 'name' || v === 'made';
}

/**
 * Stably partitions collections into non-empty (`recipeCount > 0`) and empty
 * (`recipeCount === 0`) groups, preserving relative order within each group.
 */
export function partitionEmptyCollections<T extends { readonly recipeCount: number }>(
  items: readonly T[],
): { nonEmpty: T[]; empty: T[] } {
  const nonEmpty: T[] = [];
  const empty: T[] = [];
  for (const item of items) {
    if (item.recipeCount === 0) {
      empty.push(item);
    } else {
      nonEmpty.push(item);
    }
  }
  return { nonEmpty, empty };
}

/**
 * Sorts library collections by the chosen mode while always grouping empty
 * collections (`recipeCount === 0`) at the bottom, preserving the active sort
 * order within both the non-empty and empty groups.
 */
export function sortLibraryCollections<
  T extends {
    readonly title: string;
    readonly recipeCount: number;
    readonly lastMadeAt?: string | null;
  },
>(items: readonly T[], sortMode: LibrarySortMode): T[] {
  let ordered: T[];
  if (sortMode === 'name') {
    ordered = [...items].sort((a, b) =>
      a.title.localeCompare(b.title, undefined, { sensitivity: 'base' }),
    );
  } else if (sortMode === 'made') {
    ordered = [...items].sort((a, b) => {
      const da = a.lastMadeAt ?? '';
      const db = b.lastMadeAt ?? '';
      if (da !== db) return da < db ? 1 : -1;
      return a.title.localeCompare(b.title, undefined, { sensitivity: 'base' });
    });
  } else {
    ordered = [...items];
  }
  const { nonEmpty, empty } = partitionEmptyCollections(ordered);
  return [...nonEmpty, ...empty];
}
