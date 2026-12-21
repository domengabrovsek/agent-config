/**
 * Tests for session-title: title cleaning, first-prompt extraction, request
 * shaping, and the fresh-session wiring against a fake pi and ctx. No test
 * starts Pi or calls a real provider.
 */

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import type { ExtensionAPI } from '@earendil-works/pi-coding-agent';

import registerTitle, { cleanTitle, firstUserPrompt, titleRequest } from '../pi/extensions/session-title.ts';

describe('cleanTitle', () => {
  it('cleans model output', () => {
    assert.equal(cleanTitle('"Refactor auth module."'), 'Refactor auth module');
    assert.equal(cleanTitle('`Fix login bug`:'), 'Fix login bug');
    assert.equal(cleanTitle('  Update   flake lock  \n'), 'Update flake lock');
    assert.equal(cleanTitle("'Drop unused helpers'"), 'Drop unused helpers');

    assert.equal(cleanTitle('Auth'), undefined);
    assert.equal(cleanTitle(''), undefined);
    assert.equal(cleanTitle('   '), undefined);
    assert.equal(cleanTitle('one two three four five six seven'), undefined);
    assert.equal(cleanTitle('a'.repeat(61)), undefined);
    assert.equal(cleanTitle(`${'x'.repeat(31)} ${'y'.repeat(30)}`), undefined);
  });

  it('strips terminal escapes', () => {
    assert.equal(cleanTitle('\u001b[31mFix login bug\u001b[0m'), 'Fix login bug');
    assert.equal(cleanTitle('\u001b]0;owned\u0007Fix login bug'), 'Fix login bug');
    assert.equal(cleanTitle('Fix\u0007login\tbug\n'), 'Fix login bug');
  });
});

describe('titleRequest', () => {
  it('caps the prompt and sends no context', () => {
    const prompt = `Explain the title flow. ${'x'.repeat(2500)}`;
    const request = titleRequest(prompt);
    assert.equal(request.messages.length, 1);
    assert.equal(request.messages[0].role, 'user');
    assert.equal(request.messages[0].content.length, 2000);
    assert.equal('tools' in request, false);
    assert.match(request.systemPrompt ?? '', /2 to 6 words/);
    assert.match(request.systemPrompt ?? '', /same language/i);
    assert.match(request.systemPrompt ?? '', /no file paths, commands, URLs, quotes/i);

    const entries = [
      { type: 'system', message: { role: 'system', content: '' } },
      { type: 'message', message: { role: 'assistant', content: [{ type: 'text', text: 'hi' }] } },
      {
        type: 'message',
        message: {
          role: 'user',
          content: [
            { type: 'text', text: 'Add the pane title' },
            { type: 'image', data: 'x', mimeType: 'image/png' },
          ],
        },
      },
      { type: 'message', message: { role: 'user', content: 'second prompt' } },
    ];
    assert.equal(firstUserPrompt(entries), 'Add the pane title');
    assert.equal(firstUserPrompt([]), undefined);
  });
});

type Handler = (event: unknown, ctx: unknown) => unknown;

interface FakeModel {
  provider: string;
  id: string;
}

const MODEL: FakeModel = { provider: 'ollama-cloud', id: 'deepseek-v4.1-flash:1214' };

function reply(text: string, stopReason = 'stop') {
  return { role: 'assistant', content: [{ type: 'text', text }], stopReason, usage: {} };
}

interface HarnessOptions {
  mode?: string;
  systemPrompt?: string;
  sessionName?: string;
  settings?: Record<string, unknown>;
  branch?: unknown[];
  model?: FakeModel | undefined;
  auth?: boolean;
  sessionId?: string;
  timeoutMs?: number;
  complete?: (model: unknown, context: unknown, options: any) => Promise<unknown>;
}

function userBranch(prompt: string): unknown[] {
  return [{ type: 'message', message: { role: 'user', content: prompt } }];
}

