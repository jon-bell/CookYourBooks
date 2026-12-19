import { describe, expect, it } from 'vitest';

import { cleanRecipeTitle, findRecipeTitleCleanups } from '../src/services/cleanRecipeTitle.js';

describe('cleanRecipeTitle', () => {
  it('trims and collapses whitespace', () => {
    expect(cleanRecipeTitle('   Roast   Chicken  ')).toBe('Roast Chicken');
    expect(cleanRecipeTitle('Pasta\twith\n  Garlic')).toBe('Pasta with Garlic');
    expect(cleanRecipeTitle('   ')).toBe('');
  });

  it('strips stray trailing periods and colons', () => {
    expect(cleanRecipeTitle('ROAST CHICKEN.')).toBe('Roast Chicken');
    expect(cleanRecipeTitle('Sauce Béarnaise:')).toBe('Sauce Béarnaise');
    expect(cleanRecipeTitle('Garlic Bread . : ')).toBe('Garlic Bread');
    expect(cleanRecipeTitle('...')).toBe('...');
  });

  it('converts ALL-CAPS titles to clean Title Case', () => {
    expect(cleanRecipeTitle('ROASTED GARLIC CHICKEN')).toBe('Roasted Garlic Chicken');
    expect(cleanRecipeTitle('CHICKEN AND DUMPLINGS')).toBe('Chicken and Dumplings');
    expect(cleanRecipeTitle('A TALE OF TWO SOUPS')).toBe('A Tale of Two Soups');
    expect(cleanRecipeTitle('WHAT TO DO WITH LEFTOVERS IN')).toBe('What to Do with Leftovers In');
    expect(cleanRecipeTitle('CRÈME BRÛLÉE')).toBe('Crème Brûlée');
    expect(cleanRecipeTitle('COQ AU VIN')).toBe('Coq au Vin');
    expect(cleanRecipeTitle('SPAGHETTI AGLIO E OLIO')).toBe('Spaghetti Aglio e Olio');
    expect(cleanRecipeTitle('PÂTÉ DE CAMPAGNE')).toBe('Pâté de Campagne');
    expect(cleanRecipeTitle('POULET À LA CRÈME')).toBe('Poulet à la Crème');
    expect(cleanRecipeTitle('PASTA ALLA NORMA DI CASA')).toBe('Pasta Alla Norma di Casa');
  });

  it('converts all-lowercase titles to clean Title Case', () => {
    expect(cleanRecipeTitle('chocolate chip cookies')).toBe('Chocolate Chip Cookies');
    expect(cleanRecipeTitle('mac and cheese')).toBe('Mac and Cheese');
    expect(cleanRecipeTitle('spaghetti aglio e olio')).toBe('Spaghetti Aglio e Olio');
    expect(cleanRecipeTitle('crème brûlée.')).toBe('Crème Brûlée');
  });

  it('capitalizes small words after colons, dashes, slashes, and opening parentheses', () => {
    expect(cleanRecipeTitle('ROASTED CARROTS: A SIMPLE SIDE')).toBe(
      'Roasted Carrots: A Simple Side',
    );
    expect(cleanRecipeTitle('TOMATO SOUP — THE CLASSIC')).toBe('Tomato Soup — The Classic');
    expect(cleanRecipeTitle('CHICKEN - A WEEKNIGHT FAVORITE')).toBe(
      'Chicken - A Weeknight Favorite',
    );
    expect(cleanRecipeTitle('GREEN SALAD (WITH LEMON DRESSING)')).toBe(
      'Green Salad (With Lemon Dressing)',
    );
    expect(cleanRecipeTitle('SOUP—A CLASSIC')).toBe('Soup—A Classic');
    expect(cleanRecipeTitle('PASTA:THE BASICS')).toBe('Pasta:The Basics');
  });

  it('handles hyphens, apostrophes, and ordinals cleanly', () => {
    expect(cleanRecipeTitle('PAN-SEARED SALMON')).toBe('Pan-Seared Salmon');
    expect(cleanRecipeTitle('15-MINUTE PASTA')).toBe('15-Minute Pasta');
    expect(cleanRecipeTitle("MAMA'S MEATLOAF")).toBe("Mama's Meatloaf");
    expect(cleanRecipeTitle('GRANDMA’S APPLE PIE')).toBe('Grandma’s Apple Pie');
    expect(cleanRecipeTitle("DON'T PANIC CHILI")).toBe("Don't Panic Chili");
    expect(cleanRecipeTitle("DUCK À L'ORANGE")).toBe("Duck à L'Orange");
    expect(cleanRecipeTitle("S'MORES PIE")).toBe("S'mores Pie");
    expect(cleanRecipeTitle('1ST PLACE CHILI')).toBe('1st Place Chili');
  });

  it('leaves already-sensible mixed-case titles alone except whitespace/stray punctuation', () => {
    expect(cleanRecipeTitle('Coq au Vin')).toBe('Coq au Vin');
    expect(cleanRecipeTitle('  BBQ Ribs.  ')).toBe('BBQ Ribs');
    expect(cleanRecipeTitle('BLT Sandwich:')).toBe('BLT Sandwich');
    expect(cleanRecipeTitle('Phở Bò')).toBe('Phở Bò');
    expect(cleanRecipeTitle('Mac & Cheese')).toBe('Mac & Cheese');
    expect(cleanRecipeTitle('12345')).toBe('12345');
  });
});

describe('findRecipeTitleCleanups', () => {
  it('returns only recipes whose titles change', () => {
    const proposals = findRecipeTitleCleanups([
      { id: '1', title: 'ROAST CHICKEN.' },
      { id: '2', title: 'Already Clean Title' },
      { id: '3', title: '  garlic   bread ' },
      { id: '4', title: '   ' },
    ]);

    expect(proposals).toEqual([
      { id: '1', currentTitle: 'ROAST CHICKEN.', suggestedTitle: 'Roast Chicken' },
      { id: '3', currentTitle: '  garlic   bread ', suggestedTitle: 'Garlic Bread' },
    ]);
  });
});
