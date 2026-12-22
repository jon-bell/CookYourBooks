import { Link } from 'react-router-dom';

import { APP_STORE_URL } from '../components/AppStoreBadge.js';

export function SupportPage() {
  return (
    <article data-testid="support-page" className="max-w-3xl space-y-8">
      <header className="space-y-2">
        <h1 className="text-3xl font-semibold tracking-tight">Support</h1>
        <p className="text-stone-600 dark:text-stone-400">
          Need help with CookYourBooks on iPhone, iPad, Mac, or the web? Reach out directly or check
          the quick answers below.
        </p>
      </header>

      <section className="rounded-lg border border-stone-200 dark:border-stone-700 bg-white dark:bg-stone-900 p-6 space-y-3">
        <h2 className="text-lg font-semibold">Contact us</h2>
        <ul className="space-y-2 text-sm text-stone-700 dark:text-stone-300">
          <li>
            <strong>Email support:</strong>{' '}
            <a href="mailto:support@cookyourbooks.app" className="underline">
              support@cookyourbooks.app
            </a>
          </li>
          <li>
            <strong>Privacy &amp; data requests:</strong>{' '}
            <a href="mailto:privacy@cookyourbooks.app" className="underline">
              privacy@cookyourbooks.app
            </a>
          </li>
          <li>
            <strong>Bug reports &amp; feature requests:</strong>{' '}
            <a
              href="https://github.com/jon-bell/CookYourBooks/issues"
              target="_blank"
              rel="noreferrer"
              className="underline"
            >
              GitHub Issues
            </a>{' '}
            (or use <strong>Settings → Send Feedback</strong> inside the app to attach sync
            diagnostics automatically).
          </li>
        </ul>
      </section>

      <section className="space-y-5">
        <h2 className="text-xl font-semibold">Common questions</h2>

        <div className="space-y-1">
          <h3 className="font-medium">How do I import recipes from physical cookbooks?</h3>
          <p className="text-sm text-stone-600 dark:text-stone-400">
            CookYourBooks uses your own vision-model API key (Google Gemini or any OpenAI-compatible
            provider) so you control your costs and data. Add a key once under{' '}
            <strong>Settings → LLM &amp; Models</strong>, then open <strong>Import</strong> to scan
            cookbook pages, upload PDFs, or share recipe links from other apps.
          </p>
        </div>

        <div className="space-y-1">
          <h3 className="font-medium">Does CookYourBooks work offline?</h3>
          <p className="text-sm text-stone-600 dark:text-stone-400">
            Yes. Your library is stored locally on your device for instant search, scaling, cook
            mode, and shopping lists without a connection. Changes sync automatically when you are
            back online.
          </p>
        </div>

        <div className="space-y-1">
          <h3 className="font-medium">How do I export my recipes or delete my account?</h3>
          <p className="text-sm text-stone-600 dark:text-stone-400">
            You can export your full library at any time or permanently delete your account and all
            associated data from <strong>Settings → Data &amp; Deletion</strong>. See our{' '}
            <Link to="/legal/data-deletion" className="underline">
              account &amp; data deletion guide
            </Link>{' '}
            for details.
          </p>
        </div>
      </section>

      <footer className="pt-4 border-t border-stone-200 dark:border-stone-700 flex flex-wrap gap-4 text-sm text-stone-600 dark:text-stone-400">
        <a href={APP_STORE_URL} target="_blank" rel="noreferrer" className="underline">
          App Store
        </a>
        <Link to="/legal/privacy" className="underline">
          Privacy Policy
        </Link>
        <Link to="/legal/terms" className="underline">
          Terms of Service
        </Link>
        <Link to="/legal/data-deletion" className="underline">
          Data Deletion
        </Link>
        <Link to="/legal/dmca" className="underline">
          DMCA
        </Link>
      </footer>
    </article>
  );
}