function loadExtension(options: HarnessOptions = {}) {
  const handlers = new Map<string, Handler>();
  const state = {
    name: options.sessionName,
    setNames: [] as string[],
    finds: [] as [string, string][],
    calls: [] as { model: unknown; context: any; options: any }[],
    model: 'model' in options ? options.model : MODEL,
    auth: options.auth ?? true,
    branch: options.branch ?? userBranch('Add generated pane titles to Pi'),
    complete: options.complete ?? (async () => reply('Fix pane title')),
    sessionId: options.sessionId ?? 's1',
  };
  const pi = {
    on(name: string, handler: Handler) {
      handlers.set(name, handler);
    },
    getSettings: () => ({
      defaultProvider: 'ollama-cloud',
      defaultModel: 'deepseek-v4.1-flash:1214',
      ...options.settings,
    }),
    getSessionName: () => state.name,
    setSessionName: (name: string) => {
      state.name = name;
      state.setNames.push(name);
    },
  };
  const ctx = {
    mode: options.mode ?? 'tui',
    hasUI: false,
    cwd: '/repo',
    ui: {
      notify() {
        throw new Error('session-title must not notify');
      },
    },
    getSystemPrompt: () => options.systemPrompt ?? '',
    modelRegistry: {
      find(provider: string, modelId: string) {
        state.finds.push([provider, modelId]);
        return state.model;
      },
      hasConfiguredAuth: () => state.auth,
      complete(model: unknown, context: unknown, callOptions: unknown) {
        state.calls.push({ model, context, options: callOptions });
        return state.complete(model, context, callOptions);
      },
    },
    sessionManager: {
      getSessionId: () => state.sessionId,
      getBranch: () => state.branch,
    },
  };
  registerTitle(pi as unknown as ExtensionAPI, { timeoutMs: options.timeoutMs });
  return { handlers, state, ctx };
}

type Harness = ReturnType<typeof loadExtension>;

async function start(h: Harness, reason = 'startup') {
  await h.handlers.get('session_start')!({ type: 'session_start', reason }, h.ctx);
}

async function turn(h: Harness) {
  await h.handlers.get('turn_end')!({ type: 'turn_end' }, h.ctx);
}

function settle() {
  return new Promise((resolve) => setTimeout(resolve, 0));
}

