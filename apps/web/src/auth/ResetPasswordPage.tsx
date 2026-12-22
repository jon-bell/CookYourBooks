import { useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';

import { LoadingState } from '../components/LoadingState.js';
import { useToast } from '../components/ToastProvider.js';
import { supabase } from '../supabase.js';
import { useAuth } from './AuthProvider.js';
import {
  MIN_PASSWORD_LENGTH,
  parseAuthErrorFromUrl,
  validateNewPassword,
} from './recoveryHelpers.js';

export function ResetPasswordPage() {
  const { user, loading, clearPasswordRecovery } = useAuth();
  const location = useLocation();
  const navigate = useNavigate();
  const { showToast } = useToast();

  const [password, setPassword] = useState('');
  const [confirmation, setConfirmation] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const urlError = parseAuthErrorFromUrl(location.search, location.hash);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    const validationError = validateNewPassword(password, confirmation);
    if (validationError) {
      setError(validationError);
      return;
    }
    setSubmitting(true);
    setError(null);
    const { error: updateError } = await supabase.auth.updateUser({ password });
    setSubmitting(false);
    if (updateError) {
      setError(updateError.message);
      return;
    }
    clearPasswordRecovery();
    // Strip any recovery fragment/query params from browser history.
    if (window.location.hash || window.location.search) {
      window.history.replaceState(null, '', '/reset-password');
    }
    showToast('Password updated.', 'success');
    void navigate('/', { replace: true });
  }

  if (loading) {
    return <LoadingState surface="reset-password" />;
  }

  if (urlError || !user) {
    return (
      <div className="mx-auto max-w-sm space-y-5">
        <div>
          <h1 className="text-2xl font-semibold">Reset link expired</h1>
          <p className="mt-1 text-sm text-stone-600 dark:text-stone-400">
            {urlError ??
              'This password reset link is invalid or has already been used. Request a fresh link to continue.'}
          </p>
        </div>
        <div className="flex flex-col gap-3">
          <Link
            to="/forgot-password"
            className="w-full rounded-md bg-stone-900 dark:bg-stone-100 px-4 py-2 text-center text-sm font-medium text-white dark:text-stone-900 hover:bg-stone-800 dark:hover:bg-stone-200"
          >
            Request a new reset link
          </Link>
          <Link
            to="/sign-in"
            className="text-center text-sm font-medium text-stone-700 dark:text-stone-300 underline"
          >
            Back to sign in
          </Link>
        </div>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-sm space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Choose a new password</h1>
        <p className="mt-1 text-sm text-stone-600 dark:text-stone-400">
          Set a new password for <strong>{user.email ?? 'your account'}</strong>.
        </p>
      </div>
      <form onSubmit={handleSubmit} className="space-y-4">
        <label className="block">
          <span className="mb-1 block text-sm font-medium text-stone-700 dark:text-stone-300">
            New password
          </span>
          <input
            type="password"
            value={password}
            onChange={(e) => {
              setPassword(e.target.value);
              setError(null);
            }}
            required
            minLength={MIN_PASSWORD_LENGTH}
            autoComplete="new-password"
            className="w-full rounded border border-stone-300 dark:border-stone-600 px-3 py-2"
          />
        </label>
        <label className="block">
          <span className="mb-1 block text-sm font-medium text-stone-700 dark:text-stone-300">
            Confirm new password
          </span>
          <input
            type="password"
            value={confirmation}
            onChange={(e) => {
              setConfirmation(e.target.value);
              setError(null);
            }}
            required
            minLength={MIN_PASSWORD_LENGTH}
            autoComplete="new-password"
            className="w-full rounded border border-stone-300 dark:border-stone-600 px-3 py-2"
          />
        </label>
        <p className="text-xs text-stone-500 dark:text-stone-400">
          Use at least {MIN_PASSWORD_LENGTH} characters and enter the same password twice.
        </p>
        {error && (
          <div className="rounded border border-red-200 bg-red-50 dark:bg-red-950/40 px-3 py-2 text-sm text-red-700 dark:text-red-300">
            {error}
          </div>
        )}
        <button
          type="submit"
          disabled={
            submitting || password.length < MIN_PASSWORD_LENGTH || password !== confirmation
          }
          className="w-full rounded-md bg-stone-900 dark:bg-stone-100 px-4 py-2 text-sm font-medium text-white dark:text-stone-900 hover:bg-stone-800 dark:hover:bg-stone-200 disabled:opacity-50"
        >
          {submitting ? 'Updating password…' : 'Update password'}
        </button>
      </form>
    </div>
  );
}
