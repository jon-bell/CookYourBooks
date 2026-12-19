import { useMemo, useState } from 'react';

import { useRecipeSearch } from '../data/queries.js';

interface Props {
  title?: string;
  initialSelectedIds: readonly string[];
  confirmLabel?: string;
  onConfirm: (selectedIds: string[]) => void;
  onClose: () => void;
}

export function RecipeMultiPickerDialog({
  title = 'Select recipes for Multicook',
  initialSelectedIds,
  confirmLabel,
  onConfirm,
  onClose,
}: Props) {
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState<Set<string>>(() => new Set(initialSelectedIds));
  const { data: hits = [], isLoading } = useRecipeSearch(query.trim());

  const visibleHits = useMemo(() => hits.filter((h) => !h.isPlaceholder), [hits]);

  function toggle(id: string) {
    setSelected((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  }

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
      role="dialog"
      aria-modal="true"
      aria-label={title}
    >
      <div className="flex max-h-[85vh] w-full max-w-lg flex-col rounded-xl bg-white dark:bg-stone-900 shadow-xl ring-1 ring-stone-200 dark:ring-stone-700">
        <div className="flex items-center justify-between border-b border-stone-200 dark:border-stone-700 px-4 py-3">
          <h2 className="text-base font-semibold">{title}</h2>
          <button
            type="button"
            onClick={onClose}
            className="text-sm text-stone-500 hover:text-stone-900 dark:hover:text-stone-100"
          >
            Cancel
          </button>
        </div>

        <div className="border-b border-stone-200 dark:border-stone-700 p-3">
          <input
            type="search"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="Search recipes by title or ingredient…"
            autoFocus
            className="w-full rounded-md border border-stone-300 dark:border-stone-600 bg-transparent px-3 py-2 text-sm focus:border-amber-500 focus:outline-none"
          />
        </div>

        <div className="flex-1 overflow-y-auto p-2">
          {isLoading ? (
            <p className="p-4 text-center text-sm text-stone-500">Loading recipes…</p>
          ) : visibleHits.length === 0 ? (
            <p className="p-4 text-center text-sm text-stone-500">No matching recipes found.</p>
          ) : (
            <ul className="space-y-1">
              {visibleHits.map((hit) => {
                const isChecked = selected.has(hit.recipeId);
                return (
                  <li key={hit.recipeId}>
                    <button
                      type="button"
                      onClick={() => toggle(hit.recipeId)}
                      className={`flex w-full items-center gap-3 rounded-lg px-3 py-2 text-left text-sm transition ${
                        isChecked
                          ? 'bg-amber-50 dark:bg-amber-950/40 ring-1 ring-amber-300 dark:ring-amber-800'
                          : 'hover:bg-stone-100 dark:hover:bg-stone-800'
                      }`}
                    >
                      <input
                        type="checkbox"
                        checked={isChecked}
                        readOnly
                        tabIndex={-1}
                        className="h-4 w-4 shrink-0 accent-amber-600"
                      />
                      <div className="min-w-0 flex-1">
                        <div className="truncate font-medium">{hit.recipeTitle}</div>
                        <div className="truncate text-xs text-stone-500 dark:text-stone-400">
                          {hit.collectionTitle}
                        </div>
                      </div>
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
        </div>

        <div className="flex items-center justify-between border-t border-stone-200 dark:border-stone-700 px-4 py-3">
          <span className="text-xs text-stone-500">
            {selected.size} {selected.size === 1 ? 'recipe' : 'recipes'} selected
          </span>
          <div className="flex items-center gap-2">
            {selected.size > 0 && (
              <button
                type="button"
                onClick={() => setSelected(new Set())}
                className="rounded-md px-2.5 py-1.5 text-xs text-stone-600 hover:bg-stone-100 dark:text-stone-300 dark:hover:bg-stone-800"
              >
                Clear
              </button>
            )}
            <button
              type="button"
              onClick={() => onConfirm([...selected])}
              disabled={selected.size === 0}
              className="rounded-md bg-amber-600 px-4 py-1.5 text-sm font-medium text-white hover:bg-amber-700 disabled:opacity-40"
            >
              {confirmLabel ?? `Use ${selected.size} ${selected.size === 1 ? 'recipe' : 'recipes'}`}
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
