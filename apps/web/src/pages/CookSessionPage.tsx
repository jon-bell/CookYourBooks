import {
  createMulticookSession,
  type MealSlot,
  type MulticookCalendarRecipeLink,
  type MulticookRecipeEntry,
  withMulticookCalendarReconciled,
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

  const { calendarLinks, recipeEntries } = useMemo(() => {
    const byRecipe = new Map<string, { plannedEventIds: string[]; hasOwnedCooked: boolean }>();
    const order: string[] = [];
    for (const e of entries) {
      if (!e.recipeId) continue;
      let acc = byRecipe.get(e.recipeId);
      if (!acc) {
        acc = { plannedEventIds: [], hasOwnedCooked: false };
        byRecipe.set(e.recipeId, acc);
        order.push(e.recipeId);
      }
      if (e.ownerId === user?.id) {
        if (e.status === 'PLANNED') {
          acc.plannedEventIds.push(e.id);
        } else {
          acc.hasOwnedCooked = true;
        }
      }
    }

    const links: MulticookCalendarRecipeLink[] = order.map((recipeId) => {
      const acc = byRecipe.get(recipeId)!;
      return {
        recipeId,
        cookingEventIds: acc.plannedEventIds,
        alreadyCooked: acc.plannedEventIds.length === 0 && acc.hasOwnedCooked,
      };
    });

    const initialEntries: MulticookRecipeEntry[] = links.map((link, idx) => ({
      recipeId: link.recipeId,
      scaleFactor: 1,
      colorIndex: idx % 6,
      ...(link.cookingEventIds[0] ? { cookingEventId: link.cookingEventIds[0] } : {}),
      ...(link.cookingEventIds.length > 0 ? { cookingEventIds: link.cookingEventIds } : {}),
      ...(link.alreadyCooked ? { alreadyCooked: true } : {}),
    }));

    return { calendarLinks: links, recipeEntries: initialEntries };
  }, [entries, user?.id]);

  const hydrationKey = `${user?.id ?? ''}|${day}|${slot ?? ''}|${entries
    .map((e) => `${e.id}:${e.recipeId ?? ''}:${e.status}:${e.ownerId}`)
    .join(',')}`;

  useEffect(() => {
    if (!user || isLoading || calendarLinks.length === 0) return;
    if (hydratedKeyRef.current === hydrationKey) return;

    const state = { cancelled: false };
    void (async () => {
      const repo = multicookSessionRepo(user.id);
      const existing = await repo.findByPlannedDate(day, slot);
      if (state.cancelled) return;
      if (existing) {
        const reconciled = withMulticookCalendarReconciled(existing, calendarLinks);
        if (reconciled !== existing) {
          const next: MulticookSessionRecord = {
            ...reconciled,
            ownerId: existing.ownerId,
            sharedWithHouseholdId: existing.sharedWithHouseholdId,
            updatedAt: existing.updatedAt,
          };
          await saveMulticookSession(next);
        }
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
  }, [
    user,
    isLoading,
    hydrationKey,
    day,
    slot,
    calendarLinks,
    recipeEntries,
    saveMulticookSession,
  ]);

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
