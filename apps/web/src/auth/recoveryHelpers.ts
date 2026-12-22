export const MIN_PASSWORD_LENGTH = 6;

function parseParams(raw: string): URLSearchParams {
  const cleaned = raw.startsWith('#') || raw.startsWith('?') ? raw.slice(1) : raw;
  return new URLSearchParams(cleaned);
}

/**
 * True when the URL carries Supabase's recovery indicator (`type=recovery`) in
 * either the hash fragment (implicit / Dashboard-generated recovery links) or
 * the query string (PKCE / token_hash links).
 */
export function hasRecoveryParams(search: string, hash: string): boolean {
  return (
    parseParams(hash).get('type') === 'recovery' || parseParams(search).get('type') === 'recovery'
  );
}

/**
 * Extract an auth error message from Supabase redirect parameters (e.g.
 * `#error=access_denied&error_code=otp_expired&error_description=...`).
 */
export function parseAuthErrorFromUrl(search: string, hash: string): string | null {
  for (const raw of [hash, search]) {
    const params = parseParams(raw);
    const description = params.get('error_description')?.trim();
    if (description) return description;
    const code = params.get('error')?.trim();
    if (code) return code;
  }
  return null;
}

export function validateNewPassword(password: string, confirmation: string): string | null {
  if (password.length < MIN_PASSWORD_LENGTH) {
    return `Password must be at least ${MIN_PASSWORD_LENGTH} characters.`;
  }
  if (password !== confirmation) {
    return 'Passwords do not match.';
  }
  return null;
}
