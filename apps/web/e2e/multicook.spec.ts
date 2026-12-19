import { argosScreenshot } from '@argos-ci/playwright';

import { expect, test, waitForSynced } from './support/fixtures.js';
import { createRecipeViaUi } from './support/helpers.js';

test.describe('Multicook', () => {
  test('overlays shared ingredients, counts bowls, detects oven conflicts, and runs shared timers', async ({
    authedPage: page,
  }) => {
    test.setTimeout(90_000);

    // 1. Create two recipes that share sugar, use multiple bowls, and have conflicting oven temps.
    await createRecipeViaUi(page, {
      collectionTitle: 'Sunday Baking',
      recipeTitle: 'Apple Crisp',
      ingredients: [
        { kind: 'measured', amount: '1', unit: 'cup', name: 'granulated sugar' },
        { kind: 'measured', amount: '4', unit: 'tablespoon', name: 'unsalted butter' },
        { kind: 'measured', amount: '6', unit: 'piece', name: 'apples' },
      ],
      steps: [
        'Preheat the oven to 375°F and grease a 9x13 baking dish.',
        'In a large bowl, toss the sliced apples with half the sugar. In a small bowl, combine oats, remaining sugar, and butter.',
        'Bake for 40 to 45 minutes until golden and bubbling.',
        'Let rest 10 minutes and serve warm.',
      ],
    });

    // Add Apple Crisp to Multicook on the go from the recipe page!
    await page.getByTestId('add-to-multicook').click();
    await page.waitForURL(/\/multicook\/.+/);
    await expect(page.getByTestId('multicook-workspace')).toBeVisible();
    await waitForSynced(page);

    // Create a second recipe (Whipped Cream) that also uses sugar + a large bowl.
    await createRecipeViaUi(page, {
      collectionTitle: 'Sunday Baking Two',
      recipeTitle: 'Whipped Cream',
      ingredients: [
        { kind: 'measured', amount: '2', unit: 'tablespoon', name: 'white sugar' },
        { kind: 'measured', amount: '1', unit: 'cup', name: 'heavy cream' },
      ],
      steps: [
        'In a large bowl, whisk heavy cream and sugar for 3 minutes until soft peaks form.',
        'Garnish and serve immediately.',
      ],
    });

    // Add Whipped Cream to the same active Multicook session on the go!
    await page.getByTestId('add-to-multicook').click();
    await page.waitForURL(/\/multicook\/.+/);
    await waitForSynced(page);

    // Create a third recipe (Roast Chicken) with a different oven temp (425°F) and shared butter.
    await createRecipeViaUi(page, {
      collectionTitle: 'Sunday Dinner',
      recipeTitle: 'Roast Chicken',
      ingredients: [
        { kind: 'measured', amount: '0.5', unit: 'cup', name: 'unsalted butter' },
        { kind: 'measured', amount: '4', unit: 'clove', name: 'garlic cloves' },
      ],
      steps: [
        'Preheat oven to 425°F. Mix softened butter and garlic in a medium bowl.',
        'Roast on a rimmed baking sheet for 55 minutes until golden.',
      ],
    });

    // Add Roast Chicken to the same active Multicook session.
    await page.getByTestId('add-to-multicook').click();
    await page.waitForURL(/\/multicook\/.+/);
    await waitForSynced(page);

    // Verify Prep & Mise en Place Overlay:
    // - 3 recipes in header
    await expect(page.getByTestId('cook-session-recipe')).toHaveCount(3);

    // - Shared sugar (granulated sugar + white sugar) and shared unsalted butter consolidated!
    const combined = page.getByTestId('combined-ingredients');
    await expect(combined.getByText(/Shared ×2/).first()).toBeVisible();
    await expect(combined.getByText(/Sugar/i).first()).toBeVisible();
    await expect(combined.getByText(/Unsalted butter/i).first()).toBeVisible();

    // - Bowl count rollup (Apple Crisp: 1 large + 1 small, Whipped Cream: 1 large, Roast Chicken: 1 medium => 4 bowls!)
    const equipment = page.getByTestId('multicook-equipment');
    await expect(equipment.getByText(/4× Mixing bowl/)).toBeVisible();
    await expect(equipment.getByText('2 large', { exact: true })).toBeVisible();

    // - Oven temperature conflict banner (375°F vs 425°F)
    const conflicts = page.getByTestId('multicook-conflicts');
    await expect(
      conflicts.getByText(/Oven temperature conflict \(375°F vs 425°F\)/i),
    ).toBeVisible();

    // Check off sugar in mise en place
    await combined.getByRole('checkbox', { name: /Mark Sugar ready/i }).check();

    // Argos screenshot 1: Prep & Mise en Place Overlay
    await argosScreenshot(page, 'multicook-prep-overlay', { fullPage: true });

    // Switch to Overlaid Steps Timeline tab
    await page.getByRole('tab', { name: /Overlaid Steps/i }).click();
    const timeline = page.getByTestId('multicook-timeline');
    await expect(timeline.getByText(/Preheat & Prep/).first()).toBeVisible();
    await expect(timeline.getByText(/Start Early/).first()).toBeVisible();

    // Intra-recipe dependencies must be preserved: Apple Crisp step 2 (bowl prep) precedes step 3 (45m bake)
    const timelineText = (await timeline.textContent()) ?? '';
    expect(timelineText.indexOf('toss the sliced apples')).toBeGreaterThan(-1);
    expect(timelineText.indexOf('Bake for 40 to 45 minutes')).toBeGreaterThan(
      timelineText.indexOf('toss the sliced apples'),
    );

    // Start a shared timer from a timeline step chip and verify the bottom timer bar renders it
    await timeline.getByRole('button', { name: /⏱ 45m/ }).click();
    const timerBar = page.getByTestId('multicook-timer-bar');
    await expect(timerBar.getByText(/Apple Crisp · 45m/)).toBeVisible();

    // Pause the timer before taking the screenshot so the countdown clock is deterministic
    await timerBar.getByRole('button', { name: 'Pause' }).click();

    // Argos screenshot 2: Overlaid Steps Timeline + Shared Timer Bar
    await argosScreenshot(page, 'multicook-steps-timeline', { fullPage: true });

    // Switch to By Recipe side-by-side tab
    await page.getByRole('tab', { name: /By Recipe/i }).click();
    await expect(page.getByTestId('multicook-recipe-card')).toHaveCount(3);

    // Argos screenshot 3: By Recipe side-by-side view
    await argosScreenshot(page, 'multicook-by-recipe', { fullPage: true });
  });

  test('preplans a named Multicook menu and surfaces it in the Multicook hub', async ({
    authedPage: page,
  }) => {
    test.setTimeout(90_000);

    await createRecipeViaUi(page, {
      collectionTitle: 'Weeknight Mains',
      recipeTitle: 'Garlic Pasta',
      ingredients: [
        { kind: 'measured', amount: '2', unit: 'tablespoon', name: 'olive oil' },
        { kind: 'measured', amount: '3', unit: 'clove', name: 'garlic' },
      ],
      steps: ['Boil pasta for 10 minutes.', 'Toss with olive oil and garlic.'],
    });

    await createRecipeViaUi(page, {
      collectionTitle: 'Weeknight Sides',
      recipeTitle: 'Roasted Broccoli',
      ingredients: [
        { kind: 'measured', amount: '1', unit: 'tablespoon', name: 'olive oil' },
        { kind: 'measured', amount: '2', unit: 'clove', name: 'garlic' },
      ],
      steps: [
        'Preheat oven to 400°F. Toss broccoli with olive oil and garlic in a large bowl.',
        'Roast on a baking sheet for 18 minutes.',
      ],
    });

    // Navigate to Multicook hub and preplan a menu
    await page.locator('header').getByRole('link', { name: 'Multicook', exact: true }).click();
    await page.waitForURL('/multicook');
    await expect(page.getByTestId('multicook-hub')).toBeVisible();

    await page.getByRole('button', { name: 'Preplan a Menu' }).click();
    await page.getByLabel('Menu title').fill('Tuesday Pasta Night');
    await page.getByLabel('Date').fill('2026-12-22');
    await page.getByLabel('Serve time').fill('19:00');
    await page.getByRole('button', { name: 'Pick recipes…' }).click();

    await page.getByRole('button', { name: /Garlic Pasta/i }).click();
    await page.getByRole('button', { name: /Roasted Broccoli/i }).click();
    await page.getByRole('button', { name: /Use 2 recipes/i }).click();

    await page.getByRole('button', { name: 'Create Planned Menu' }).click();
    await page.waitForURL(/\/multicook\/.+/);
    await waitForSynced(page);

    await expect(page.getByRole('heading', { name: 'Tuesday Pasta Night' })).toBeVisible();
    await expect(page.getByTestId('combined-ingredients').getByText(/Olive oil/i)).toBeVisible();
    await expect(
      page
        .getByTestId('combined-ingredients')
        .getByText(/Shared ×2/)
        .first(),
    ).toBeVisible();

    // Navigate back to the hub to verify the Preplanned Menus section + capture Argos hub screenshot
    await page.getByRole('link', { name: '← Multicook' }).click();
    await page.waitForURL('/multicook');
    await expect(page.getByText('Preplanned Menus')).toBeVisible();
    await expect(page.getByRole('link', { name: /Tuesday Pasta Night/ })).toBeVisible();

    // Argos screenshot 4: Multicook Hub
    await argosScreenshot(page, 'multicook-hub', { fullPage: true });
  });
});
