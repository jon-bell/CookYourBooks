import {
  createMulticookSession,
  type MealSlot,
  type MulticookRecipeEntry,
  withMulticookRecipeAdded,
} from '@cookyourbooks/domain';
import { useEffect, useMemo, useRef, useState } from 'react';
import { Link, useParams, useSearchParams } from 'react-router-dom';

import { useAuth } from '../auth/AuthProvider.js';
import { LoadingState } from '../components/LoadingState.js';
import { selectedDateLabel } from '../cooking/CalendarMonth.js';
import { mealSlotLabel } from '../cooking/format.js';
import { useCookingCalendar } from '../cooking/queries.js';
import { multicookSessionRepo } from '../data/repos.js';
import type { CalendarEntry, MulticookSessionRecord } from '../local/repositories.js';
import { MulticookWorkspace } from '../multicook/MulticookWorkspace.js';
import { useMulticookSession, useSaveMulticookSession } from '../multicook/queries.js';

/**
 * Cook several recipes planned on one day together via Multicook.
 * Finds or hydrates a synced MulticookSession backed by the day's planned
 * CookingEvents so the user immediately gets ingredient overlaying, bowl &
 * equipment counts, oven-conflict detection, unified steps, and shared timers.
 */
export function CookSessionPage() {
  const { user } = useAuth();
  const { date } = useParams();
  const [searchParams] = useSearchParams();
  const slot = searchParams.get('slot');
  const day = date ?? '';

  const { data: allEntries = [], isLoading } = useCookingCalendar({ start: day, end: day });
  const entries = useMemo(
    () => (slot ? allEntries.filter((e) => e.mealSlot === slot) : allEntries),
    [allEntries, slot],
  );

  const [sessionId, setSessionId] = useState<string | undefined>(undefined);
  const { mutateAsync: saveMulticookSession } = useSaveMulticookSession();
  const hydratedKeyRef = useRef<string>('');

  const recipeEntries = useMemo(() => {
    const seen = new Set<string>();
    const out: MulticookRecipeEntry[] = [];
    for (const e of entries) {
      if (!e.recipeId || seen.has(e.recipeId)) continue;
      seen.add(e.recipeId);
      out.push({
        recipeId: e.recipeId,
        scaleFactor: 1,
        colorIndex: out.length % 6,
        ...(e.status === 'PLANNED' ? { cookingEventId: e.id } : {}),
      });
    }
    return out;
  }, [entries]);

  const hydrationKey = `${user?.id ?? ''}|${day}|${slot ?? ''}|${recipeEntries.map((r) => r.recipeId).join(',')}`;

  useEffect(() => {
    if (!user || isLoading || recipeEntries.length === 0) return;
    if (hydratedKeyRef.current === hydrationKey) return;

    const state = { cancelled: false };
    void (async () => {
      const repo = multicookSessionRepo(user.id);
      const existing = await repo.findByPlannedDate(day, slot);
      if (state.cancelled) return;
      if (existing) {
        let next: MulticookSessionRecord = existing;
        let changed = false;
        for (const r of recipeEntries) {
          if (!next.recipes.some((er) => er.recipeId === r.recipeId)) {
            next = {
              ...withMulticookRecipeAdded(next, r.recipeId, {
                cookingEventId: r.cookingEventId,
              }),
              ownerId: existing.ownerId,
              sharedWithHouseholdId: existing.sharedWithHouseholdId,
              updatedAt: existing.updatedAt,
            };
            changed = true;
          }
        }
        if (changed) await saveMulticookSession(next);
        if (!state.cancelled) {
          hydratedKeyRef.current = hydrationKey;
          setSessionId(existing.id);
        }
        return;
      }

      const label = slot
        ? `${selectedDateLabel(day)} · ${mealSlotLabel(slot as CalendarEntry['mealSlot'])}`
        : selectedDateLabel(day);
      const created = createMulticookSession({
        title: label,
        status: 'ACTIVE',
        plannedDate: day,
        ...(slot ? { mealSlot: slot as MealSlot } : {}),
        recipes: recipeEntries,
      });
      await saveMulticookSession(created);
      if (!state.cancelled) {
        hydratedKeyRef.current = hydrationKey;
        setSessionId(created.id);
      }
    })();

    return () => {
      state.cancelled = true;
    };
  }, [user, isLoading, hydrationKey, day, slot, recipeEntries, saveMulticookSession]);

  const { data: session } = useMulticookSession(sessionId);

  if (isLoading) return <LoadingState surface="cook-session" />;

  if (entries.length === 0) {
    return (
      <div className="mx-auto max-w-4xl space-y-4 p-4">
        <div className="flex items-center justify-between">
          <h1 className="text-2xl font-semibold">Multicook</h1>
          <Link
            to="/cooking"
            className="text-sm text-stone-600 hover:underline dark:text-stone-400"
          >
            ← Calendar
          </Link>
        </div>
        <p className="text-sm text-stone-500">Nothing planned or cooked for this selection.</p>
      </div>
    );
  }

  if (!session) return <LoadingState surface="cook-session" />;

  return (
    <div className="space-y-4">
      <div className="flex items-center justify-between">
        <Link to="/cooking" className="text-sm text-stone-600 hover:underline dark:text-stone-400">
          ← Calendar
        </Link>
        <Link
          to="/multicook"
          className="text-sm text-amber-700 hover:underline dark:text-amber-300"
        >
          All Multicook sessions →
        </Link>
      </div>
      <MulticookWorkspace session={session} />
    </div>
  );
}
