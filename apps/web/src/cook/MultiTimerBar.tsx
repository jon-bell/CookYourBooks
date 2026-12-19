import { useState } from 'react';

import { getMulticookColor } from '../multicook/colors.js';
import { type ActiveCookTimer, formatTimerClock, remainingSeconds } from './useMultiTimers.js';

interface Props {
  timers: readonly ActiveCookTimer[];
  nowMs: number;
  onAdd: (label: string, seconds: number) => void;
  onToggle: (id: string) => void;
  onAddMinute: (id: string) => void;
  onRemove: (id: string) => void;
  onClearFinished: () => void;
}

export function MultiTimerBar({
  timers,
  nowMs,
  onAdd,
  onToggle,
  onAddMinute,
  onRemove,
  onClearFinished,
}: Props) {
  const [adding, setAdding] = useState(false);
  const [label, setLabel] = useState('');
  const [minutes, setMinutes] = useState(10);

  const hasFinished = timers.some((t) => t.finished);

  return (
    <div
      className="rounded-xl border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 px-3.5 py-2.5 shadow-sm"
      data-testid="multicook-timer-bar"
    >
      <div className="flex items-center gap-2 overflow-x-auto pb-0.5">
        {timers.map((timer) => {
          const rem = remainingSeconds(timer, nowMs);
          const color =
            timer.colorIndex !== undefined ? getMulticookColor(timer.colorIndex) : undefined;
          return (
            <div
              key={timer.id}
              className={`flex shrink-0 items-center gap-2.5 rounded-lg border px-3 py-1.5 text-sm ${
                timer.finished
                  ? 'border-red-300 bg-red-50 text-red-900 dark:border-red-800 dark:bg-red-950/60 dark:text-red-100 animate-pulse'
                  : 'border-stone-200 bg-stone-50 dark:border-stone-700 dark:bg-stone-800'
              }`}
            >
              {color && <span className={`h-2.5 w-2.5 shrink-0 rounded-full ${color.dot}`} />}
              <div className="min-w-0">
                <div className="max-w-[140px] truncate text-xs text-stone-500 dark:text-stone-400">
                  {timer.label}
                </div>
                <div className="font-mono text-base font-semibold tabular-nums">
                  {timer.finished ? 'Done!' : formatTimerClock(rem)}
                </div>
              </div>
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => onToggle(timer.id)}
                  className="rounded border border-stone-300 dark:border-stone-600 px-2 py-0.5 text-xs hover:bg-stone-100 dark:hover:bg-stone-700"
                >
                  {timer.finished ? 'Restart' : timer.endAtMs !== null ? 'Pause' : 'Start'}
                </button>
                <button
                  type="button"
                  onClick={() => onAddMinute(timer.id)}
                  className="rounded border border-stone-300 dark:border-stone-600 px-1.5 py-0.5 text-xs hover:bg-stone-100 dark:hover:bg-stone-700"
                >
                  +1m
                </button>
                <button
                  type="button"
                  onClick={() => onRemove(timer.id)}
                  aria-label={`Remove ${timer.label} timer`}
                  className="px-1 text-stone-400 hover:text-stone-700 dark:hover:text-stone-200"
                >
                  ×
                </button>
              </div>
            </div>
          );
        })}

        {adding ? (
          <form
            className="flex shrink-0 items-center gap-1.5 rounded-lg border border-stone-300 dark:border-stone-600 bg-white dark:bg-stone-800 px-2.5 py-1.5 text-xs"
            onSubmit={(e) => {
              e.preventDefault();
              if (minutes > 0) {
                onAdd(label.trim() || `${minutes}m timer`, minutes * 60);
                setLabel('');
                setAdding(false);
              }
            }}
          >
            <input
              type="text"
              value={label}
              onChange={(e) => setLabel(e.target.value)}
              placeholder="Label (e.g. Rice)"
              className="w-28 rounded border border-stone-200 dark:border-stone-700 bg-transparent px-2 py-1 text-xs"
            />
            <input
              type="number"
              min={1}
              max={600}
              value={minutes}
              onChange={(e) => setMinutes(Number(e.target.value) || 1)}
              className="w-14 rounded border border-stone-200 dark:border-stone-700 bg-transparent px-1.5 py-1 text-xs"
              aria-label="Minutes"
            />
            <span className="text-stone-500">min</span>
            <button
              type="submit"
              className="rounded bg-amber-600 px-2 py-1 font-medium text-white hover:bg-amber-700"
            >
              Start
            </button>
            <button
              type="button"
              onClick={() => setAdding(false)}
              className="px-1 text-stone-500 hover:text-stone-800"
            >
              Cancel
            </button>
          </form>
        ) : (
          <button
            type="button"
            onClick={() => setAdding(true)}
            className="shrink-0 rounded-lg border border-dashed border-stone-300 dark:border-stone-600 px-3 py-2 text-xs font-medium text-stone-600 dark:text-stone-300 hover:border-amber-500 hover:text-amber-700 dark:hover:text-amber-300"
          >
            + Add timer
          </button>
        )}

        {hasFinished && (
          <button
            type="button"
            onClick={onClearFinished}
            className="shrink-0 text-xs text-stone-500 underline hover:text-stone-800 dark:hover:text-stone-200"
          >
            Clear done
          </button>
        )}
      </div>
    </div>
  );
}
