import type { ExtensionAPI, ExtensionContext } from '@earendil-works/pi-coding-agent';

import { parseActiveAgent } from './hook-bridge.ts';

/**
 * session-title - give a fresh Pi TUI session a generated display name from
 * its first prompt, so the Herdr sidebar row distinguishes sessions in the
 * same repo. The name is set with pi.setSessionName(), which makes Pi update
 * the terminal title to "π - <name> - <cwd>" and show the name in /resume.
 *
 * One call per fresh session: the first completed turn starts the model call
 * in the background with the first user prompt, and a success sets the name.
 * Failures stay silent and retry on the next turn while the session is
 * unnamed. A name the user sets always wins.
 *
 * Pure helpers are exported so `node --test` can cover them without Pi.
 */

export const MIN_TITLE_WORDS = 2;
export const MAX_TITLE_WORDS = 6;
export const MAX_TITLE_CHARS = 60;
export const MAX_PROMPT_CHARS = 2000;
export const TITLE_TIMEOUT_MS = 20_000;
export const TITLE_MAX_TOKENS = 64;

export const TITLE_SYSTEM_PROMPT =
  "Write a short name for a coding session from the user's first prompt. " +
  'Answer with 2 to 6 words in the same language as the prompt. ' +
  'Name the task in plain words. ' +
  'No file paths, commands, URLs, quotes, or explanation.';

export interface TitleRequestMessage {
  role: 'user';
  content: string;
  timestamp: number;
}

export interface TitleRequest {
  systemPrompt: string;
  messages: TitleRequestMessage[];
}

const QUOTE_PAIRS: ReadonlyArray<readonly [string, string]> = [
  ['"', '"'],
  ["'", "'"],
  ['`', '`'],
  ['\u201c', '\u201d'],
  ['\u2018', '\u2019'],
];

const TRAILING_PUNCTUATION = /[.,;:!?]+$/;

const ANSI_SEQUENCES = /\u001b\[[0-?]*[ -/]*[@-~]|\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)|\u001b[@-Z\\-_]/g;
const CONTROL_CHARS = /[\u0000-\u0008\u000e-\u001f\u007f-\u009f]/g;

/** Clean one model reply into a usable session name, or undefined. */
export function cleanTitle(raw: string): string | undefined {
  let title = raw
    .replace(ANSI_SEQUENCES, '')
    .replace(CONTROL_CHARS, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  let changed = true;
  while (changed) {
    changed = false;
    const trimmed = title.replace(TRAILING_PUNCTUATION, '').trim();
    if (trimmed !== title) {
      title = trimmed;
      changed = true;
    }
    for (const [open, close] of QUOTE_PAIRS) {
      if (title.length >= open.length + close.length && title.startsWith(open) && title.endsWith(close)) {
        title = title.slice(open.length, title.length - close.length).trim();
        changed = true;
      }
    }
  }
  if (title.length < 1 || title.length > MAX_TITLE_CHARS) return undefined;
  const words = title.split(' ').filter((word) => word.length > 0);
  if (words.length < MIN_TITLE_WORDS || words.length > MAX_TITLE_WORDS) return undefined;
  return title;
}

interface EntryLike {
  type?: unknown;
  message?: { role?: unknown; content?: unknown };
}

function messageText(content: unknown): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  const parts: string[] = [];
  for (const block of content) {
    if (block !== null && typeof block === 'object') {
      const text = (block as { type?: unknown; text?: unknown }).type === 'text' ? (block as { text?: unknown }).text : undefined;
      if (typeof text === 'string') parts.push(text);
    }
  }
  return parts.join('\n');
}

/** The first human user message text on the branch, or undefined. */
export function firstUserPrompt(entries: readonly unknown[]): string | undefined {
  for (const raw of entries) {
    const entry = raw as EntryLike | null;
    if (entry?.type !== 'message' || entry.message?.role !== 'user') continue;
    const text = messageText(entry.message.content).trim();
    if (text.length > 0) return text;
  }
  return undefined;
}

