import type { MealSlot } from './cookingEvent.js';
import type { Temperature } from './instruction.js';
import type { UnitSystem } from './unit.js';

export type MulticookSessionStatus = 'PLANNED' | 'ACTIVE' | 'COMPLETED';

export type MulticookPhase = 'PREHEAT_AND_PREP' | 'LONG_COOK' | 'ACTIVE_COOK' | 'FINISH_AND_SERVE';

export const MULTICOOK_COLOR_COUNT = 6;

export interface MulticookRecipeEntry {
  readonly recipeId: string;
  readonly scaleFactor: number;
  readonly unitSystem?: UnitSystem;
  readonly colorIndex: number;
  readonly cookingEventId?: string;
  readonly cookingEventIds?: readonly string[];
  readonly alreadyCooked?: boolean;
  readonly loggedCooked?: boolean;
}

export function effectiveCookingEventIds(entry: MulticookRecipeEntry): readonly string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const id of entry.cookingEventIds ?? []) {
    const trimmed = id.trim();
    if (trimmed && !seen.has(trimmed)) {
      seen.add(trimmed);
      out.push(trimmed);
    }
  }
  if (entry.cookingEventId) {
    const trimmed = entry.cookingEventId.trim();
    if (trimmed && !seen.has(trimmed)) {
      seen.add(trimmed);
      out.push(trimmed);
    }
  }
  return out;
}

export interface MulticookProgressState {
  readonly checkedMiseKeys: readonly string[];
  readonly checkedIngredientKeys: readonly string[];
  readonly checkedEquipmentKeys: readonly string[];
  readonly completedStepKeys: readonly string[];
}

export interface MulticookAIVessel {
  readonly name: string;
  readonly size?: string | null;
  readonly count: number;
  readonly recipeIds: readonly string[];
  readonly reuseNote?: string | null;
}

export interface MulticookAIPrepCallout {
  readonly ingredient: string;
  readonly totalText: string;
  readonly recipeIds: readonly string[];
  readonly tip: string;
}

export interface MulticookAIStep {
  readonly id: string;
  readonly phase: MulticookPhase;
  readonly offsetMinutes?: number | null;
  readonly recipeIds: readonly string[];
  readonly title: string;
  readonly instruction: string;
  readonly ingredientsUsed: readonly string[];
  readonly equipmentUsed: readonly string[];
  readonly durationSec?: number | null;
  readonly temperature?: Temperature | null;
  readonly parallelizable: boolean;
  readonly whyNow?: string | null;
}

export interface MulticookAIPlan {
  readonly summary: string;
  readonly totalEstimatedMinutes?: number | null;
  readonly vesselPlan: readonly MulticookAIVessel[];
  readonly sharedPrepCallouts: readonly MulticookAIPrepCallout[];
  readonly ovenStrategy?: string | null;
  readonly steps: readonly MulticookAIStep[];
  readonly generatedAt?: string | null;
}

export interface MulticookSession {
  readonly id: string;
  readonly title: string;
  readonly status: MulticookSessionStatus;
  readonly plannedDate?: string;
  readonly mealSlot?: MealSlot;
  readonly targetServeTime?: string;
  readonly notes?: string;
  readonly recipes: readonly MulticookRecipeEntry[];
  readonly progressState: MulticookProgressState;
  readonly aiPlan?: MulticookAIPlan;
  readonly aiPlanFingerprint?: string;
}

export const EMPTY_MULTICOOK_PROGRESS: MulticookProgressState = {
  checkedMiseKeys: [],
  checkedIngredientKeys: [],
  checkedEquipmentKeys: [],
  completedStepKeys: [],
};

export function newMulticookSessionId(): string {
  return crypto.randomUUID();
}

