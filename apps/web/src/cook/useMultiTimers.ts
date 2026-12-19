import { useCallback, useEffect, useState } from 'react';

export interface ActiveCookTimer {
  readonly id: string;
  readonly label: string;
  readonly colorIndex?: number;
  readonly totalSeconds: number;
  /** Wall-clock ms when timer expires, null while paused or finished. */
  readonly endAtMs: number | null;
  /** Remaining seconds while paused. */
  readonly pausedRemaining: number;
  readonly finished: boolean;
}

export function remainingSeconds(timer: ActiveCookTimer, nowMs: number): number {
  if (timer.finished) return 0;
  if (timer.endAtMs !== null) {
    return Math.max(0, Math.ceil((timer.endAtMs - nowMs) / 1000));
  }
  return timer.pausedRemaining;
}

export function formatTimerClock(seconds: number): string {
  const s = Math.max(0, Math.round(seconds));
  const hrs = Math.floor(s / 3600);
  const mins = Math.floor((s % 3600) / 60);
  const rem = s % 60;
  const pad = (n: number) => String(n).padStart(2, '0');
  return hrs > 0 ? `${hrs}:${pad(mins)}:${pad(rem)}` : `${mins}:${pad(rem)}`;
}

async function fireAlert(): Promise<void> {
  try {
    const { Haptics, NotificationType } = await import('@capacitor/haptics');
    await Haptics.notification({ type: NotificationType.Warning });
  } catch {
    // Non-Capacitor browser
  }
  try {
    if (typeof window !== 'undefined' && 'AudioContext' in window) {
      const ctx = new AudioContext();
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.frequency.value = 880;
      gain.gain.value = 0.08;
      osc.connect(gain);
      gain.connect(ctx.destination);
      osc.start();
      osc.stop(ctx.currentTime + 0.25);
    }
  } catch {
    // Autoplay policy blocked — silent fallback
  }
}

export function useMultiTimers(storageKey: string) {
  const [timers, setTimers] = useState<ActiveCookTimer[]>(() => {
    try {
      const raw = sessionStorage.getItem(storageKey);
      if (!raw) return [];
      const parsed: unknown = JSON.parse(raw);
      return Array.isArray(parsed) ? (parsed as ActiveCookTimer[]) : [];
    } catch {
      return [];
    }
  });
  const [nowMs, setNowMs] = useState(() => Date.now());

  useEffect(() => {
    try {
      sessionStorage.setItem(storageKey, JSON.stringify(timers));
    } catch {
      // Ignore storage quota errors
    }
  }, [storageKey, timers]);

  const hasRunning = timers.some((t) => t.endAtMs !== null && !t.finished);

  useEffect(() => {
    if (!hasRunning) return;
    const id = window.setInterval(() => {
      const now = Date.now();
      setNowMs(now);
      setTimers((prev) => {
        const hasExpired = prev.some((t) => t.endAtMs !== null && t.endAtMs <= now);
        if (!hasExpired) return prev;
        void fireAlert();
        return prev.map((t) =>
          t.endAtMs !== null && t.endAtMs <= now
            ? { ...t, endAtMs: null, pausedRemaining: 0, finished: true }
            : t,
        );
      });
    }, 250);
    return () => window.clearInterval(id);
  }, [hasRunning]);

  const addTimer = useCallback((label: string, seconds: number, colorIndex?: number) => {
    if (!Number.isFinite(seconds) || seconds <= 0) return;
    const now = Date.now();
    const secs = Math.round(seconds);
    setNowMs(now);
    setTimers((prev) => [
      ...prev,
      {
        id: crypto.randomUUID(),
        label,
        ...(colorIndex !== undefined ? { colorIndex } : {}),
        totalSeconds: secs,
        endAtMs: now + secs * 1000,
        pausedRemaining: secs,
        finished: false,
      },
    ]);
  }, []);

  const toggleTimer = useCallback((id: string) => {
    const now = Date.now();
    setNowMs(now);
    setTimers((prev) =>
      prev.map((t) => {
        if (t.id !== id) return t;
        if (t.finished) {
          return {
            ...t,
            finished: false,
            pausedRemaining: t.totalSeconds,
            endAtMs: now + t.totalSeconds * 1000,
          };
        }
        if (t.endAtMs !== null) {
          return {
            ...t,
            pausedRemaining: remainingSeconds(t, now),
            endAtMs: null,
          };
        }
        return {
          ...t,
          endAtMs: now + t.pausedRemaining * 1000,
        };
      }),
    );
  }, []);

  const addMinute = useCallback((id: string) => {
    const now = Date.now();
    setNowMs(now);
    setTimers((prev) =>
      prev.map((t) => {
        if (t.id !== id) return t;
        if (t.finished) {
          return {
            ...t,
            finished: false,
            totalSeconds: t.totalSeconds + 60,
            endAtMs: now + 60_000,
            pausedRemaining: 60,
          };
        }
        if (t.endAtMs !== null) {
          return { ...t, totalSeconds: t.totalSeconds + 60, endAtMs: t.endAtMs + 60_000 };
        }
        return {
          ...t,
          totalSeconds: t.totalSeconds + 60,
          pausedRemaining: t.pausedRemaining + 60,
        };
      }),
    );
  }, []);

  const removeTimer = useCallback((id: string) => {
    setTimers((prev) => prev.filter((t) => t.id !== id));
  }, []);

  const clearFinished = useCallback(() => {
    setTimers((prev) => prev.filter((t) => !t.finished));
  }, []);

  return {
    timers,
    nowMs,
    addTimer,
    toggleTimer,
    addMinute,
    removeTimer,
    clearFinished,
  };
}
