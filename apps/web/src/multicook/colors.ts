export interface MulticookColorTheme {
  readonly dot: string;
  readonly pill: string;
  readonly border: string;
  readonly accentText: string;
}

const PALETTE: readonly MulticookColorTheme[] = [
  {
    dot: 'bg-amber-500',
    pill: 'bg-amber-100 text-amber-900 dark:bg-amber-950/60 dark:text-amber-200 ring-1 ring-amber-300/70 dark:ring-amber-800',
    border: 'border-l-amber-500',
    accentText: 'text-amber-700 dark:text-amber-300',
  },
  {
    dot: 'bg-sky-500',
    pill: 'bg-sky-100 text-sky-900 dark:bg-sky-950/60 dark:text-sky-200 ring-1 ring-sky-300/70 dark:ring-sky-800',
    border: 'border-l-sky-500',
    accentText: 'text-sky-700 dark:text-sky-300',
  },
  {
    dot: 'bg-emerald-500',
    pill: 'bg-emerald-100 text-emerald-900 dark:bg-emerald-950/60 dark:text-emerald-200 ring-1 ring-emerald-300/70 dark:ring-emerald-800',
    border: 'border-l-emerald-500',
    accentText: 'text-emerald-700 dark:text-emerald-300',
  },
  {
    dot: 'bg-violet-500',
    pill: 'bg-violet-100 text-violet-900 dark:bg-violet-950/60 dark:text-violet-200 ring-1 ring-violet-300/70 dark:ring-violet-800',
    border: 'border-l-violet-500',
    accentText: 'text-violet-700 dark:text-violet-300',
  },
  {
    dot: 'bg-rose-500',
    pill: 'bg-rose-100 text-rose-900 dark:bg-rose-950/60 dark:text-rose-200 ring-1 ring-rose-300/70 dark:ring-rose-800',
    border: 'border-l-rose-500',
    accentText: 'text-rose-700 dark:text-rose-300',
  },
  {
    dot: 'bg-teal-500',
    pill: 'bg-teal-100 text-teal-900 dark:bg-teal-950/60 dark:text-teal-200 ring-1 ring-teal-300/70 dark:ring-teal-800',
    border: 'border-l-teal-500',
    accentText: 'text-teal-700 dark:text-teal-300',
  },
];

export function getMulticookColor(index: number): MulticookColorTheme {
  const safe = ((index % PALETTE.length) + PALETTE.length) % PALETTE.length;
  return PALETTE[safe]!;
}