export function createMulticookSession(params: {
  id?: string;
  title?: string;
  status?: MulticookSessionStatus;
  plannedDate?: string;
  mealSlot?: MealSlot;
  targetServeTime?: string;
  notes?: string;
  recipeIds?: readonly string[];
  recipes?: readonly MulticookRecipeEntry[];
  progressState?: MulticookProgressState;
  aiPlan?: MulticookAIPlan;
  aiPlanFingerprint?: string;
}): MulticookSession {
  const entries: MulticookRecipeEntry[] = params.recipes
    ? params.recipes.map((r) => {
        const eventIds = effectiveCookingEventIds(r);
        return {
          recipeId: r.recipeId,
          scaleFactor: Number.isFinite(r.scaleFactor) && r.scaleFactor > 0 ? r.scaleFactor : 1,
          ...(r.unitSystem ? { unitSystem: r.unitSystem } : {}),
          colorIndex:
            ((r.colorIndex % MULTICOOK_COLOR_COUNT) + MULTICOOK_COLOR_COUNT) %
            MULTICOOK_COLOR_COUNT,
          ...(eventIds[0] ? { cookingEventId: eventIds[0] } : {}),
          ...(eventIds.length > 0 ? { cookingEventIds: eventIds } : {}),
          ...(r.alreadyCooked ? { alreadyCooked: true } : {}),
          ...(r.loggedCooked ? { loggedCooked: true } : {}),
        };
      })
    : [...new Set(params.recipeIds ?? [])].map((recipeId, i) => ({
        recipeId,
        scaleFactor: 1,
        colorIndex: i % MULTICOOK_COLOR_COUNT,
      }));

  return {
    id: params.id ?? newMulticookSessionId(),
    title: params.title?.trim() ?? '',
    status: params.status ?? (params.plannedDate ? 'PLANNED' : 'ACTIVE'),
    ...(params.plannedDate ? { plannedDate: params.plannedDate } : {}),
    ...(params.mealSlot ? { mealSlot: params.mealSlot } : {}),
    ...(params.targetServeTime ? { targetServeTime: params.targetServeTime } : {}),
    ...(params.notes?.trim() ? { notes: params.notes.trim() } : {}),
    recipes: entries,
    progressState: params.progressState ?? EMPTY_MULTICOOK_PROGRESS,
    ...(params.aiPlan ? { aiPlan: params.aiPlan } : {}),
    ...(params.aiPlanFingerprint ? { aiPlanFingerprint: params.aiPlanFingerprint } : {}),
  };
}

export function nextMulticookColorIndex(entries: readonly MulticookRecipeEntry[]): number {
  const used = new Set(entries.map((e) => e.colorIndex % MULTICOOK_COLOR_COUNT));
  for (let i = 0; i < MULTICOOK_COLOR_COUNT; i++) {
    if (!used.has(i)) return i;
  }
  return entries.length % MULTICOOK_COLOR_COUNT;
}

export function withMulticookRecipeAdded(
  session: MulticookSession,
  recipeId: string,
  options?: {
    scaleFactor?: number;
    unitSystem?: UnitSystem;
    cookingEventId?: string;
    cookingEventIds?: readonly string[];
    alreadyCooked?: boolean;
  },
): MulticookSession {
  if (session.recipes.some((r) => r.recipeId === recipeId)) {
    return session;
  }
  const scaleFactor =
    options?.scaleFactor && Number.isFinite(options.scaleFactor) && options.scaleFactor > 0
      ? options.scaleFactor
      : 1;
  const eventIds = effectiveCookingEventIds({
    recipeId,
    scaleFactor,
    colorIndex: 0,
    ...(options?.cookingEventId ? { cookingEventId: options.cookingEventId } : {}),
    ...(options?.cookingEventIds ? { cookingEventIds: options.cookingEventIds } : {}),
  });
  const entry: MulticookRecipeEntry = {
    recipeId,
    scaleFactor,
    ...(options?.unitSystem ? { unitSystem: options.unitSystem } : {}),
    colorIndex: nextMulticookColorIndex(session.recipes),
    ...(eventIds[0] ? { cookingEventId: eventIds[0] } : {}),
    ...(eventIds.length > 0 ? { cookingEventIds: eventIds } : {}),
    ...(options?.alreadyCooked ? { alreadyCooked: true } : {}),
  };
  return {
    ...session,
    recipes: [...session.recipes, entry],
  };
}

export interface MulticookCalendarRecipeLink {
  readonly recipeId: string;
  readonly cookingEventIds: readonly string[];
  readonly alreadyCooked: boolean;
}

