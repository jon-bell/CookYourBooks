import { describe, expect, it } from 'vitest';

import {
  hasRecoveryParams,
  parseAuthErrorFromUrl,
  validateNewPassword,
} from './recoveryHelpers.js';

describe('hasRecoveryParams', () => {
  it('detects implicit recovery fragments', () => {
    expect(hasRecoveryParams('', '#access_token=abc&expires_in=3600&type=recovery')).toBe(true);
  });

  it('detects query-string recovery links', () => {
    expect(hasRecoveryParams('?token_hash=xyz&type=recovery', '')).toBe(true);
  });

  it('returns false for regular navigation or signup callbacks', () => {
    expect(hasRecoveryParams('', '')).toBe(false);
    expect(hasRecoveryParams('?code=123', '#access_token=abc&type=signup')).toBe(false);
  });
});

describe('parseAuthErrorFromUrl', () => {
  it('extracts error_description from hash fragments', () => {
    expect(
      parseAuthErrorFromUrl(
        '',
        '#error=access_denied&error_code=otp_expired&error_description=Email+link+is+invalid+or+has+expired',
      ),
    ).toBe('Email link is invalid or has expired');
  });

  it('falls back to query error when hash has none', () => {
    expect(parseAuthErrorFromUrl('?error=invalid_request', '')).toBe('invalid_request');
  });

  it('returns null when no error parameters exist', () => {
    expect(parseAuthErrorFromUrl('?code=abc', '#access_token=xyz')).toBeNull();
  });
});

describe('validateNewPassword', () => {
  it('enforces minimum length and matching confirmation', () => {
    expect(validateNewPassword('12345', '12345')).toContain('at least 6');
    expect(validateNewPassword('abcdef', 'abcdeg')).toBe('Passwords do not match.');
    expect(validateNewPassword('sourdough-2026', 'sourdough-2026')).toBeNull();
  });
});
