import {
  buildMulticookAIPayload,
  buildMulticookOverlay,
  createRegistry,
  effectiveCookingEventIds,
  formatDurationClock,
  formatQuantity,
  isMeasured,
  type MealSlot,
  type MulticookPhase,
  type MulticookSession,
  type MulticookSessionStatus,
  type OverlayStep,
  StandardConversions,
  type UnitSystem,
  withMulticookProgressToggled,
  withMulticookRecipeAdded,
  withMulticookRecipeRemoved,
  withMulticookRecipeUpdated,
} from '@cookyourbooks/domain';
import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';

import { useAuth } from '../auth/AuthProvider.js';
import { useToast } from '../components/ToastProvider.js';
import { MultiTimerBar } from '../cook/MultiTimerBar.js';
import { useMultiTimers } from '../cook/useMultiTimers.js';
import { mealSlotLabel } from '../cooking/format.js';
import { useLogCook, useMarkCooked } from '../cooking/queries.js';
import { useGlobalConversionRules, useHouseConversionRules } from '../data/conversions.js';
import { useRecipesByIds, useRecipeSummaries } from '../data/queries.js';
import { cookingEventRepo } from '../data/repos.js';
import type { MulticookSessionRecord } from '../local/repositories.js';
import { useSync } from '../local/SyncProvider.js';
import { cancelMulticookPlan, kickMulticookPlan, startMulticookPlan } from './api.js';
import { getMulticookColor } from './colors.js';
import { useMulticookPlanJob, useSaveMulticookSession } from './queries.js';
import { RecipeMultiPickerDialog } from './RecipeMultiPickerDialog.js';

type WorkspaceTab = 'prep' | 'steps' | 'recipes';

const PHASE_LABELS: Record<MulticookPhase, { title: string; subtitle: string }> = {
  PREHEAT_AND_PREP: {
    title: 'Preheat & Prep',
    subtitle: 'Get heat going and knock out chopping & measuring upfront',
  },
  LONG_COOK: {
    title: 'Start Early (Long / Passive)',
    subtitle: 'Bakes, roasts, and simmers that run while you cook the rest',
  },
  ACTIVE_COOK: {
    title: 'Active Cooking',
    subtitle: 'Hands-on stovetop, assembly, and shorter steps',
  },
  FINISH_AND_SERVE: {
    title: 'Finish & Serve',
    subtitle: 'Rest, garnish, and land everything warm together',
  },
};

const SCALE_PRESETS = [0.5, 1, 1.5, 2, 3] as const;

