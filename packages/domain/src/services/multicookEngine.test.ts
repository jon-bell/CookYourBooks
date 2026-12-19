import { describe, expect, it } from 'vitest';

import { measured, vague } from '../model/ingredient.js';
import { instruction } from '../model/instruction.js';
import {
  createMulticookSession,
  withMulticookProgressToggled,
  withMulticookRecipeAdded,
  withMulticookRecipeRemoved,
  withMulticookRecipeUpdated,
} from '../model/multicook.js';
import { exact, fractional } from '../model/quantity.js';
import { createRecipe } from '../model/recipe.js';
import {
  buildMulticookAIPayload,
  buildMulticookOverlay,
  canonicalIngredientKey,
  parseStepDurations,
} from './multicookEngine.js';

function makeFixtures() {
  const sugarA = measured({
    name: 'granulated sugar',
    quantity: exact(1, 'cup'),
  });
  const butterA = measured({
    name: 'unsalted butter',
    quantity: exact(4, 'tablespoon'),
    preparation: 'melted',
  });
  const apples = measured({
    name: 'apples',
    quantity: exact(6, 'piece'),
    preparation: 'peeled and sliced',
  });
  const cinnamon = measured({
    name: 'cinnamon',
    quantity: exact(1, 'teaspoon'),
  });
  const crisp = createRecipe({
    id: 'r-crisp',
    title: 'Apple Crisp',
    equipment: ['9x13 baking dish'],
    ingredients: [sugarA, butterA, apples, cinnamon],
    instructions: [
      instruction({
        stepNumber: 1,
        text: 'Preheat the oven to 375°F and grease a 9x13 baking dish.',
        temperature: { value: 375, unit: 'FAHRENHEIT' },
      }),
      instruction({
        stepNumber: 2,
        text: 'In a large bowl, toss the sliced apples with cinnamon and 1/2 cup sugar. In a small bowl, combine oats, remaining sugar, and melted butter.',
        ingredientRefs: [
          { ingredientId: apples.id },
          { ingredientId: sugarA.id, quantity: exact(1, 'cup') },
          { ingredientId: butterA.id },
        ],
      }),
      instruction({
        stepNumber: 3,
        text: 'Bake for 40 to 45 minutes until golden and bubbling.',
      }),
      instruction({
        stepNumber: 4,
        text: 'Let rest 10 minutes, then serve warm.',
      }),
    ],
  });

  const sugarB = measured({
    name: 'white sugar',
    quantity: exact(2, 'tablespoon'),
  });
  const cream = measured({
    name: 'heavy cream',
    quantity: exact(1, 'cup'),
  });
  const vanilla = measured({
    name: 'vanilla extract',
    quantity: exact(1, 'teaspoon'),
  });
  const saltB = vague({ name: 'pinch of kosher salt' });
  const whipped = createRecipe({
    id: 'r-cream',
    title: 'Whipped Cream',
    ingredients: [sugarB, cream, vanilla, saltB],
    instructions: [
      instruction({
        stepNumber: 1,
        text: 'In a large bowl, whisk heavy cream, sugar, and vanilla for 3 minutes until soft peaks form.',
        ingredientRefs: [{ ingredientId: cream.id }, { ingredientId: sugarB.id }],
      }),
      instruction({
        stepNumber: 2,
        text: 'Garnish and serve immediately.',
      }),
    ],
  });

  const chicken = createRecipe({
    id: 'r-chicken',
    title: 'Roast Chicken',
    ingredients: [
      measured({
        name: 'garlic cloves',
        quantity: exact(4, 'clove'),
        preparation: 'minced',
      }),
      measured({
        name: 'unsalted butter',
        quantity: fractional(0, 1, 2, 'cup'),
        preparation: 'softened',
      }),
    ],
    instructions: [
      instruction({
        stepNumber: 1,
        text: 'Preheat oven to 425°F. Mix softened butter and minced garlic in a medium bowl.',
        temperature: { value: 425, unit: 'FAHRENHEIT' },
      }),
      instruction({
        stepNumber: 2,
        text: 'Roast on a rimmed baking sheet for 55 minutes until internal temp reaches 165°F.',
      }),
    ],
  });

  return { crisp, whipped, chicken };
}

describe('MulticookSession helpers', () => {
  it('adds, updates, removes recipes and toggles progress immutably', () => {
    let s = createMulticookSession({ title: 'Dessert Night', recipeIds: ['r1'] });
    expect(s.status).toBe('ACTIVE');
    expect(s.recipes).toHaveLength(1);

    s = withMulticookRecipeAdded(s, 'r2', { scaleFactor: 2 });
    expect(s.recipes).toHaveLength(2);
    expect(s.recipes[1]?.colorIndex).not.toBe(s.recipes[0]?.colorIndex);

    s = withMulticookRecipeUpdated(s, 'r1', { scaleFactor: 1.5, unitSystem: 'METRIC' });
    expect(s.recipes[0]?.scaleFactor).toBe(1.5);
    expect(s.recipes[0]?.unitSystem).toBe('METRIC');

    s = withMulticookProgressToggled(s, 'completedStepKeys', 'r2:s1');
    expect(s.progressState.completedStepKeys).toEqual(['r2:s1']);

    s = withMulticookRecipeRemoved(s, 'r2');
    expect(s.recipes).toHaveLength(1);
    expect(s.progressState.completedStepKeys).toEqual([]);
  });
});

