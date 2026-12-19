import type { Json } from '@cookyourbooks/db';

import { getUserRewritePrefs, OcrWorkerNotConfiguredError } from '../import/api.js';
import { DEFAULT_REWRITE_MODEL_BY_PROVIDER } from '../settings/rewriteSettings.js';
import { supabase } from '../supabase.js';

export async function startMulticookPlan(params: {
  sessionId: string;
  userNote?: string;
  fingerprint: string;
  inputPayload: Record<string, unknown>;
}): Promise<string> {
  const prefs = await getUserRewritePrefs().catch(() => null);
  const provider = prefs?.provider === 'openai-compatible' ? 'openai-compatible' : 'gemini';
  const model = prefs?.model.trim() || DEFAULT_REWRITE_MODEL_BY_PROVIDER[provider];

  const { data, error } = await supabase.rpc('multicook_plan_start', {
    p_session_id: params.sessionId,
    p_provider: provider,
    p_model: model,
    p_prompt: '',
    p_user_note: params.userNote ?? '',
    p_fingerprint: params.fingerprint,
    p_input_payload_json: params.inputPayload as Json,
  });
  if (error) throw error;
  if (!data) throw new Error('Failed to start Multicook AI plan job');
  return data;
}

export async function kickMulticookPlan(sessionId?: string): Promise<void> {
  const { error } = await supabase.rpc('multicook_plan_kick', {
    p_session_id: sessionId,
  });
  if (error) {
    if (error.message.includes('OCR_WORKER_NOT_CONFIGURED')) {
      throw new OcrWorkerNotConfiguredError(error.message);
    }
    throw error;
  }
}

export async function cancelMulticookPlan(jobId: string): Promise<boolean> {
  const { data, error } = await supabase.rpc('multicook_plan_cancel', {
    p_job_id: jobId,
  });
  if (error) throw error;
  return Boolean(data);
}
