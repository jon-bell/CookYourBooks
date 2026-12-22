import { useState } from 'react';
import { Link, useLocation } from 'react-router-dom';

import { supabase } from '../supabase.js';

export function ForgotPasswordPage() {
  const location = useLocation();
  const initialEmail = (location.state as { email?: string } | null)?.email ?? '';
  const [email, setEmail] = useState(initialEmail);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [sentTo, setSentTo] = useState<string | null>(null);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    const target = email.trim();
    if (!target) return;
    setSubmitting(true);
    setError(null);
    const { error } = await supabase.auth.resetPasswordForEmail(target, {
      redirectTo: `${window.location.origin}/reset-password`,
    });
    setSubmitting(false);
    if (error) {
      setError(error.message);
      return;
    }
    setSentTo(target);
  }

  return (
    <div className="mx-auto max-w-sm space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Reset password</h1>
        <p className="mt-1 text-sm text-stone-600 dark:text-stone-400">
          Enter your email address and we&apos;ll send you a link to choose a new password.
        </p>
      </div>

      {sentTo ? (
        <div className="space-y-4">
          <div
            role="status"
            className="rounded border border-emerald-200 bg-emerald-50 dark:border-emerald-900 dark:bg-emerald-950/40 px-4 py-3 text-sm text-emerald-800 dark:text-emerald-200"
          >
            If an account exists for <strong>{sentTo}</strong>, a password reset link is on its way.
            Check your inbox and open the link to set a new password.
          </div>
          <p className="text-center text-sm text-stone-600 dark:text-stone-400">
            <Link
              to="/sign-in"
              className="font-medium text-stone-900 dark:text-stone-100 underline"
            >
              Back to sign in
            </Link>
          </p>
        </div>
      ) : (
        <form onSubmit={handleSubmit} className="space-y-4">
          <label className="block">
            <span className="mb-1 block text-sm font-medium text-stone-700 dark:text-stone-300">
              Email
            </span>
            <input
              type="email"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              required
              autoComplete="email"
              className="w-full rounded border border-stone-300 dark:border-stone-600 px-3 py-2"
            />
          </label>
          {error && (
            <div className="rounded border border-red-200 bg-red-50 dark:bg-red-950/40 px-3 py-2 text-sm text-red-700 dark:text-red-300">
              {error}
            </div>
          )}
          <button
            type="submit"
            disabled={submitting}
            className="w-full rounded-md bg-stone-900 dark:bg-stone-100 px-4 py-2 text-sm font-medium text-white dark:text-stone-900 hover:bg-stone-800 dark:hover:bg-stone-200 disabled:opacity-50"
          >
            {submitting ? 'Sending link…' : 'Send reset link'}
          </button>
          <p className="text-center text-sm text-stone-600 dark:text-stone-400">
            Remembered it?{' '}
            <Link
              to="/sign-in"
              className="font-medium text-stone-900 dark:text-stone-100 underline"
            >
              Sign in
            </Link>
          </p>
        </form>
      )}
    </div>
  );
}
