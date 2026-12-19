import { describe, expect, it } from 'vitest';

import {
  defaultCollectionContentFilter,
  hasRecipeContent,
  matchesContentFilter,
} from './collectionFilter.js';

describe('collectionFilter', () => {
  const full = { ingredientCount: 3, instructionCount: 2 };
  const placeholder = { ingredientCount: 0, instructionCount: 0 };

  it('defaults to full when at least one full recipe exists', () => {
    expect(defaultCollectionContentFilter([placeholder, full])).toBe('full');
    expect(defaultCollectionContentFilter([full])).toBe('full');
  });

  it('defaults to all when zero full recipes exist', () => {
    expect(defaultCollectionContentFilter([placeholder])).toBe('all');
    expect(defaultCollectionContentFilter([])).toBe('all');
  });

  it('filters full recipes vs TOC placeholders', () => {
    expect(hasRecipeContent(full)).toBe(true);
    expect(hasRecipeContent(placeholder)).toBe(false);

    expect(matchesContentFilter(full, 'full')).toBe(true);
    expect(matchesContentFilter(placeholder, 'full')).toBe(false);
    expect(matchesContentFilter(placeholder, 'placeholders')).toBe(true);
    expect(matchesContentFilter(full, 'placeholders')).toBe(false);
    expect(matchesContentFilter(placeholder, 'all')).toBe(true);
  });
});
