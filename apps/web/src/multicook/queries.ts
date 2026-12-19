import {
  createMulticookSession,
  type MulticookSession,
  withMulticookRecipeAdded,
} from '@cookyourbooks/domain';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';

import { useAuth } from '../auth/AuthProvider.js';
import { multicookSessionRepo } from '../data/repos.js';
import type { MulticookPlanJobSummary, MulticookSessionRecord } from '../local/repositories.js';
import { useLocalQueryEnabled, useSync } from '../local/SyncProvider.js';

export function useMulticookSessions() {
  const { user } = useAuth();
  const enabled = useLocalQueryEnabled();
  return useQuery<MulticookSessionRecord[]>({
    queryKey: ['multicook', 'sessions', user?.id],
    enabled,
    queryFn: () => multicookSessionRepo(user!.id).listAll(),
  });
}

export function useMulticookSession(sessionId: string | undefined) {
  const { user } = useAuth();
  const enabled = useLocalQueryEnabled();
  return useQuery<MulticookSessionRecord | undefined>({
    queryKey: ['multicook', 'session', user?.id, sessionId],
    enabled: enabled && !!sessionId,
    queryFn: () => multicookSessionRepo(user!.id).findById(sessionId!),
  });
}

export function useMulticookPlanJob(sessionId: string | undefined, active = false) {
  const { user } = useAuth();
  const enabled = useLocalQueryEnabled();
  return useQuery<MulticookPlanJobSummary | null>({
    queryKey: ['multicook', 'plan-job', user?.id, sessionId],
    enabled: enabled && !!sessionId,
    queryFn: () => multicookSessionRepo(user!.id).latestPlanJob(sessionId!),
    refetchInterval: (q) => {
      const status = q.state.data?.status;
      if (active || status === 'PENDING' || status === 'CLAIMED') return 1500;
      return false;
    },
  });
}

export function useSaveMulticookSession() {
  const { user } = useAuth();
  const qc = useQueryClient();
  const { syncNow } = useSync();
  return useMutation({
    mutationFn: async (session: MulticookSession) => {
      await multicookSessionRepo(user!.id).save(session);
      return session;
    },
    onMutate: async (nextSession) => {
      const key = ['multicook', 'session', user?.id, nextSession.id] as const;
      await qc.cancelQueries({ queryKey: key });
      const prev = qc.getQueryData<MulticookSessionRecord | undefined>(key);
      qc.setQueryData<MulticookSessionRecord | undefined>(key, (old) =>
        old
          ? { ...old, ...nextSession, updatedAt: Date.now() }
          : user
            ? {
                ...nextSession,
                ownerId: user.id,
                sharedWithHouseholdId: null,
                updatedAt: Date.now(),
              }
            : old,
      );
      return { prev, key };
    },
    onError: (_err, _next, ctx) => {
      if (ctx) qc.setQueryData(ctx.key, ctx.prev);
    },
    onSuccess: (session) => {
      void qc.invalidateQueries({ queryKey: ['multicook'] });
      void qc.invalidateQueries({ queryKey: ['multicook', 'session', user?.id, session.id] });
      void syncNow();
    },
  });
}

export function useDeleteMulticookSession() {
  const { user } = useAuth();
  const qc = useQueryClient();
  const { syncNow } = useSync();
  return useMutation({
    mutationFn: async (sessionId: string) => {
      await multicookSessionRepo(user!.id).delete(sessionId);
    },
    onSuccess: () => {
      void qc.invalidateQueries({ queryKey: ['multicook'] });
      void syncNow();
    },
  });
}

/**
 * Adds a recipe to the user's most recent ACTIVE Multicook session (or creates
 * a new on-the-go session if none is active). Returns the resulting session.
 */
export function useQuickAddToMulticook() {
  const { user } = useAuth();
  const qc = useQueryClient();
  const { syncNow } = useSync();
  return useMutation({
    mutationFn: async (params: {
      recipeId: string;
      recipeTitle?: string;
      scaleFactor?: number;
    }) => {
      const repo = multicookSessionRepo(user!.id);
      const all = await repo.listAll();
      const active = all.find((s) => s.status === 'ACTIVE' && s.ownerId === user!.id);
      const updated = active
        ? withMulticookRecipeAdded(active, params.recipeId, { scaleFactor: params.scaleFactor })
        : createMulticookSession({
            title: params.recipeTitle ? `${params.recipeTitle} + …` : 'Quick Multicook',
            status: 'ACTIVE',
            recipes: [
              {
                recipeId: params.recipeId,
                scaleFactor: params.scaleFactor ?? 1,
                colorIndex: 0,
              },
            ],
          });
      await repo.save(updated);
      return updated;
    },
    onSuccess: () => {
      void qc.invalidateQueries({ queryKey: ['multicook'] });
      void syncNow();
    },
  });
}