describe('session title extension', () => {
  it('sets the generated name on the first turn', async () => {
    const h = loadExtension({ complete: async () => reply('Fix pane title') });
    await start(h);
    await turn(h);
    await settle();
    assert.deepEqual(h.state.setNames, ['Fix pane title']);
    assert.equal(h.state.name, 'Fix pane title');
    assert.deepEqual(h.state.finds, [['ollama-cloud', 'deepseek-v4.1-flash:1214']]);
    assert.equal(h.state.calls.length, 1);
    assert.equal(h.state.calls[0].model, MODEL);
    assert.equal(h.state.calls[0].context.messages[0].content, 'Add generated pane titles to Pi');
    assert.ok(h.state.calls[0].options.signal instanceof AbortSignal);
  });

  it('returns before the model call resolves', async () => {
    let release!: (value: unknown) => void;
    const pending = new Promise((resolve) => {
      release = resolve;
    });
    const h = loadExtension({ complete: () => pending });
    await start(h);
    await turn(h);
    assert.equal(h.state.calls.length, 1);
    assert.deepEqual(h.state.setNames, []);
    release(reply('Wait for prompt'));
    await settle();
    assert.deepEqual(h.state.setNames, ['Wait for prompt']);
  });

  it('calls the model once per session', async () => {
    const h = loadExtension({ complete: async () => reply('Fix pane title') });
    await start(h);
    await turn(h);
    await settle();
    await turn(h);
    await settle();
    assert.equal(h.state.calls.length, 1);
    assert.equal(h.state.setNames.length, 1);
  });

  it('retries after a failed call', async () => {
    let attempt = 0;
    const h = loadExtension({
      complete: async () => {
        attempt += 1;
        if (attempt === 1) throw new Error('provider down');
        return reply('Recovered title');
      },
    });
    await start(h);
    await turn(h);
    await settle();
    assert.deepEqual(h.state.setNames, []);
    assert.equal(h.state.name, undefined);
    await turn(h);
    await settle();
    assert.deepEqual(h.state.setNames, ['Recovered title']);
    assert.equal(h.state.calls.length, 2);
  });

  it('skips a named session', async () => {
    const named = loadExtension({ sessionName: 'User named session' });
    await start(named);
    await turn(named);
    await settle();
    assert.equal(named.state.calls.length, 0);

    const renamed = loadExtension();
    await start(renamed);
    renamed.state.name = 'Typed name';
    await turn(renamed);
    await settle();
    assert.equal(renamed.state.calls.length, 0);
  });

  it('keeps a user name set during the call', async () => {
    let release!: (value: unknown) => void;
    const pending = new Promise((resolve) => {
      release = resolve;
    });
    const h = loadExtension({ complete: () => pending });
    await start(h);
    await turn(h);
    h.state.name = 'My own name';
    release(reply('Generated title'));
    await settle();
    assert.equal(h.state.name, 'My own name');
    assert.deepEqual(h.state.setNames, []);
  });

  it('skips non-TUI and subagent sessions', async () => {
    for (const mode of ['print', 'rpc', 'json']) {
      const h = loadExtension({ mode });
      await start(h);
      await turn(h);
      await settle();
      assert.equal(h.state.calls.length, 0, mode);
    }

    const child = loadExtension({ systemPrompt: '<active_agent name="QA Expert" />' });
    await start(child);
    await turn(child);
    await settle();
    assert.equal(child.state.calls.length, 0);

    const resumed = loadExtension();
    await start(resumed, 'resume');
    await turn(resumed);
    await settle();
    assert.equal(resumed.state.calls.length, 0);

    const forked = loadExtension();
    await start(forked, 'fork');
    await turn(forked);
    await settle();
    assert.equal(forked.state.calls.length, 0);
  });

  it('resolves the settings default model', async () => {
    const work = loadExtension({ settings: { defaultProvider: 'openai-codex', defaultModel: 'gpt-6.1-sol' } });
    await start(work);
    await turn(work);
    await settle();
    assert.deepEqual(work.state.finds, [['openai-codex', 'gpt-6.1-sol']]);

    const missing = loadExtension({ model: undefined });
    await start(missing);
    await turn(missing);
    await settle();
    assert.equal(missing.state.calls.length, 0);
    missing.state.model = MODEL;
    await turn(missing);
    await settle();
    assert.equal(missing.state.calls.length, 1);

    const noAuth = loadExtension({ auth: false });
    await start(noAuth);
    await turn(noAuth);
    await settle();
    assert.equal(noAuth.state.calls.length, 0);
    noAuth.state.auth = true;
    await turn(noAuth);
    await settle();
    assert.equal(noAuth.state.calls.length, 1);

    const noDefaults = loadExtension({ settings: { defaultProvider: undefined, defaultModel: undefined } });
    await start(noDefaults);
    await turn(noDefaults);
    await settle();
    assert.equal(noDefaults.state.calls.length, 0);
  });

  it('rejects unsafe titles before setting the name', async () => {
    let attempt = 0;
    const h = loadExtension({
      complete: async () => {
        attempt += 1;
        return reply(attempt === 1 ? '\u001b]0;pwned\u0007' : 'Safe title');
      },
    });
    await start(h);
    await turn(h);
    await settle();
    assert.deepEqual(h.state.setNames, []);
    assert.equal(h.state.name, undefined);
    await turn(h);
    await settle();
    assert.deepEqual(h.state.setNames, ['Safe title']);
  });

  it('aborts after the timeout', async () => {
    let aborted = false;
    const h = loadExtension({
      timeoutMs: 20,
      complete: (_model, _context, options) =>
        new Promise((resolve) => {
          options.signal.addEventListener('abort', () => {
            aborted = true;
            resolve(reply('Late title', 'aborted'));
          });
        }),
    });
    await start(h);
    await turn(h);
    await new Promise((resolve) => setTimeout(resolve, 60));
    assert.equal(aborted, true);
    assert.deepEqual(h.state.setNames, []);

    const hung = loadExtension({ timeoutMs: 10, complete: () => new Promise(() => {}) });
    await start(hung);
    await turn(hung);
    await new Promise((resolve) => setTimeout(resolve, 30));
    await turn(hung);
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(hung.state.calls.length, 2);
    assert.deepEqual(hung.state.setNames, []);
  });
});