/** One user message capped at MAX_PROMPT_CHARS, with no tools. */
export function titleRequest(prompt: string): TitleRequest {
  return {
    systemPrompt: TITLE_SYSTEM_PROMPT,
    messages: [
      {
        role: 'user',
        content: prompt.trim().slice(0, MAX_PROMPT_CHARS),
        timestamp: Date.now(),
      },
    ],
  };
}

export interface TitleOptions {
  timeoutMs?: number;
}

export interface SettingsSource {
  defaultProvider?: unknown;
  defaultModel?: unknown;
}

/* pi.getSettings() is on the 1.10 runtime; the pinned 0.85 types omit it. */
function readSettings(pi: ExtensionAPI): SettingsSource {
  const api = pi as ExtensionAPI & { getSettings?: () => SettingsSource };
  return typeof api.getSettings === 'function' ? api.getSettings() : {};
}

type TitleModel = NonNullable<ReturnType<ExtensionContext['modelRegistry']['find']>>;

/** Read defaultProvider and defaultModel from the effective settings. */
export function titleModelTarget(settings: SettingsSource): { provider: string; model: string } | undefined {
  const provider = typeof settings.defaultProvider === 'string' ? settings.defaultProvider.trim() : '';
  const model = typeof settings.defaultModel === 'string' ? settings.defaultModel.trim() : '';
  if (provider.length === 0 || model.length === 0) return undefined;
  return { provider, model };
}

export default function registerTitle(pi: ExtensionAPI, options: TitleOptions = {}): void {
  const timeoutMs = options.timeoutMs ?? TITLE_TIMEOUT_MS;
  let enabled = false;
  let applied = false;
  let inFlight = false;
  let disposed = false;

  const currentName = (): string | undefined => {
    const name = pi.getSessionName();
    return typeof name === 'string' && name.length > 0 ? name : undefined;
  };

  async function generate(ctx: ExtensionContext, model: TitleModel, prompt: string, sessionId: string): Promise<void> {
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<never>((_resolve, reject) => {
      timer = setTimeout(() => {
        controller.abort();
        reject(new Error('title request timed out'));
      }, timeoutMs);
    });
    try {
      const request = ctx.modelRegistry.complete(model, titleRequest(prompt), {
        maxTokens: TITLE_MAX_TOKENS,
        temperature: 0,
        signal: controller.signal,
      });
      void request.catch(() => {});
      const result = await Promise.race([request, timeout]);
      if (disposed || !enabled || applied) return;
      if (result.stopReason === 'error' || result.stopReason === 'aborted') return;
      const text = result.content
        .filter((block) => block.type === 'text')
        .map((block) => block.text)
        .join(' ');
      const title = cleanTitle(text);
      if (title === undefined) return;
      if (currentName() !== undefined) return;
      if (ctx.sessionManager.getSessionId() !== sessionId) return;
      pi.setSessionName(title);
      applied = true;
    } catch {
      // Stay unnamed and retry on the next turn.
    } finally {
      if (timer !== undefined) clearTimeout(timer);
    }
  }

  pi.on('session_start', (event, ctx) => {
    disposed = false;
    inFlight = false;
    applied = false;
    enabled = false;
    if (ctx.mode !== 'tui') return;
    if (parseActiveAgent(ctx.getSystemPrompt()) !== undefined) return;
    if (event.reason === 'resume' || event.reason === 'fork') return;
    enabled = true;
    if (currentName() !== undefined) applied = true;
  });

  pi.on('session_shutdown', () => {
    disposed = true;
  });

  pi.on('turn_end', (_event, ctx) => {
    if (!enabled || applied || inFlight || disposed) return;
    if (currentName() !== undefined) {
      applied = true;
      return;
    }
    const prompt = firstUserPrompt(ctx.sessionManager.getBranch());
    if (prompt === undefined) return;
    const target = titleModelTarget(readSettings(pi));
    if (target === undefined) return;
    const model = ctx.modelRegistry.find(target.provider, target.model);
    if (model === undefined) return;
    if (!ctx.modelRegistry.hasConfiguredAuth(model)) return;
    const sessionId = ctx.sessionManager.getSessionId();
    inFlight = true;
    void generate(ctx, model, prompt, sessionId).finally(() => {
      inFlight = false;
    });
  });
}
