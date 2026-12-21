import { AppleLogo } from '../auth/AppleLogo.js';

export const APP_STORE_URL = 'https://apps.apple.com/app/cookyourbooks/id6772800176';

/**
 * Apple-style "Download on the App Store" badge linking to the iOS/iPadOS listing.
 * Stays crisp at any DPR and adapts its border cleanly to dark mode.
 */
export function AppStoreBadge({ className = '' }: { className?: string }) {
  return (
    <a
      href={APP_STORE_URL}
      target="_blank"
      rel="noreferrer"
      aria-label="Download CookYourBooks on the App Store"
      className={`inline-flex items-center gap-2.5 rounded-lg border border-stone-900 bg-black px-4 py-2 text-white shadow-sm transition hover:bg-stone-800 dark:border-stone-500 dark:bg-black dark:hover:bg-stone-900 ${className}`.trim()}
    >
      <AppleLogo className="h-6 w-6 shrink-0" />
      <span className="flex flex-col items-start leading-none">
        <span className="text-[10px] font-medium tracking-wide text-stone-200">
          Download on the
        </span>
        <span className="mt-0.5 text-base font-semibold tracking-tight">App Store</span>
      </span>
    </a>
  );
}
