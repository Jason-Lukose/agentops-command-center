// Upper bounds on what one workflow can cost (G-15).

/** Checked when a workflow is created or edited. Older, longer ones still run. */
export const MAX_WORKFLOW_STEPS = 20;

const DEFAULT_STEP_TIMEOUT_SECONDS = 60;
const DEFAULT_LLM_MAX_OUTPUT_TOKENS = 1024;

/** Total time for one step, including retries. Startup validation checks the value. */
export function stepTimeoutMs(): number {
  return Number(process.env.STEP_TIMEOUT_SECONDS || DEFAULT_STEP_TIMEOUT_SECONDS) * 1000;
}

/** Most tokens the model may write in one call. */
export function llmMaxOutputTokens(): number {
  return Number(process.env.LLM_MAX_OUTPUT_TOKENS || DEFAULT_LLM_MAX_OUTPUT_TOKENS);
}
