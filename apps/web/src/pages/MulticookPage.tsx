import { createMulticookSession, type MealSlot } from '@cookyourbooks/domain';
import { useState } from 'react';
import { Link, useNavigate, useParams } from 'react-router-dom';

import { LoadingState } from '../components/LoadingState.js';
import { useToast } from '../components/ToastProvider.js';
import { mealSlotLabel } from '../cooking/format.js';
import { MulticookWorkspace } from '../multicook/MulticookWorkspace.js';
import {
  useDeleteMulticookSession,
  useMulticookSession,
  useMulticookSessions,
  useSaveMulticookSession,
} from '../multicook/queries.js';
import { RecipeMultiPickerDialog } from '../multicook/RecipeMultiPickerDialog.js';

export function MulticookPage() {
  const { sessionId } = useParams();
  if (sessionId) {
    return <MulticookDetailRoute sessionId={sessionId} />;
  }
  return <MulticookHub />;
}

function MulticookDetailRoute({ sessionId }: { sessionId: string }) {
  const navigate = useNavigate();
  const toast = useToast();
  const { data: session, isLoading } = useMulticookSession(sessionId);
  const deleteSession = useDeleteMulticookSession();

  if (isLoading) return <LoadingState surface="multicook" />;
  if (!session) {
    return (
      <div className="space-y-3">
        <p className="text-sm text-stone-500">Multicook session not found.</p>
        <Link to="/multicook" className="text-sm text-amber-700 hover:underline">
          ← All Multicook sessions
        </Link>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      <Link
        to="/multicook"
        className="inline-block text-sm text-stone-600 dark:text-stone-400 hover:underline"
      >
        ← Multicook
      </Link>
      <MulticookWorkspace
        session={session}
        onDelete={() => {
          deleteSession.mutate(session.id, {
            onSuccess: () => {
              toast.showToast('Deleted Multicook session', 'info');
              void navigate('/multicook');
            },
          });
        }}
      />
    </div>
  );
}

function MulticookHub() {
  const navigate = useNavigate();
  const { data: sessions = [], isLoading } = useMulticookSessions();
  const saveSession = useSaveMulticookSession();
  const [quickPickerOpen, setQuickPickerOpen] = useState(false);
  const [preplanOpen, setPreplanOpen] = useState(false);

  // Preplan form
  const [planTitle, setPlanTitle] = useState('');
  const [planDate, setPlanDate] = useState('');
  const [planSlot, setPlanSlot] = useState<string>('DINNER');
  const [planServeTime, setPlanServeTime] = useState('');
  const [planRecipeIds, setPlanRecipeIds] = useState<string[]>([]);
  const [planPickerOpen, setPlanPickerOpen] = useState(false);

  const activeSessions = sessions.filter((s) => s.status === 'ACTIVE');
  const plannedSessions = sessions.filter((s) => s.status === 'PLANNED');
  const completedSessions = sessions.filter((s) => s.status === 'COMPLETED');

  async function startQuick(selectedIds: string[]) {
    const session = createMulticookSession({
      title: 'Quick Multicook',
      status: 'ACTIVE',
      recipeIds: selectedIds,
    });
    await saveSession.mutateAsync(session);
    setQuickPickerOpen(false);
    void navigate(`/multicook/${session.id}`);
  }

  async function savePreplan(e: React.FormEvent) {
    e.preventDefault();
    if (planRecipeIds.length === 0) return;
    const session = createMulticookSession({
      title: planTitle.trim() || 'Planned Multicook',
      status: 'PLANNED',
      ...(planDate ? { plannedDate: planDate } : {}),
      ...(planSlot ? { mealSlot: planSlot as MealSlot } : {}),
      ...(planServeTime ? { targetServeTime: planServeTime } : {}),
      recipeIds: planRecipeIds,
    });
    await saveSession.mutateAsync(session);
    setPreplanOpen(false);
    setPlanTitle('');
    setPlanDate('');
    setPlanServeTime('');
    setPlanRecipeIds([]);
    void navigate(`/multicook/${session.id}`);
  }

  if (isLoading) return <LoadingState surface="multicook" />;

  return (
    <div className="space-y-6" data-testid="multicook-hub">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight">Multicook</h1>
          <p className="text-sm text-stone-500 dark:text-stone-400">
            Cook multiple recipes together — overlay shared ingredients, count bowls & pans, avoid
            oven conflicts, and follow one unified timeline.
          </p>
        </div>
        <div className="flex flex-wrap gap-2">
          <button
            type="button"
            onClick={() => setQuickPickerOpen(true)}
            className="rounded-md bg-amber-600 px-4 py-2 text-sm font-medium text-white hover:bg-amber-700"
          >
            + Start Quick Multicook
          </button>
          <button
            type="button"
            onClick={() => setPreplanOpen((v) => !v)}
            className="rounded-md border border-stone-300 dark:border-stone-600 px-4 py-2 text-sm font-medium hover:bg-stone-50 dark:hover:bg-stone-800"
          >
            Preplan a Menu
          </button>
        </div>
      </div>

      {preplanOpen && (
        <form
          onSubmit={(e) => void savePreplan(e)}
          className="rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 p-4 shadow-sm space-y-3"
        >
          <h2 className="text-sm font-semibold">Preplan a Multicook Menu</h2>
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 md:grid-cols-4">
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Menu title
              </span>
              <input
                type="text"
                value={planTitle}
                onChange={(e) => setPlanTitle(e.target.value)}
                placeholder="e.g. Sunday Dinner"
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Date
              </span>
              <input
                type="date"
                value={planDate}
                onChange={(e) => setPlanDate(e.target.value)}
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
            <label className="text-xs">
              <span className="mb-1 block font-medium text-stone-600 dark:text-stone-400">
                Meal slot
              </span>
              <select
                value={planSlot}
                onChange={(e) => setPlanSlot(e.target.value)}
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
                Serve time
              </span>
              <input
                type="time"
                value={planServeTime}
                onChange={(e) => setPlanServeTime(e.target.value)}
                className="w-full rounded border border-stone-300 dark:border-stone-600 bg-transparent px-2.5 py-1.5 text-sm"
              />
            </label>
          </div>
          <div className="flex flex-wrap items-center justify-between gap-2 pt-1">
            <button
              type="button"
              onClick={() => setPlanPickerOpen(true)}
              className="rounded-md border border-stone-300 dark:border-stone-600 px-3 py-1.5 text-xs font-medium hover:bg-stone-50 dark:hover:bg-stone-800"
            >
              {planRecipeIds.length > 0
                ? `Edit recipes (${planRecipeIds.length} selected)`
                : 'Pick recipes…'}
            </button>
            <div className="flex gap-2">
              <button
                type="button"
                onClick={() => setPreplanOpen(false)}
                className="px-3 py-1.5 text-xs text-stone-500"
              >
                Cancel
              </button>
              <button
                type="submit"
                disabled={planRecipeIds.length === 0}
                className="rounded-md bg-stone-900 dark:bg-stone-100 px-4 py-1.5 text-xs font-medium text-white dark:text-stone-900 disabled:opacity-40"
              >
                Create Planned Menu
              </button>
            </div>
          </div>
        </form>
      )}

      {sessions.length === 0 ? (
        <div className="rounded-xl border border-dashed border-stone-300 dark:border-stone-700 p-10 text-center space-y-2">
          <p className="text-base font-medium">Ready to cook multiple dishes at once?</p>
          <p className="mx-auto max-w-md text-sm text-stone-500 dark:text-stone-400">
            Pick recipes on the go or preplan a menu. Multicook overlays your shared ingredients
            (like sugar and butter), counts mixing bowls, flags oven conflicts, and sequences steps
            with shared timers.
          </p>
        </div>
      ) : (
        <div className="space-y-6">
          {activeSessions.length > 0 && (
            <SessionGroup title="Active Now" sessions={activeSessions} />
          )}
          {plannedSessions.length > 0 && (
            <SessionGroup title="Preplanned Menus" sessions={plannedSessions} />
          )}
          {completedSessions.length > 0 && (
            <SessionGroup title="Past Multicooks" sessions={completedSessions} />
          )}
        </div>
      )}

      {quickPickerOpen && (
        <RecipeMultiPickerDialog
          title="Pick recipes to cook now"
          initialSelectedIds={[]}
          confirmLabel="Start Multicook"
          onConfirm={(ids) => void startQuick(ids)}
          onClose={() => setQuickPickerOpen(false)}
        />
      )}

      {planPickerOpen && (
        <RecipeMultiPickerDialog
          title="Pick recipes for your planned menu"
          initialSelectedIds={planRecipeIds}
          onConfirm={(ids) => {
            setPlanRecipeIds(ids);
            setPlanPickerOpen(false);
          }}
          onClose={() => setPlanPickerOpen(false)}
        />
      )}
    </div>
  );
}

function SessionGroup({
  title,
  sessions,
}: {
  title: string;
  sessions: readonly {
    id: string;
    title: string;
    status: string;
    plannedDate?: string;
    mealSlot?: MealSlot;
    targetServeTime?: string;
    recipes: readonly { recipeId: string }[];
    aiPlan?: unknown;
  }[];
}) {
  return (
    <section className="space-y-2.5">
      <h2 className="text-sm font-semibold uppercase tracking-wide text-stone-500">{title}</h2>
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        {sessions.map((s) => (
          <Link
            key={s.id}
            to={`/multicook/${s.id}`}
            className="flex items-center justify-between rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 p-4 shadow-sm hover:border-amber-400 dark:hover:border-amber-600 transition"
          >
            <div className="min-w-0 space-y-1">
              <div className="truncate font-semibold">{s.title || 'Multicook Session'}</div>
              <div className="flex flex-wrap items-center gap-2 text-xs text-stone-500 dark:text-stone-400">
                <span>
                  {s.recipes.length} {s.recipes.length === 1 ? 'recipe' : 'recipes'}
                </span>
                {s.plannedDate && <span>· {s.plannedDate}</span>}
                {s.mealSlot && <span>· {mealSlotLabel(s.mealSlot)}</span>}
                {s.targetServeTime && <span>· Serve {s.targetServeTime}</span>}
                {Boolean(s.aiPlan) && (
                  <span className="rounded-full bg-purple-100 dark:bg-purple-950/60 px-2 py-0.5 text-[10px] font-medium text-purple-800 dark:text-purple-200">
                    ✨ AI Plan
                  </span>
                )}
              </div>
            </div>
            <span className="text-sm text-stone-400 dark:text-stone-500">→</span>
          </Link>
        ))}
      </div>
    </section>
  );
}