describe('multicookEngine', () => {
  it('normalizes synonym ingredient names so sugar across recipes consolidates', () => {
    expect(canonicalIngredientKey('granulated sugar')).toBe('sugar');
    expect(canonicalIngredientKey('white sugar')).toBe('sugar');
    expect(canonicalIngredientKey('kosher salt')).toBe('salt');
  });

  it('consolidates shared sugar across different volume units and preserves per-recipe splits', () => {
    const { crisp, whipped } = makeFixtures();
    const session = createMulticookSession({
      title: 'Apple Crisp + Whipped Cream',
      recipeIds: [crisp.id, whipped.id],
    });
    const map = new Map([
      [crisp.id, crisp],
      [whipped.id, whipped],
    ]);

    const overlay = buildMulticookOverlay(session.recipes, map);

    expect(overlay.sharedIngredientCount).toBe(1);
    const sugar = overlay.ingredients[0];
    expect(sugar?.key).toBe('sugar');
    expect(sugar?.isShared).toBe(true);
    expect(sugar?.recipeIds).toEqual([crisp.id, whipped.id]);
    // 1 cup (48 tsp) + 2 tbsp (6 tsp) = 54 tsp = 1.125 cup -> 1.13 cup
    expect(sugar?.combinedQuantityText).toContain('cup');
    expect(sugar?.contributions).toHaveLength(2);
    expect(sugar?.contributions[0]?.recipeTitle).toBe('Apple Crisp');
    expect(sugar?.contributions[1]?.recipeTitle).toBe('Whipped Cream');
  });

  it('counts mixing bowls by size across concurrent recipes', () => {
    const { crisp, whipped } = makeFixtures();
    const session = createMulticookSession({
      recipeIds: [crisp.id, whipped.id],
    });
    const overlay = buildMulticookOverlay(
      session.recipes,
      new Map([
        [crisp.id, crisp],
        [whipped.id, whipped],
      ]),
    );

    // Crisp uses 1 large + 1 small bowl (=2); Whipped Cream uses 1 large bowl (=1) -> 3 bowls total!
    expect(overlay.totalBowlCount).toBe(3);
    const bowlItem = overlay.equipment.find((e) => e.key === 'bowl');
    expect(bowlItem).toBeDefined();
    expect(bowlItem?.recommendedCount).toBe(3);
    expect(bowlItem?.sizeBreakdown).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ size: 'large', count: 2 }),
        expect.objectContaining({ size: 'small', count: 1 }),
      ]),
    );
  });

  it('detects oven temperature conflicts and shared butter across Apple Crisp & Roast Chicken', () => {
    const { crisp, chicken } = makeFixtures();
    const session = createMulticookSession({
      recipeIds: [crisp.id, chicken.id],
    });
    const overlay = buildMulticookOverlay(
      session.recipes,
      new Map([
        [crisp.id, crisp],
        [chicken.id, chicken],
      ]),
    );

    const conflict = overlay.conflicts.find((c) => c.kind === 'OVEN_TEMP_CONFLICT');
    expect(conflict).toBeDefined();
    expect(conflict?.temperaturesF).toEqual([375, 425]);

    const butter = overlay.ingredients.find((i) => i.key === 'unsalted butter');
    expect(butter?.isShared).toBe(true);
    // 4 tbsp (12 tsp) + 1/2 cup (24 tsp) = 36 tsp = 12 tbsp (or 0.75 cup)
    expect(butter?.contributions).toHaveLength(2);
  });

  it('orders preheats first, long passive cooks early, and finishes last, annotating shared step ingredients', () => {
    const { crisp, whipped } = makeFixtures();
    const session = createMulticookSession({
      recipeIds: [crisp.id, whipped.id],
    });
    const overlay = buildMulticookOverlay(
      session.recipes,
      new Map([
        [crisp.id, crisp],
        [whipped.id, whipped],
      ]),
    );

    expect(overlay.timeline[0]?.phase).toBe('PREHEAT_AND_PREP');
    expect(overlay.timeline[0]?.text).toContain('Preheat');
    const longStep = overlay.timeline.find((s) => s.phase === 'LONG_COOK');
    expect(longStep?.recipeId).toBe(crisp.id);
    expect(longStep?.durations[0]?.seconds).toBe(45 * 60);

    const sugarRefStep = overlay.timeline.find(
      (s) => s.recipeId === crisp.id && s.stepNumber === 2,
    );
    const sugarRef = sugarRefStep?.ingredientRefs.find((r) => r.sharedKey === 'sugar');
    expect(sugarRef?.isShared).toBe(true);
    expect(sugarRef?.otherRecipeTitles).toEqual(['Whipped Cream']);
  });

  it('respects per-recipe scaling and builds a clean AI payload', () => {
    const { crisp, whipped } = makeFixtures();
    let session = createMulticookSession({
      title: 'Double Crisp',
      targetServeTime: '19:00',
      recipeIds: [crisp.id, whipped.id],
    });
    session = withMulticookRecipeUpdated(session, crisp.id, { scaleFactor: 2 });
    const overlay = buildMulticookOverlay(
      session.recipes,
      new Map([
        [crisp.id, crisp],
        [whipped.id, whipped],
      ]),
    );

    const apples = overlay.ingredients.find((i) => i.key === 'apple');
    expect(apples?.combinedQuantityText).toContain('12');

    const payload = buildMulticookAIPayload(session, overlay);
    expect(payload.title).toBe('Double Crisp');
    expect(payload.targetServeTime).toBe('19:00');
    expect(Array.isArray(payload.recipes)).toBe(true);
  });

  it('parses step duration ranges using upper bound', () => {
    const durs = parseStepDurations('Simmer for 20 to 25 minutes, then rest 5 min.');
    expect(durs.map((d) => d.seconds)).toEqual([25 * 60, 5 * 60]);
  });
});
