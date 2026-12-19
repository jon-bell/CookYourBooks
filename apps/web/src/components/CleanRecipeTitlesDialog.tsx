import { findRecipeTitleCleanups } from '@cookyourbooks/domain';
import { useMemo, useState } from 'react';

import { useRenameRecipes } from '../data/queries.js';
import type { CollectionRecipeSummary } from '../local/repositories.js';

interface DraftRow {
  readonly id: string;
  readonly currentTitle: string;
  newTitle: string;
  selected: boolean;
}

/**
 * Preview-first bulk recipe title cleanup dialog for a collection.
 * Mirrors native `CleanRecipeTitlesSheet` on iOS/macOS.
 */
export function CleanRecipeTitlesDialog({
  open,
  onClose,
  collectionId,
  collectionTitle,
  recipes,
}: {
  open: boolean;
  onClose: () => void;
  collectionId: string;
  collectionTitle: string;
  recipes: readonly CollectionRecipeSummary[];
}) {
  if (!open) return null;
  return (
    <CleanRecipeTitlesDialogBody
      onClose={onClose}
      collectionId={collectionId}
      collectionTitle={collectionTitle}
      recipes={recipes}
    />
  );
}

function CleanRecipeTitlesDialogBody({
  onClose,
  collectionId,
  collectionTitle,
  recipes,
}: {
  onClose: () => void;
  collectionId: string;
  collectionTitle: string;
  recipes: readonly CollectionRecipeSummary[];
}) {
  const proposals = useMemo(() => findRecipeTitleCleanups(recipes), [recipes]);
  const [drafts, setDrafts] = useState<DraftRow[]>(() =>
    proposals.map((p) => ({
      id: p.id,
      currentTitle: p.currentTitle,
      newTitle: p.suggestedTitle,
      selected: true,
    })),
  );
  const [error, setError] = useState<string | null>(null);
  const renameRecipes = useRenameRecipes(collectionId);

  const selectedCount = drafts.filter((d) => d.selected).length;
  const applicable = drafts.flatMap((d) => {
    if (!d.selected) return [];
    const trimmed = d.newTitle.trim();
    if (!trimmed || trimmed === d.currentTitle) return [];
    return [{ id: d.id, title: trimmed }];
  });

  async function apply() {
    if (applicable.length === 0 || renameRecipes.isPending) return;
    setError(null);
    try {
      await renameRecipes.mutateAsync(applicable);
      onClose();
    } catch (e) {
      setError((e as Error).message || 'Could not update recipe titles.');
    }
  }

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label="Clean up recipe titles"
      className="fixed inset-0 z-50 flex items-center justify-center bg-stone-900/50 p-4"
      onClick={() => !renameRecipes.isPending && onClose()}
    >
      <div
        className="flex max-h-[85dvh] w-full max-w-2xl flex-col rounded-lg bg-white p-5 shadow-lg dark:bg-stone-900"
        onClick={(e) => e.stopPropagation()}
      >
        <h2 className="text-lg font-semibold text-stone-900 dark:text-stone-100">
          Clean up recipe titles
        </h2>

        {drafts.length === 0 ? (
          <>
            <p className="mt-2 text-sm text-stone-600 dark:text-stone-400">
              All recipe titles in “{collectionTitle}” already look clean.
            </p>
            <div className="mt-4 flex justify-end">
              <button
                type="button"
                onClick={onClose}
                className="rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white hover:bg-stone-800 dark:bg-stone-100 dark:text-stone-900 dark:hover:bg-stone-200"
              >
                Done
              </button>
            </div>
          </>
        ) : (
          <>
            <p className="mt-1 text-sm text-stone-600 dark:text-stone-400">
              Fixes whitespace, stray trailing punctuation, and ALL-CAPS or all-lowercase titles.
              Review or edit any title below before applying.
            </p>

            <div className="mt-3 flex items-center justify-between text-xs text-stone-500 dark:text-stone-400">
              <span>
                {selectedCount} of {drafts.length} selected
              </span>
              <div className="flex gap-3">
                <button
                  type="button"
                  disabled={selectedCount === drafts.length || renameRecipes.isPending}
                  onClick={() => setDrafts((cur) => cur.map((d) => ({ ...d, selected: true })))}
                  className="underline disabled:opacity-40"
                >
                  Select all
                </button>
                <button
                  type="button"
                  disabled={selectedCount === 0 || renameRecipes.isPending}
                  onClick={() => setDrafts((cur) => cur.map((d) => ({ ...d, selected: false })))}
                  className="underline disabled:opacity-40"
                >
                  Select none
                </button>
              </div>
            </div>

            {error && (
              <p className="mt-2 rounded border border-red-300 bg-red-50 px-3 py-2 text-xs text-red-700 dark:border-red-800 dark:bg-red-950/40 dark:text-red-300">
                {error}
              </p>
            )}

            <ul className="mt-2 flex-1 space-y-2 overflow-y-auto pr-1">
              {drafts.map((row) => (
                <li
                  key={row.id}
                  className="flex items-start gap-3 rounded-md border border-stone-200 p-2.5 dark:border-stone-700"
                >
                  <input
                    type="checkbox"
                    checked={row.selected}
                    disabled={renameRecipes.isPending}
                    aria-label={`Select ${row.currentTitle}`}
                    onChange={(e) => {
                      const checked = e.target.checked;
                      setDrafts((cur) =>
                        cur.map((d) => (d.id === row.id ? { ...d, selected: checked } : d)),
                      );
                    }}
                    className="mt-1"
                  />
                  <div className="min-w-0 flex-1 space-y-1">
                    <div className="truncate text-xs text-stone-500 line-through dark:text-stone-400">
                      {row.currentTitle}
                    </div>
                    <input
                      type="text"
                      value={row.newTitle}
                      disabled={!row.selected || renameRecipes.isPending}
                      aria-label={`New title for ${row.currentTitle}`}
                      onChange={(e) => {
                        const value = e.target.value;
                        setDrafts((cur) =>
                          cur.map((d) => (d.id === row.id ? { ...d, newTitle: value } : d)),
                        );
                      }}
                      className="w-full rounded border border-stone-300 bg-white px-2 py-1 text-sm text-stone-900 disabled:opacity-50 dark:border-stone-600 dark:bg-stone-950 dark:text-stone-100"
                    />
                  </div>
                </li>
              ))}
            </ul>

            <div className="mt-4 flex items-center justify-end gap-2">
              <button
                type="button"
                disabled={renameRecipes.isPending}
                onClick={onClose}
                className="rounded-md px-3 py-1.5 text-sm text-stone-600 hover:bg-stone-100 disabled:opacity-50 dark:text-stone-300 dark:hover:bg-stone-800"
              >
                Cancel
              </button>
              <button
                type="button"
                disabled={applicable.length === 0 || renameRecipes.isPending}
                onClick={() => void apply()}
                className="rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white hover:bg-stone-800 disabled:opacity-50 dark:bg-stone-100 dark:text-stone-900 dark:hover:bg-stone-200"
              >
                {renameRecipes.isPending
                  ? 'Updating…'
                  : `Update ${applicable.length} ${applicable.length === 1 ? 'title' : 'titles'}`}
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
}