function todayISO(): string {
  const d = new Date();
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

interface Props {
  session: MulticookSessionRecord;
  onDelete?: () => void;
}

export function MulticookWorkspace({ session, onDelete }: Props) {
  const { user } = useAuth();
  const toast = useToast();
  const { flushOutbox } = useSync();
  const isReadOnly = session.ownerId !== user?.id;

  const [tab, setTab] = useState<WorkspaceTab>('prep');
  const [onlySharedIngredients, setOnlySharedIngredients] = useState(false);
  const [preferredAIPlan, setPreferredAIPlan] = useState<boolean | null>(null);
  const [pickerOpen, setPickerOpen] = useState(false);
  const [editingMeta, setEditingMeta] = useState(false);
  const [aiNoteOpen, setAiNoteOpen] = useState(false);
  const [aiNote, setAiNote] = useState('');
  const [aiStarting, setAiStarting] = useState(false);
  const [finishing, setFinishing] = useState(false);
  const [optimisticSession, setOptimisticSession] = useState<{
    id: string;
    baseUpdatedAt: number;
    session: MulticookSession;
  } | null>(null);

  const liveSession: MulticookSessionRecord =
    optimisticSession &&
    optimisticSession.id === session.id &&
    optimisticSession.baseUpdatedAt === session.updatedAt
      ? { ...session, ...optimisticSession.session }
      : session;

  // Meta edit fields (seeded when user opens Plan details)
  const [draftTitle, setDraftTitle] = useState(session.title);
  const [draftDate, setDraftDate] = useState(session.plannedDate ?? '');
  const [draftSlot, setDraftSlot] = useState<string>(session.mealSlot ?? '');
  const [draftServeTime, setDraftServeTime] = useState(session.targetServeTime ?? '');
  const [draftNotes, setDraftNotes] = useState(session.notes ?? '');

  // Keep screen awake while in Multicook workspace
  useEffect(() => {
    let wakeLock: WakeLockSentinel | null = null;
    const nav = navigator as Navigator & {
      wakeLock?: { request(type: 'screen'): Promise<WakeLockSentinel> };
    };
    const wl = nav.wakeLock;
    if (wl) {
      wl.request('screen')
        .then((lock) => {
          wakeLock = lock;
        })
        .catch(() => {});
    }
    return () => {
      wakeLock?.release().catch(() => {});
    };
  }, []);

  const saveSession = useSaveMulticookSession();
  const markCooked = useMarkCooked();
  const logCook = useLogCook();

  const recipeIds = useMemo(() => session.recipes.map((r) => r.recipeId), [session.recipes]);
  const { data: loadedRecipes = [], isLoading: recipesLoading } = useRecipesByIds(recipeIds);
  const { data: recipeSummaryMap } = useRecipeSummaries(recipeIds);
  const { data: houseRules = [] } = useHouseConversionRules();
  const { data: globalRules = [] } = useGlobalConversionRules();

  const registry = useMemo(
    () =>
      createRegistry([
        ...houseRules.map((h) => ({
          fromUnit: h.fromUnit,
          toUnit: h.toUnit,
          factor: h.factor,
          ...(h.ingredientName ? { ingredientName: h.ingredientName } : {}),
          priority: 'HOUSE' as const,
        })),
        ...globalRules.map((g) => ({
          fromUnit: g.fromUnit,
          toUnit: g.toUnit,
          factor: g.factor,
          ...(g.ingredientName ? { ingredientName: g.ingredientName } : {}),
          priority: 'GLOBAL' as const,
        })),
        ...StandardConversions,
      ]),
    [houseRules, globalRules],
  );

  const recipesById = useMemo(() => new Map(loadedRecipes.map((r) => [r.id, r])), [loadedRecipes]);
  const unavailableRecipeIds = useMemo(
    () =>
      recipesLoading
        ? []
        : session.recipes.filter((r) => !recipesById.has(r.recipeId)).map((r) => r.recipeId),
    [recipesLoading, session.recipes, recipesById],
  );
  const collectionIdByRecipeId = useMemo(() => {
    const map = new Map<string, string>();
    if (recipeSummaryMap) {
      for (const [id, summary] of recipeSummaryMap) {
        map.set(id, summary.collectionId);
      }
    }
    return map;
  }, [recipeSummaryMap]);

  const overlay = useMemo(
    () => buildMulticookOverlay(session.recipes, recipesById, registry),
    [session.recipes, recipesById, registry],
  );

  const linkedIds = useMemo(
    () => overlay.linkedSuggestions.map((s) => s.linkedRecipeId),
    [overlay.linkedSuggestions],
  );
  const { data: linkedSummaryMap } = useRecipeSummaries(linkedIds);
  const linkedTitleById = useMemo(() => {
    const map = new Map<string, string>();
    if (linkedSummaryMap) {
      for (const [id, summary] of linkedSummaryMap) {
        map.set(id, summary.title);
      }
    }
    return map;
  }, [linkedSummaryMap]);

  const { data: planJob } = useMulticookPlanJob(session.id, aiStarting);
  const isJobActive = aiStarting || planJob?.status === 'PENDING' || planJob?.status === 'CLAIMED';
  const useAIPlan = preferredAIPlan ?? Boolean(session.aiPlan);

  const timers = useMultiTimers(`cyb:multicook:timers:${session.id}`);

  const checkedMise = useMemo(
    () => new Set(liveSession.progressState.checkedMiseKeys),
    [liveSession.progressState.checkedMiseKeys],
  );
  const checkedIngredients = useMemo(
    () => new Set(liveSession.progressState.checkedIngredientKeys),
    [liveSession.progressState.checkedIngredientKeys],
  );
  const checkedEquipment = useMemo(
    () => new Set(liveSession.progressState.checkedEquipmentKeys),
    [liveSession.progressState.checkedEquipmentKeys],
  );
  const completedSteps = useMemo(
    () => new Set(liveSession.progressState.completedStepKeys),
    [liveSession.progressState.completedStepKeys],
  );

  function persist(next: MulticookSession) {
    if (isReadOnly) return;
    setOptimisticSession({
      id: session.id,
      baseUpdatedAt: session.updatedAt,
      session: next,
    });
    saveSession.mutate(next);
  }

  function handleSaveMeta() {
    persist({
      ...session,
      title: draftTitle.trim(),
      ...(draftDate ? { plannedDate: draftDate } : { plannedDate: undefined }),
      ...(draftSlot ? { mealSlot: draftSlot as MealSlot } : { mealSlot: undefined }),
      ...(draftServeTime ? { targetServeTime: draftServeTime } : { targetServeTime: undefined }),
      ...(draftNotes.trim() ? { notes: draftNotes.trim() } : { notes: undefined }),
    });
    setEditingMeta(false);
  }

  function handlePickRecipes(selectedIds: string[]) {
    let next: MulticookSession = session;
    const selectedSet = new Set(selectedIds);
    for (const entry of session.recipes) {
      if (!selectedSet.has(entry.recipeId)) {
        next = withMulticookRecipeRemoved(next, entry.recipeId);
      }
    }
    for (const id of selectedIds) {
      next = withMulticookRecipeAdded(next, id);
    }
    persist(next);
    setPickerOpen(false);
  }

  async function handleGenerateAIPlan() {
    if (isReadOnly || overlay.preparedRecipes.length === 0) return;
    setAiStarting(true);
    try {
      // Ensure latest session state is flushed directly to Postgres before starting the AI job
      await saveSession.mutateAsync(session);
      await flushOutbox();
      const payload = buildMulticookAIPayload(session, overlay);
      await startMulticookPlan({
        sessionId: session.id,
        userNote: aiNote.trim() || session.notes || '',
        fingerprint: overlay.fingerprint,
        inputPayload: payload,
      });
      await kickMulticookPlan(session.id).catch(() => {
        // Cron tick still drains it if kick fails
      });
      setAiNoteOpen(false);
      toast.showToast('Generating AI Cook Plan…', 'success');
    } catch (err) {
      toast.showToast(err instanceof Error ? err.message : 'Could not start AI Cook Plan', 'warn');
    } finally {
      setAiStarting(false);
    }
  }

  async function handleCancelAIPlan() {
    if (!planJob) return;
    try {
      await cancelMulticookPlan(planJob.id);
      toast.showToast('Cancelled AI Cook Plan job', 'info');
    } catch (err) {
      toast.showToast(err instanceof Error ? err.message : 'Could not cancel job', 'warn');
    }
  }

  async function handleFinishAndLogAll() {
    if (isReadOnly || finishing || recipesLoading || unavailableRecipeIds.length > 0) return;
    const ownerId = user?.id;
    if (!ownerId) return;
    setFinishing(true);
    try {
      const dateISO = session.plannedDate ?? todayISO();
      const eventRepo = cookingEventRepo(ownerId);
      const updatedRecipes = [...session.recipes];
      const failures: string[] = [];
      let loggedCount = 0;

      for (const { entry, recipe } of overlay.preparedRecipes) {
        if (entry.alreadyCooked || entry.loggedCooked) continue;
        try {
          const linkedIds = effectiveCookingEventIds(entry);
          if (linkedIds.length > 0) {
            const inspected = await eventRepo.inspectLinkedEvents(linkedIds);
            if (inspected.plannedIds.length > 0) {
              for (const eventId of inspected.plannedIds) {
                await markCooked.mutateAsync({ id: eventId, recipe });
              }
              loggedCount += 1;
            } else if (!inspected.hasCooked) {
              await logCook.mutateAsync({
                recipe,
                date: dateISO,
                mealSlot: session.mealSlot,
                occasionNote: session.title || undefined,
              });
              loggedCount += 1;
            }
          } else {
            await logCook.mutateAsync({
              recipe,
              date: dateISO,
              mealSlot: session.mealSlot,
              occasionNote: session.title || undefined,
            });
            loggedCount += 1;
          }
          const idx = updatedRecipes.findIndex((r) => r.recipeId === entry.recipeId);
          if (idx >= 0) {
            const cur = updatedRecipes[idx]!;
            updatedRecipes[idx] = { ...cur, loggedCooked: true };
          }
        } catch (err) {
          failures.push(
            `${recipe.title}: ${err instanceof Error ? err.message : 'could not log cook'}`,
          );
        }
      }

      if (failures.length === 0) {
        await saveSession.mutateAsync({
          ...session,
          recipes: updatedRecipes,
          status: 'COMPLETED',
        });
        toast.showToast(
          loggedCount > 0
            ? `Logged ${loggedCount} ${loggedCount === 1 ? 'recipe' : 'recipes'} as cooked!`
            : 'Marked Multicook session completed.',
          'success',
        );
      } else {
        await saveSession.mutateAsync({
          ...session,
          recipes: updatedRecipes,
        });
        toast.showToast(`Some recipes could not be logged: ${failures.join('; ')}`, 'warn');
      }
    } catch (err) {
      toast.showToast(err instanceof Error ? err.message : 'Could not log cooked recipes', 'warn');
    } finally {
      setFinishing(false);
    }
  }

  function handleRemoveUnavailableRecipes() {
    if (isReadOnly || unavailableRecipeIds.length === 0) return;
    let next: MulticookSession = session;
    for (const id of unavailableRecipeIds) {
      next = withMulticookRecipeRemoved(next, id);
    }
    persist(next);
  }

  const pendingFinishCount = useMemo(
    () =>
      overlay.preparedRecipes.filter((p) => !p.entry.alreadyCooked && !p.entry.loggedCooked).length,
    [overlay.preparedRecipes],
  );

  const deterministicPhaseRuns = useMemo(() => {
    const runs: Array<{ phase: MulticookPhase; steps: OverlayStep[] }> = [];
    for (const step of overlay.timeline) {
      const last = runs[runs.length - 1];
      if (last && last.phase === step.phase) {
        last.steps.push(step);
      } else {
        runs.push({ phase: step.phase, steps: [step] });
      }
    }
    return runs;
  }, [overlay.timeline]);

  const aiPlanStale = Boolean(
    session.aiPlan &&
    session.aiPlanFingerprint &&
    session.aiPlanFingerprint !== overlay.fingerprint,
  );

  const visibleIngredients = onlySharedIngredients
    ? overlay.ingredients.filter((i) => i.isShared)
    : overlay.ingredients;

  const activeStepsCount =
    useAIPlan && session.aiPlan ? session.aiPlan.steps.length : overlay.timeline.length;
  const completedVisibleSteps =
    useAIPlan && session.aiPlan
      ? session.aiPlan.steps.filter((s) => completedSteps.has(`ai:${s.id}`)).length
      : overlay.timeline.filter((s) => completedSteps.has(s.id)).length;

  const displayTitle =
    session.title ||
    overlay.preparedRecipes
      .map((p) => p.recipe.title)
      .slice(0, 2)
      .join(' + ') ||
    'Multicook Session';

  const colorByRecipeId = useMemo(
    () => new Map(session.recipes.map((e) => [e.recipeId, e.colorIndex])),
    [session.recipes],
  );
  const titleByRecipeId = useMemo(
    () => new Map(overlay.preparedRecipes.map((p) => [p.recipe.id, p.recipe.title])),
    [overlay.preparedRecipes],
  );

  return (
    <div className="space-y-5" data-testid="multicook-workspace">
      {/* Header */}
      <div className="rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 p-4 shadow-sm">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="space-y-1">
            <div className="flex flex-wrap items-center gap-2">
              <h1 className="text-xl font-semibold tracking-tight">{displayTitle}</h1>
              <span
                className={`rounded-full px-2 py-0.5 text-xs font-medium ${
                  session.status === 'ACTIVE'
                    ? 'bg-amber-100 text-amber-900 dark:bg-amber-950/60 dark:text-amber-200'
                    : session.status === 'PLANNED'
                      ? 'bg-sky-100 text-sky-900 dark:bg-sky-950/60 dark:text-sky-200'
                      : 'bg-emerald-100 text-emerald-900 dark:bg-emerald-950/60 dark:text-emerald-200'
                }`}
              >
                {session.status === 'ACTIVE'
                  ? 'Cooking'
                  : session.status === 'PLANNED'
                    ? 'Planned'
                    : 'Completed'}
              </span>
              {isReadOnly && (
                <span className="rounded-full bg-stone-100 dark:bg-stone-800 px-2 py-0.5 text-xs text-stone-600 dark:text-stone-400">
                  Household shared · read-only
                </span>
              )}
            </div>
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-stone-500 dark:text-stone-400">
              <span>
                {overlay.preparedRecipes.length}{' '}
                {overlay.preparedRecipes.length === 1 ? 'recipe' : 'recipes'}
              </span>
              <span>·</span>
              <span>{overlay.sharedIngredientCount} shared ingredients</span>
              {overlay.totalBowlCount > 0 && (
                <>
                  <span>·</span>
                  <span>
                    {overlay.totalBowlCount} {overlay.totalBowlCount === 1 ? 'bowl' : 'bowls'}
                  </span>
                </>
              )}
              <span>·</span>
              <span>~{overlay.totalEstimatedMinutes} min est.</span>
              {session.plannedDate && (
                <>
                  <span>·</span>
                  <span>
                    {session.plannedDate}
                    {session.mealSlot ? ` · ${mealSlotLabel(session.mealSlot)}` : ''}
                  </span>
                </>
              )}
              {session.targetServeTime && (
                <>
                  <span>·</span>
                  <span>Serve at {session.targetServeTime}</span>
                </>
              )}
            </div>
            {session.notes && (
              <p className="text-xs italic text-stone-500 dark:text-stone-400">{session.notes}</p>
            )}
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {!isReadOnly && (
              <>
                <button
                  type="button"
                  onClick={() => setPickerOpen(true)}
                  className="rounded-md border border-stone-300 dark:border-stone-600 px-3 py-1.5 text-xs font-medium hover:bg-stone-50 dark:hover:bg-stone-800"
                >
                  + Add / Pick Recipes
                </button>
                <button
                  type="button"
                  onClick={() => {
                    if (!editingMeta) {
                      setDraftTitle(session.title);
                      setDraftDate(session.plannedDate ?? '');
                      setDraftSlot(session.mealSlot ?? '');
                      setDraftServeTime(session.targetServeTime ?? '');
                      setDraftNotes(session.notes ?? '');
                    }
                    setEditingMeta((v) => !v);
                  }}
                  className="rounded-md border border-stone-300 dark:border-stone-600 px-3 py-1.5 text-xs font-medium hover:bg-stone-50 dark:hover:bg-stone-800"
                >
                  {editingMeta ? 'Done editing' : 'Plan details'}
                </button>
                {session.status !== 'COMPLETED' && overlay.preparedRecipes.length > 0 && (
                  <button
                    type="button"
                    onClick={() => void handleFinishAndLogAll()}
                    disabled={finishing || recipesLoading || unavailableRecipeIds.length > 0}
                    data-testid="mark-all-cooked"
                    className="rounded-md bg-emerald-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-emerald-700 disabled:opacity-50"
                  >
                    {finishing
                      ? 'Logging…'
                      : pendingFinishCount > 0
                        ? 'Finish & Log All Cooked'
                        : 'Complete Session'}
                  </button>
                )}
                {session.status === 'COMPLETED' && (
                  <button
                    type="button"
                    onClick={() =>
                      persist({
                        ...session,
                        status: 'ACTIVE',
                        recipes: session.recipes.map((r) => ({
                          recipeId: r.recipeId,
                          scaleFactor: r.scaleFactor,
                          ...(r.unitSystem ? { unitSystem: r.unitSystem } : {}),
                          colorIndex: r.colorIndex,
                        })),
                        progressState: {
                          checkedMiseKeys: [],
                          checkedIngredientKeys: [],
                          checkedEquipmentKeys: [],
                          completedStepKeys: [],
                        },
                      })
                    }
                    className="rounded-md bg-amber-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-amber-700"
                  >
                    Cook Again
                  </button>
                )}
                {onDelete && (
                  <button
                    type="button"
                    onClick={onDelete}
                    className="rounded-md px-2.5 py-1.5 text-xs text-red-600 hover:bg-red-50 dark:text-red-400 dark:hover:bg-red-950/40"
                  >
                    Delete
                  </button>
                )}
              </>
            )}
          </div>
        </div>

        {/* Editable plan metadata */}
        {editingMeta && !isReadOnly && (
          <div className="mt-4 grid grid-cols-1 gap-3 border-t border-stone-200 dark:border-stone-700 pt-4 sm:grid-cols-2 md:grid-cols-4">
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Session name
              </span>
              <input
                type="text"
                value={draftTitle}
                onChange={(e) => setDraftTitle(e.target.value)}
                placeholder="e.g. Sunday Dinner"
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Planned date
              </span>
              <input
                type="date"
                value={draftDate}
                onChange={(e) => setDraftDate(e.target.value)}
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Meal slot
              </span>
              <select
                value={draftSlot}
                onChange={(e) => setDraftSlot(e.target.value)}
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-900 px-2.5 py-1.5 text-sm"
              >
                <option value="">Anytime</option>
                <option value="BREAKFAST">Breakfast</option>
                <option value="LUNCH">Lunch</option>
                <option value="DINNER">Dinner</option>
                <option value="SNACK">Snack</option>
              </select>
            </label>
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Target serve time
              </span>
              <input
                type="time"
                value={draftServeTime}
                onChange={(e) => setDraftServeTime(e.target.value)}
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <label className="text-xs sm:col-span-2 md:col-span-3">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Notes / Kitchen constraints
              </span>
              <input
                type="text"
                value={draftNotes}
                onChange={(e) => setDraftNotes(e.target.value)}
                placeholder="e.g. Only 1 oven and 2 large bowls"
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <div className="flex items-end gap-2">
              <button
                type="button"
                onClick={handleSaveMeta}
                className="rounded-md bg-stone-900 dark:bg-stone-100 px-3 py-1.5 text-xs font-medium text-white dark:text-stone-900"
              >
                Save details
              </button>
              <select
                aria-label="Session status"
                value={session.status}
                onChange={(e) =>
                  persist({ ...session, status: e.target.value as MulticookSessionStatus })
                }
                className="rounded border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-900 px-2 py-1.5 text-xs"
              >
                <option value="PLANNED">Planned</option>
                <option value="ACTIVE">Cooking</option>
                <option value="COMPLETED">Completed</option>
              </select>
            </div>
          </div>
        )}

        {/* Recipe pills + per-recipe scale & unit controls */}
        {overlay.preparedRecipes.length > 0 && (
          <div className="mt-3 flex flex-wrap gap-2 border-t border-stone-100 dark:border-stone-800 pt-3">
            {overlay.preparedRecipes.map(({ entry, recipe }) => {
              const color = getMulticookColor(entry.colorIndex);
              const colId = collectionIdByRecipeId.get(recipe.id);
              return (
                <div
                  key={recipe.id}
                  data-testid="cook-session-recipe"
                  className="flex items-center gap-2 rounded-lg border border-stone-200 dark:border-stone-700 bg-stone-50 dark:bg-stone-800/60 px-2.5 py-1.5 text-xs"
                >
                  <span className={`h-2.5 w-2.5 rounded-full ${color.dot}`} />
                  {colId ? (
                    <Link
                      to={`/collections/${colId}/recipes/${recipe.id}`}
                      className="max-w-[180px] truncate font-medium hover:underline"
                    >
                      {recipe.title}
                    </Link>
                  ) : (
                    <span className="max-w-[180px] truncate font-medium">{recipe.title}</span>
                  )}
                  {!isReadOnly && (
                    <>
                      <select
                        aria-label={`Scale ${recipe.title}`}
                        value={String(entry.scaleFactor)}
                        onChange={(e) =>
                          persist(
                            withMulticookRecipeUpdated(session, recipe.id, {
                              scaleFactor: Number(e.target.value),
                            }),
                          )
                        }
                        className="rounded border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-900 px-1 py-0.5 text-[11px]"
                      >
                        {SCALE_PRESETS.map((f) => (
                          <option key={f} value={String(f)}>
                            {f}×
                          </option>
                        ))}
                      </select>
                      <select
                        aria-label={`Units for ${recipe.title}`}
                        value={entry.unitSystem ?? ''}
                        onChange={(e) =>
                          persist(
                            withMulticookRecipeUpdated(session, recipe.id, {
                              unitSystem: e.target.value ? (e.target.value as UnitSystem) : null,
                            }),
                          )
                        }
                        className="rounded border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-900 px-1 py-0.5 text-[11px]"
                      >
                        <option value="">Orig</option>
                        <option value="IMPERIAL">US</option>
                        <option value="METRIC">Metric</option>
                      </select>
                      <button
                        type="button"
                        onClick={() => persist(withMulticookRecipeRemoved(session, recipe.id))}
                        aria-label={`Remove ${recipe.title}`}
                        className="text-stone-400 dark:text-stone-500 hover:text-red-600 dark:hover:text-red-400"
                      >
                        ×
                      </button>
                    </>
                  )}
                </div>
              );
            })}
          </div>
        )}

        {/* Unavailable / deleted recipes warning */}
        {unavailableRecipeIds.length > 0 && (
          <div className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-amber-300 dark:border-amber-800 bg-amber-50 dark:bg-amber-950/40 px-3 py-2 text-xs text-amber-950 dark:text-amber-100">
            <span>
              {unavailableRecipeIds.length}{' '}
              {unavailableRecipeIds.length === 1 ? 'recipe' : 'recipes'} in this session could not
              be loaded or {unavailableRecipeIds.length === 1 ? 'was' : 'were'} deleted. Remove{' '}
              {unavailableRecipeIds.length === 1 ? 'it' : 'them'} before finishing.
            </span>
            {!isReadOnly && (
              <button
                type="button"
                onClick={handleRemoveUnavailableRecipes}
                className="rounded-md bg-amber-600 px-2.5 py-1 font-medium text-white hover:bg-amber-700"
              >
                Remove unavailable
              </button>
            )}
          </div>
        )}

        {/* Linked sub-recipe quick-add suggestions */}
        {!isReadOnly && overlay.linkedSuggestions.length > 0 && (
          <div className="mt-3 flex flex-wrap items-center gap-2 rounded-lg bg-amber-50/70 dark:bg-amber-950/30 px-3 py-2 text-xs">
            <span className="font-medium text-amber-900 dark:text-amber-200">
              Linked sub-recipes:
            </span>
            {overlay.linkedSuggestions.map((s) => (
              <button
                key={`${s.sourceRecipeId}-${s.linkedRecipeId}`}
                type="button"
                onClick={() => persist(withMulticookRecipeAdded(session, s.linkedRecipeId))}
                className="rounded-full bg-white dark:bg-stone-900 px-2.5 py-1 font-medium text-amber-800 dark:text-amber-300 ring-1 ring-amber-300 dark:ring-amber-700 hover:bg-amber-100 dark:hover:bg-amber-900/40"
              >
                + Add {linkedTitleById.get(s.linkedRecipeId) ?? s.ingredientName}
              </button>
            ))}
          </div>
        )}
      </div>

      {overlay.preparedRecipes.length === 0 ? (
        <div className="rounded-xl border border-dashed border-stone-300 dark:border-stone-700 p-10 text-center">
          <p className="text-sm text-stone-600 dark:text-stone-400">
            No recipes in this Multicook session yet.
          </p>
          {!isReadOnly && (
            <button
              type="button"
              onClick={() => setPickerOpen(true)}
              className="mt-3 rounded-md bg-amber-600 px-4 py-2 text-sm font-medium text-white hover:bg-amber-700"
            >
              Pick recipes to cook together
            </button>
          )}
        </div>
      ) : (
        <>
          {/* Resource / Oven Conflicts Banner */}
          {overlay.conflicts.length > 0 && (
            <div className="space-y-2" data-testid="multicook-conflicts">
              {overlay.conflicts.map((conflict) => (
                <div
                  key={conflict.id}
                  className={`rounded-lg border px-4 py-2.5 text-sm ${
                    conflict.severity === 'WARNING'
                      ? 'border-amber-300 bg-amber-50 text-amber-950 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-100'
                      : 'border-emerald-300 bg-emerald-50 text-emerald-950 dark:border-emerald-800 dark:bg-emerald-950/40 dark:text-emerald-100'
                  }`}
                >
                  <div className="font-semibold">{conflict.title}</div>
                  <div className="mt-0.5 text-xs opacity-90">{conflict.detail}</div>
                </div>
              ))}
            </div>
          )}

          {/* Workspace Mode Switcher + AI Cook Plan trigger */}
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div
              className="inline-flex rounded-lg bg-stone-100 dark:bg-stone-800 p-1 text-sm"
              role="tablist"
            >
              {(
                [
                  ['prep', `Prep & Overlay (${overlay.ingredients.length})`],
                  ['steps', `Overlaid Steps (${completedVisibleSteps}/${activeStepsCount})`],
                  ['recipes', `By Recipe (${overlay.preparedRecipes.length})`],
                ] as const
              ).map(([key, label]) => (
                <button
                  key={key}
                  type="button"
                  role="tab"
                  aria-selected={tab === key}
                  onClick={() => setTab(key)}
                  className={`rounded-md px-3 py-1.5 text-xs font-medium transition sm:text-sm ${
                    tab === key
                      ? 'bg-white dark:bg-stone-900 text-stone-900 dark:text-stone-100 shadow-sm'
                      : 'text-stone-600 dark:text-stone-400 hover:text-stone-900 dark:hover:text-stone-100'
                  }`}
                >
                  {label}
                </button>
              ))}
            </div>

            {!isReadOnly && (
              <div className="flex items-center gap-2">
                {isJobActive ? (
                  <div className="flex items-center gap-2 rounded-lg bg-purple-50 dark:bg-purple-950/40 px-3 py-1.5 text-xs text-purple-900 dark:text-purple-200 ring-1 ring-purple-200 dark:ring-purple-800">
                    <span className="inline-block h-2 w-2 animate-ping rounded-full bg-purple-500" />
                    <span>Building AI Cook Plan…</span>
                    {planJob && (
                      <button
                        type="button"
                        onClick={() => void handleCancelAIPlan()}
                        className="underline"
                      >
                        Cancel
                      </button>
                    )}
                  </div>
                ) : (
                  <button
                    type="button"
                    onClick={() => setAiNoteOpen((v) => !v)}
                    className="rounded-lg border border-purple-300 dark:border-purple-700 bg-purple-50/70 dark:bg-purple-950/30 px-3 py-1.5 text-xs font-medium text-purple-900 dark:text-purple-200 hover:bg-purple-100 dark:hover:bg-purple-950/60"
                  >
                    ✨ {session.aiPlan ? 'Regenerate AI Cook Plan' : 'Generate AI Cook Plan'}
                  </button>
                )}
              </div>
            )}
          </div>

          {aiNoteOpen && !isReadOnly && (
            <div className="rounded-lg border border-purple-200 dark:border-purple-800 bg-purple-50/40 dark:bg-purple-950/20 p-3 text-sm">
              <div className="flex flex-wrap items-center gap-2">
                <input
                  type="text"
                  value={aiNote}
                  onChange={(e) => setAiNote(e.target.value)}
                  placeholder="Optional constraints (e.g. 1 oven, 2 bowls, serve at 7pm)…"
                  className="flex-1 min-w-[220px] rounded-md border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-900 px-3 py-1.5 text-xs"
                />
                <button
                  type="button"
                  onClick={() => void handleGenerateAIPlan()}
                  className="rounded-md bg-purple-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-purple-700"
                >
                  Run AI Planner
                </button>
                <button
                  type="button"
                  onClick={() => setAiNoteOpen(false)}
                  className="px-2 text-xs text-stone-500"
                >
                  Cancel
                </button>
              </div>
              <p className="mt-1.5 text-xs text-stone-500 dark:text-stone-400">
                Uses your configured LLM key in Settings to synthesize vessel reuse, shared prep
                callouts, oven strategy, and an interleaved step timeline.
              </p>
            </div>
          )}

          {planJob?.status === 'FAILED' &&
            planJob.lastError &&
            planJob.lastError !== 'CANCELLED' && (
              <div className="rounded-lg border border-red-200 bg-red-50 dark:border-red-900 dark:bg-red-950/40 px-3 py-2 text-xs text-red-800 dark:text-red-200">
                AI Cook Plan failed: {planJob.lastError}
              </div>
            )}

          {aiPlanStale && (
            <div className="rounded-lg border border-amber-200 bg-amber-50 dark:border-amber-800 dark:bg-amber-950/30 px-3 py-2 text-xs text-amber-900 dark:text-amber-200">
              Recipes or scales changed since the AI Cook Plan was generated. Regenerate to refresh
              the AI timeline, or switch to the live deterministic overlay.
            </div>
          )}

          {/* Shared concurrent timers strip */}
          <MultiTimerBar
            timers={timers.timers}
            nowMs={timers.nowMs}
            onAdd={(label, secs) => timers.addTimer(label, secs)}
            onToggle={timers.toggleTimer}
            onAddMinute={timers.addMinute}
            onRemove={timers.removeTimer}
            onClearFinished={timers.clearFinished}
          />

          {/* TAB 1: PREP & MISE EN PLACE OVERLAY */}
          {tab === 'prep' && (
            <div className="grid grid-cols-1 gap-5 lg:grid-cols-3">
              {/* Left 2 cols: Consolidated Ingredients Overlay */}
              <section className="lg:col-span-2 space-y-3" data-testid="combined-ingredients">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div>
                    <h2 className="text-base font-semibold">Mise en Place · Ingredients Overlay</h2>
                    <p className="text-xs text-stone-500 dark:text-stone-400">
                      Shared pantry staples are grouped first so you pull them out once across
                      recipes.
                    </p>
                  </div>
                  <label className="flex items-center gap-1.5 text-xs text-stone-600 dark:text-stone-400">
                    <input
                      type="checkbox"
                      checked={onlySharedIngredients}
                      onChange={(e) => setOnlySharedIngredients(e.target.checked)}
                      className="accent-amber-600"
                    />
                    Shared only ({overlay.sharedIngredientCount})
                  </label>
                </div>

                {/* Optional AI Shared Prep Callouts */}
                {session.aiPlan && session.aiPlan.sharedPrepCallouts.length > 0 && (
                  <div className="rounded-lg border border-purple-200 dark:border-purple-800 bg-purple-50/50 dark:bg-purple-950/20 p-3 space-y-1.5">
                    <div className="text-xs font-semibold text-purple-900 dark:text-purple-200">
                      ✨ AI Shared Prep Callouts
                    </div>
                    {session.aiPlan.sharedPrepCallouts.map((c, idx) => (
                      <div key={idx} className="text-xs text-stone-700 dark:text-stone-300">
                        <span className="font-medium">{c.ingredient}</span>
                        {c.totalText ? ` (${c.totalText})` : ''}: {c.tip}
                      </div>
                    ))}
                  </div>
                )}

                <ul className="divide-y divide-stone-200 dark:divide-stone-700 rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900">
                  {visibleIngredients.map((group) => {
                    const checked = checkedMise.has(group.key);
                    return (
                      <li key={group.key} className="px-4 py-3">
                        <div className="flex items-start gap-3">
                          <input
                            type="checkbox"
                            checked={checked}
                            disabled={isReadOnly}
                            onChange={() =>
                              persist(
                                withMulticookProgressToggled(
                                  liveSession,
                                  'checkedMiseKeys',
                                  group.key,
                                ),
                              )
                            }
                            aria-label={`Mark ${group.displayName} ready`}
                            className="mt-1 h-4 w-4 shrink-0 accent-amber-600"
                          />
                          <div className="min-w-0 flex-1">
                            <div className="flex flex-wrap items-center gap-2">
                              <span
                                className={`text-sm font-semibold ${
                                  checked ? 'line-through text-stone-400 dark:text-stone-500' : ''
                                }`}
                              >
                                {group.combinedQuantityText !== 'as needed' && (
                                  <span className="text-amber-700 dark:text-amber-300">
                                    {group.combinedQuantityText}{' '}
                                  </span>
                                )}
                                {group.displayName}
                              </span>
                              {group.isShared && (
                                <span className="rounded-full bg-amber-100 dark:bg-amber-950/70 px-2 py-0.5 text-[11px] font-semibold text-amber-900 dark:text-amber-200">
                                  Shared ×{group.recipeIds.length}
                                </span>
                              )}
                            </div>

                            {/* Per-recipe breakdown */}
                            <div className="mt-1.5 flex flex-wrap gap-1.5">
                              {group.contributions.map((c) => {
                                const theme = getMulticookColor(c.colorIndex);
                                return (
                                  <span
                                    key={`${c.recipeId}:${c.ingredientId}`}
                                    className={`inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-xs ${theme.pill}`}
                                  >
                                    <span className={`h-1.5 w-1.5 rounded-full ${theme.dot}`} />
                                    <span className="font-medium">{c.recipeTitle}:</span>
                                    <span>{c.quantityText}</span>
                                    {c.preparation && (
                                      <span className="opacity-80">({c.preparation})</span>
                                    )}
                                  </span>
                                );
                              })}
                            </div>

                            {group.batchPrepHint && (
                              <p className="mt-1 text-xs font-medium text-emerald-700 dark:text-emerald-400">
                                ↳ {group.batchPrepHint}
                              </p>
                            )}
                          </div>
                        </div>
                      </li>
                    );
                  })}
                </ul>
              </section>

              {/* Right col: Bowls, Vessels & Equipment Rollup */}
              <section className="space-y-3" data-testid="multicook-equipment">
                <div>
                  <h2 className="text-base font-semibold">Bowls & Equipment</h2>
                  <p className="text-xs text-stone-500 dark:text-stone-400">
                    Pull out the right vessels upfront across all recipes.
                  </p>
                </div>

                {session.aiPlan && session.aiPlan.vesselPlan.length > 0 && (
                  <div className="rounded-xl border border-purple-200 dark:border-purple-800 bg-purple-50/50 dark:bg-purple-950/20 p-3 space-y-2">
                    <div className="text-xs font-semibold text-purple-900 dark:text-purple-200">
                      ✨ AI Vessel & Reuse Plan
                    </div>
                    {session.aiPlan.vesselPlan.map((v, idx) => (
                      <div key={idx} className="text-xs">
                        <span className="font-semibold">
                          {v.count}× {v.size ? `${v.size} ` : ''}
                          {v.name}
                        </span>
                        {v.reuseNote && (
                          <div className="text-stone-600 dark:text-stone-400">{v.reuseNote}</div>
                        )}
                      </div>
                    ))}
                  </div>
                )}

                {overlay.equipment.length === 0 ? (
                  <p className="rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 p-4 text-xs text-stone-500">
                    No specific bowls or cookware mentioned in these recipes.
                  </p>
                ) : (
                  <ul className="divide-y divide-stone-200 dark:divide-stone-700 rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900">
                    {overlay.equipment.map((item) => {
                      const checked = checkedEquipment.has(item.key);
                      return (
                        <li key={item.key} className="px-3.5 py-2.5">
                          <label className="flex cursor-pointer items-start gap-2.5 text-sm">
                            <input
                              type="checkbox"
                              checked={checked}
                              disabled={isReadOnly}
                              onChange={() =>
                                persist(
                                  withMulticookProgressToggled(
                                    liveSession,
                                    'checkedEquipmentKeys',
                                    item.key,
                                  ),
                                )
                              }
                              className="mt-1 h-4 w-4 shrink-0 accent-amber-600"
                            />
                            <div className="min-w-0 flex-1">
                              <div className="flex items-center gap-2">
                                <span
                                  className={`font-medium ${
                                    checked ? 'line-through text-stone-400 dark:text-stone-500' : ''
                                  }`}
                                >
                                  {item.recommendedCount > 1 ? `${item.recommendedCount}× ` : ''}
                                  {item.name}
                                </span>
                                {item.isShared && (
                                  <span className="rounded-full bg-stone-100 dark:bg-stone-800 px-1.5 py-0.5 text-[10px] font-medium text-stone-600 dark:text-stone-300">
                                    {item.recipeIds.length} recipes
                                  </span>
                                )}
                              </div>
                              {item.sizeBreakdown.length > 0 && (
                                <div className="mt-1 flex flex-wrap gap-1">
                                  {item.sizeBreakdown.map((sz) => (
                                    <span
                                      key={sz.size}
                                      className="rounded bg-stone-100 dark:bg-stone-800 px-1.5 py-0.5 text-[11px] text-stone-700 dark:text-stone-300"
                                    >
                                      {sz.count} {sz.size}
                                    </span>
                                  ))}
                                </div>
                              )}
                              {item.notes && (
                                <p className="mt-1 text-xs text-amber-700 dark:text-amber-300">
                                  {item.notes}
                                </p>
                              )}
                              <div className="mt-1 flex flex-wrap gap-1">
                                {item.recipeIds.map((rid) => {
                                  const theme = getMulticookColor(colorByRecipeId.get(rid) ?? 0);
                                  return (
                                    <span
                                      key={rid}
                                      className="inline-flex items-center gap-1 text-[11px] text-stone-500 dark:text-stone-400"
                                    >
                                      <span className={`h-1.5 w-1.5 rounded-full ${theme.dot}`} />
                                      {titleByRecipeId.get(rid) ?? 'Recipe'}
                                    </span>
                                  );
                                })}
                              </div>
                            </div>
                          </label>
                        </li>
                      );
                    })}
                  </ul>
                )}
              </section>
            </div>
          )}

          {/* TAB 2: OVERLAID STEPS TIMELINE */}
          {tab === 'steps' && (
            <section className="space-y-4" data-testid="multicook-timeline">
              {session.aiPlan && (
                <div className="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 px-3.5 py-2.5 text-xs">
                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      onClick={() => setPreferredAIPlan(true)}
                      className={`rounded-md px-2.5 py-1 font-medium ${
                        useAIPlan
                          ? 'bg-purple-600 text-white'
                          : 'bg-stone-100 dark:bg-stone-800 text-stone-700 dark:text-stone-300'
                      }`}
                    >
                      ✨ AI Master Plan
                    </button>
                    <button
                      type="button"
                      onClick={() => setPreferredAIPlan(false)}
                      className={`rounded-md px-2.5 py-1 font-medium ${
                        !useAIPlan
                          ? 'bg-stone-900 dark:bg-stone-100 text-white dark:text-stone-900'
                          : 'bg-stone-100 dark:bg-stone-800 text-stone-700 dark:text-stone-300'
                      }`}
                    >
                      Smart Offline Overlay
                    </button>
                  </div>
                  {useAIPlan && session.aiPlan.summary && (
                    <span className="text-stone-600 dark:text-stone-400">
                      {session.aiPlan.summary}
                    </span>
                  )}
                </div>
              )}

              {useAIPlan && session.aiPlan ? (
                <div className="space-y-3">
                  {session.aiPlan.ovenStrategy && (
                    <div className="rounded-lg border border-purple-200 dark:border-purple-800 bg-purple-50/50 dark:bg-purple-950/20 px-4 py-2.5 text-xs text-purple-950 dark:text-purple-100">
                      <span className="font-semibold">Oven strategy: </span>
                      {session.aiPlan.ovenStrategy}
                    </div>
                  )}
                  {session.aiPlan.steps.map((step, idx) => {
                    const stepKey = `ai:${step.id}`;
                    const done = completedSteps.has(stepKey);
                    const firstColor = getMulticookColor(
                      colorByRecipeId.get(step.recipeIds[0] ?? '') ?? 0,
                    );
                    return (
                      <div
                        key={step.id}
                        className={`rounded-xl border border-stone-200 dark:border-stone-700 border-l-4 ${firstColor.border} bg-white dark:bg-stone-900 p-4 shadow-sm ${
                          done ? 'opacity-60' : ''
                        }`}
                      >
                        <div className="flex items-start gap-3">
                          <input
                            type="checkbox"
                            checked={done}
                            disabled={isReadOnly}
                            onChange={() =>
                              persist(
                                withMulticookProgressToggled(
                                  liveSession,
                                  'completedStepKeys',
                                  stepKey,
                                ),
                              )
                            }
                            className="mt-1 h-4 w-4 shrink-0 accent-amber-600"
                          />
                          <div className="min-w-0 flex-1 space-y-2">
                            <div className="flex flex-wrap items-center gap-2 text-xs">
                              <span className="font-mono font-semibold text-stone-400 dark:text-stone-500">
                                #{idx + 1}
                              </span>
                              {step.offsetMinutes !== null && step.offsetMinutes !== undefined && (
                                <span className="rounded bg-stone-100 dark:bg-stone-800 px-1.5 py-0.5 font-mono text-[11px]">
                                  T+{step.offsetMinutes}m
                                </span>
                              )}
                              {step.recipeIds.map((rid) => {
                                const c = getMulticookColor(colorByRecipeId.get(rid) ?? 0);
                                return (
                                  <span
                                    key={rid}
                                    className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 font-medium ${c.pill}`}
                                  >
                                    <span className={`h-1.5 w-1.5 rounded-full ${c.dot}`} />
                                    {titleByRecipeId.get(rid) ?? 'Recipe'}
                                  </span>
                                );
                              })}
                              {step.temperature && (
                                <span className="rounded bg-red-50 dark:bg-red-950/50 px-1.5 py-0.5 font-semibold text-red-700 dark:text-red-300">
                                  {step.temperature.value}°
                                  {step.temperature.unit === 'FAHRENHEIT' ? 'F' : 'C'}
                                </span>
                              )}
                            </div>

                            <div className={`font-semibold text-sm ${done ? 'line-through' : ''}`}>
                              {step.title}
                            </div>
                            <p
                              className={`text-sm leading-relaxed text-stone-700 dark:text-stone-300 ${
                                done ? 'line-through' : ''
                              }`}
                            >
                              {step.instruction}
                            </p>

                            {step.whyNow && (
                              <p className="text-xs italic text-stone-500 dark:text-stone-400">
                                Why now: {step.whyNow}
                              </p>
                            )}

                            <div className="flex flex-wrap items-center gap-2 pt-1">
                              {step.ingredientsUsed.map((ing, i) => (
                                <span
                                  key={i}
                                  className="rounded-full bg-amber-50 dark:bg-amber-950/40 px-2.5 py-0.5 text-xs text-amber-900 dark:text-amber-200 ring-1 ring-amber-200/80 dark:ring-amber-800"
                                >
                                  {ing}
                                </span>
                              ))}
                              {step.equipmentUsed.map((eq, i) => (
                                <span
                                  key={i}
                                  className="rounded-full bg-stone-100 dark:bg-stone-800 px-2.5 py-0.5 text-xs text-stone-600 dark:text-stone-300"
                                >
                                  🥣 {eq}
                                </span>
                              ))}
                              {step.durationSec && step.durationSec > 0 && (
                                <button
                                  type="button"
                                  onClick={() =>
                                    timers.addTimer(
                                      step.title,
                                      step.durationSec!,
                                      colorByRecipeId.get(step.recipeIds[0] ?? ''),
                                    )
                                  }
                                  className="rounded-md bg-amber-600 px-2.5 py-1 text-xs font-medium text-white hover:bg-amber-700"
                                >
                                  ⏱ Start {formatDurationClock(step.durationSec)}
                                </button>
                              )}
                            </div>
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              ) : (
                // Deterministic Dependency-Preserving Overlaid Timeline (rendered in exact topological order)
                <div className="space-y-6">
                  {deterministicPhaseRuns.map((run, runIdx) => {
                    const meta = PHASE_LABELS[run.phase];
                    return (
                      <div key={`${run.phase}-${runIdx}`} className="space-y-2.5">
                        <div>
                          <h3 className="text-sm font-semibold text-stone-800 dark:text-stone-200">
                            {meta.title}
                          </h3>
                          <p className="text-xs text-stone-500 dark:text-stone-400">
                            {meta.subtitle}
                          </p>
                        </div>
                        <div className="space-y-2.5">
                          {run.steps.map((step) => {
                            const done = completedSteps.has(step.id);
                            const color = getMulticookColor(step.colorIndex);
                            return (
                              <div
                                key={step.id}
                                className={`rounded-xl border border-stone-200 dark:border-stone-700 border-l-4 ${color.border} bg-white dark:bg-stone-900 p-4 shadow-sm ${
                                  done ? 'opacity-60' : ''
                                }`}
                              >
                                <div className="flex items-start gap-3">
                                  <input
                                    type="checkbox"
                                    checked={done}
                                    disabled={isReadOnly}
                                    onChange={() =>
                                      persist(
                                        withMulticookProgressToggled(
                                          liveSession,
                                          'completedStepKeys',
                                          step.id,
                                        ),
                                      )
                                    }
                                    aria-label={`Mark ${step.recipeTitle} step ${step.stepNumber} done`}
                                    className="mt-1 h-4 w-4 shrink-0 accent-amber-600"
                                  />
                                  <div className="min-w-0 flex-1 space-y-2">
                                    <div className="flex flex-wrap items-center gap-2 text-xs">
                                      <span
                                        className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 font-medium ${color.pill}`}
                                      >
                                        <span className={`h-1.5 w-1.5 rounded-full ${color.dot}`} />
                                        {step.recipeTitle} · Step {step.stepNumber}/
                                        {step.totalStepsInRecipe}
                                      </span>
                                      <span className="rounded bg-stone-100 dark:bg-stone-800 px-1.5 py-0.5 font-mono text-[11px] text-stone-600 dark:text-stone-400">
                                        ~T+{step.suggestedStartMinutes}m
                                      </span>
                                      {step.temperature && (
                                        <span className="rounded bg-red-50 dark:bg-red-950/50 px-1.5 py-0.5 font-semibold text-red-700 dark:text-red-300">
                                          {step.temperature.value}°
                                          {step.temperature.unit === 'FAHRENHEIT' ? 'F' : 'C'}
                                        </span>
                                      )}
                                    </div>

                                    <p
                                      className={`text-sm leading-relaxed ${
                                        done
                                          ? 'line-through text-stone-400 dark:text-stone-500'
                                          : ''
                                      }`}
                                    >
                                      {step.text}
                                    </p>

                                    {step.ingredientRefs.length > 0 && (
                                      <div className="flex flex-wrap gap-1.5">
                                        {step.ingredientRefs.map((ref) => (
                                          <span
                                            key={ref.ingredientId}
                                            className={`inline-flex items-center gap-1 rounded-full px-2.5 py-0.5 text-xs ${
                                              ref.isShared
                                                ? 'bg-amber-100 text-amber-950 dark:bg-amber-950/60 dark:text-amber-200 ring-1 ring-amber-300 dark:ring-amber-700'
                                                : 'bg-stone-100 text-stone-700 dark:bg-stone-800 dark:text-stone-300'
                                            }`}
                                            title={
                                              ref.isShared
                                                ? `Also used in ${ref.otherRecipeTitles.join(', ')}`
                                                : undefined
                                            }
                                          >
                                            {ref.quantityText && (
                                              <span className="font-medium">
                                                {ref.quantityText}
                                              </span>
                                            )}
                                            <span>{ref.name}</span>
                                            {ref.isShared && (
                                              <span className="text-[10px] opacity-80">
                                                (shared)
                                              </span>
                                            )}
                                          </span>
                                        ))}
                                      </div>
                                    )}

                                    {step.durations.length > 0 && (
                                      <div className="flex flex-wrap gap-1.5 pt-0.5">
                                        {step.durations.map((d) => (
                                          <button
                                            key={d.seconds}
                                            type="button"
                                            onClick={() =>
                                              timers.addTimer(
                                                `${step.recipeTitle} · ${d.label}`,
                                                d.seconds,
                                                step.colorIndex,
                                              )
                                            }
                                            className="rounded-md border border-amber-300 dark:border-amber-700 bg-amber-50 dark:bg-amber-950/40 px-2.5 py-1 text-xs font-medium text-amber-900 dark:text-amber-200 hover:bg-amber-100 dark:hover:bg-amber-900/60"
                                          >
                                            ⏱ {d.label}
                                          </button>
                                        ))}
                                      </div>
                                    )}

                                    {step.notes && (
                                      <p className="text-xs italic text-stone-500 dark:text-stone-400">
                                        {step.notes}
                                      </p>
                                    )}
                                  </div>
                                </div>
                              </div>
                            );
                          })}
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
            </section>
          )}

          {/* TAB 3: BY RECIPE / SIDE-BY-SIDE */}
          {tab === 'recipes' && (
            <section
              className="grid grid-cols-1 gap-4 md:grid-cols-2"
              data-testid="cook-session-recipes"
            >
              {overlay.preparedRecipes.map(({ entry, recipe }) => {
                const color = getMulticookColor(entry.colorIndex);
                const colId = collectionIdByRecipeId.get(recipe.id);
                return (
                  <article
                    key={recipe.id}
                    data-testid="multicook-recipe-card"
                    className={`rounded-xl border border-stone-200 dark:border-stone-700 border-t-4 ${color.border.replace('border-l-', 'border-t-')} bg-white dark:bg-stone-900 p-4 shadow-sm space-y-4`}
                  >
                    <div className="flex items-start justify-between gap-2">
                      <div>
                        <h3 className="font-semibold">{recipe.title}</h3>
                        <p className="text-xs text-stone-500 dark:text-stone-400">
                          {entry.scaleFactor !== 1 ? `${entry.scaleFactor}× scaled · ` : ''}
                          {recipe.ingredients.length} ingredients · {recipe.instructions.length}{' '}
                          steps
                        </p>
                      </div>
                      {colId && (
                        <Link
                          to={`/collections/${colId}/recipes/${recipe.id}/cook`}
                          className="shrink-0 rounded-md border border-stone-300 dark:border-stone-600 px-2.5 py-1 text-xs font-medium hover:bg-stone-50 dark:hover:bg-stone-800"
                        >
                          Cook Mode →
                        </Link>
                      )}
                    </div>

                    <div>
                      <h4 className="mb-1.5 text-xs font-semibold uppercase tracking-wide text-stone-500">
                        Ingredients
                      </h4>
                      <ul className="space-y-1 text-sm">
                        {recipe.ingredients.map((ing) => {
                          const key = `${recipe.id}:${ing.id}`;
                          const checked = checkedIngredients.has(key);
                          return (
                            <li key={ing.id} className="flex items-start gap-2">
                              <input
                                type="checkbox"
                                checked={checked}
                                disabled={isReadOnly}
                                onChange={() =>
                                  persist(
                                    withMulticookProgressToggled(
                                      liveSession,
                                      'checkedIngredientKeys',
                                      key,
                                    ),
                                  )
                                }
                                className="mt-1 h-3.5 w-3.5 shrink-0 accent-amber-600"
                              />
                              <span
                                className={
                                  checked ? 'line-through text-stone-400 dark:text-stone-500' : ''
                                }
                              >
                                {isMeasured(ing) && (
                                  <span className="font-medium">
                                    {formatQuantity(ing.quantity)}{' '}
                                  </span>
                                )}
                                {ing.name}
                                {ing.preparation && (
                                  <span className="text-stone-500">, {ing.preparation}</span>
                                )}
                              </span>
                            </li>
                          );
                        })}
                      </ul>
                    </div>

                    <div>
                      <h4 className="mb-1.5 text-xs font-semibold uppercase tracking-wide text-stone-500">
                        Steps
                      </h4>
                      <ol className="space-y-2 text-sm">
                        {recipe.instructions.map((step) => {
                          const key = `${recipe.id}:${step.id}`;
                          const done = completedSteps.has(key);
                          return (
                            <li key={step.id} className="flex items-start gap-2">
                              <input
                                type="checkbox"
                                checked={done}
                                disabled={isReadOnly}
                                onChange={() =>
                                  persist(
                                    withMulticookProgressToggled(
                                      liveSession,
                                      'completedStepKeys',
                                      key,
                                    ),
                                  )
                                }
                                className="mt-1 h-3.5 w-3.5 shrink-0 accent-amber-600"
                              />
                              <span
                                className={
                                  done ? 'line-through text-stone-400 dark:text-stone-500' : ''
                                }
                              >
                                <span className="font-semibold text-amber-700 dark:text-amber-300">
                                  {step.stepNumber}.{' '}
                                </span>
                                {step.text}
                              </span>
                            </li>
                          );
                        })}
                      </ol>
                    </div>
                  </article>
                );
              })}
            </section>
          )}
        </>
      )}

      {pickerOpen && (
        <RecipeMultiPickerDialog
          initialSelectedIds={recipeIds}
          onConfirm={handlePickRecipes}
          onClose={() => setPickerOpen(false)}
        />
      )}
    </div>
  );
}
