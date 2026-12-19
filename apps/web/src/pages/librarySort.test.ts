import { describe, expect, it } from 'vitest';

import { partitionEmptyCollections, sortLibraryCollections } from './librarySort.js';

interface FakeCollection {
  id: string;
  title: string;
  recipeCount: number;
  filledRecipeCount: number;
  lastMadeAt?: string | null;
}

const sample: FakeCollection[] = [
  { id: 'empty-a', title: 'Alpha Empty', recipeCount: 0, filledRecipeCount: 0, lastMadeAt: null },
  {
    id: 'full-z',
    title: 'Zebra Book',
    recipeCount: 5,
    filledRecipeCount: 5,
    lastMadeAt: '2026-10-01',
  },
  { id: 'empty-b', title: 'Bravo Empty', recipeCount: 0, filledRecipeCount: 0, lastMadeAt: null },
  { id: 'toc-c', title: 'Charlie TOC', recipeCount: 12, filledRecipeCount: 0, lastMadeAt: null },
  {
    id: 'full-m',
    title: 'Mango Book',
    recipeCount: 3,
    filledRecipeCount: 3,
    lastMadeAt: '2026-11-15',
  },
];

describe('partitionEmptyCollections', () => {
  it('groups recipeCount === 0 at the bottom while keeping TOC-only books non-empty', () => {
    const { nonEmpty, empty } = partitionEmptyCollections(sample);
    expect(nonEmpty.map((c) => c.id)).toEqual(['full-z', 'toc-c', 'full-m']);
    expect(empty.map((c) => c.id)).toEqual(['empty-a', 'empty-b']);
  });
});

describe('sortLibraryCollections', () => {
  it('preserves recent order within non-empty and empty groups', () => {
    const sorted = sortLibraryCollections(sample, 'recent');
    expect(sorted.map((c) => c.id)).toEqual(['full-z', 'toc-c', 'full-m', 'empty-a', 'empty-b']);
  });

  it('sorts alphabetically by name with empty collections grouped at the bottom', () => {
    const sorted = sortLibraryCollections(sample, 'name');
    expect(sorted.map((c) => c.id)).toEqual(['toc-c', 'full-m', 'full-z', 'empty-a', 'empty-b']);
  });

  it('sorts by recently made with empty collections grouped at the bottom', () => {
    const sorted = sortLibraryCollections(sample, 'made');
    expect(sorted.map((c) => c.id)).toEqual(['full-m', 'full-z', 'toc-c', 'empty-a', 'empty-b']);
  });
});
