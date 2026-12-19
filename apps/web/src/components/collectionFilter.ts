export type CollectionContentFilter = 'all' | 'full' | 'placeholders';

export interface ContentCountableRecipe {
  readonly ingredientCount: number;
  readonly instructionCount: number;
}

export function hasRecipeContent(recipe: ContentCountableRecipe): boolean {
  return recipe.ingredientCount > 0 || recipe.instructionCount > 0;
}

/**
 * Defaults to `'full'` when a collection has at least one full recipe
 * (hiding TOC-only placeholders), and `'all'` when it has zero full recipes
 * so TOC-only books still display their entries.
 */
export function defaultCollectionContentFilter(
  recipes: readonly ContentCountableRecipe[],
): CollectionContentFilter {
  return recipes.some(hasRecipeContent) ? 'full' : 'all';
}

export function matchesContentFilter(
  recipe: ContentCountableRecipe,
  filter: CollectionContentFilter,
): boolean {
  switch (filter) {
    case 'all':
      return true;
    case 'full':
      return hasRecipeContent(recipe);
    case 'placeholders':
      return !hasRecipeContent(recipe);
  }
}