export function withMulticookCalendarReconciled(
  session: MulticookSession,
  links: readonly MulticookCalendarRecipeLink[],
): MulticookSession {
  const linkByRecipe = new Map<string, MulticookCalendarRecipeLink>();
  for (const link of links) {
    linkByRecipe.set(link.recipeId, link);
  }

  let changed = false;
  const nextRecipes: MulticookRecipeEntry[] = session.recipes.map((entry) => {
    const link = linkByRecipe.get(entry.recipeId);
    if (!link) return entry;
    const prevIds = effectiveCookingEventIds(entry);
    const nextIds = [...new Set(link.cookingEventIds.filter((id) => id.trim().length > 0))];
    const nextAlreadyCooked = entry.loggedCooked
      ? false
      : link.alreadyCooked && nextIds.length === 0;
    const prevAlreadyCooked = Boolean(entry.alreadyCooked);
    const idsSame =
      prevIds.length === nextIds.length && prevIds.every((id, idx) => id === nextIds[idx]);
    if (idsSame && prevAlreadyCooked === nextAlreadyCooked) {
      return entry;
    }
    changed = true;
    return {
      recipeId: entry.recipeId,
      scaleFactor: entry.scaleFactor,
      ...(entry.unitSystem ? { unitSystem: entry.unitSystem } : {}),
      colorIndex: entry.colorIndex,
      ...(nextIds[0] ? { cookingEventId: nextIds[0] } : {}),
      ...(nextIds.length > 0 ? { cookingEventIds: nextIds } : {}),
      ...(nextAlreadyCooked ? { alreadyCooked: true } : {}),
      ...(entry.loggedCooked ? { loggedCooked: true } : {}),
    };
  });

  const existingIds = new Set(nextRecipes.map((r) => r.recipeId));
  for (const link of links) {
    if (existingIds.has(link.recipeId)) continue;
    existingIds.add(link.recipeId);
    const nextIds = [...new Set(link.cookingEventIds.filter((id) => id.trim().length > 0))];
    const nextAlreadyCooked = link.alreadyCooked && nextIds.length === 0;
    changed = true;
    nextRecipes.push({
      recipeId: link.recipeId,
      scaleFactor: 1,
      colorIndex: nextMulticookColorIndex(nextRecipes),
      ...(nextIds[0] ? { cookingEventId: nextIds[0] } : {}),
      ...(nextIds.length > 0 ? { cookingEventIds: nextIds } : {}),
      ...(nextAlreadyCooked ? { alreadyCooked: true } : {}),
    });
  }

  return changed ? { ...session, recipes: nextRecipes } : session;
}

export function withMulticookRecipeRemoved(
  session: MulticookSession,
  recipeId: string,
): MulticookSession {
  const nextRecipes = session.recipes.filter((r) => r.recipeId !== recipeId);
  if (nextRecipes.length === session.recipes.length) return session;
  return {
    ...session,
    recipes: nextRecipes,
    progressState: {
      ...session.progressState,
      checkedIngredientKeys: session.progressState.checkedIngredientKeys.filter(
        (k) => !k.startsWith(`${recipeId}:`),
      ),
      completedStepKeys: session.progressState.completedStepKeys.filter(
        (k) => !k.startsWith(`${recipeId}:`),
      ),
    },
  };
}

export function withMulticookRecipeUpdated(
  session: MulticookSession,
  recipeId: string,
  patch: { scaleFactor?: number; unitSystem?: UnitSystem | null },
): MulticookSession {
  return {
    ...session,
    recipes: session.recipes.map((r) => {
      if (r.recipeId !== recipeId) return r;
      const nextScale =
        patch.scaleFactor !== undefined &&
        Number.isFinite(patch.scaleFactor) &&
        patch.scaleFactor > 0
          ? patch.scaleFactor
          : r.scaleFactor;
      const nextUnit = patch.unitSystem === null ? undefined : (patch.unitSystem ?? r.unitSystem);
      const eventIds = effectiveCookingEventIds(r);
      return {
        recipeId: r.recipeId,
        scaleFactor: nextScale,
        ...(nextUnit ? { unitSystem: nextUnit } : {}),
        colorIndex: r.colorIndex,
        ...(eventIds[0] ? { cookingEventId: eventIds[0] } : {}),
        ...(eventIds.length > 0 ? { cookingEventIds: eventIds } : {}),
        ...(r.alreadyCooked ? { alreadyCooked: true } : {}),
        ...(r.loggedCooked ? { loggedCooked: true } : {}),
      };
    }),
  };
}

export type MulticookProgressBucket =
  | 'checkedMiseKeys'
  | 'checkedIngredientKeys'
  | 'checkedEquipmentKeys'
  | 'completedStepKeys';

export function withMulticookProgressToggled(
  session: MulticookSession,
  bucket: MulticookProgressBucket,
  key: string,
): MulticookSession {
  const current = session.progressState[bucket];
  const exists = current.includes(key);
  const next = exists ? current.filter((k) => k !== key) : [...current, key];
  return {
    ...session,
    progressState: {
      ...session.progressState,
      [bucket]: next,
    },
  };
}
