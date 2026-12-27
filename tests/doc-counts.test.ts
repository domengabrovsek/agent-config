/**
 * Checks the counts written in docs/ against the files they count.
 */

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (path: string): string => readFileSync(join(root, path), 'utf8');
const tracked = (glob: string): string[] =>
  execFileSync('git', ['ls-files', `:(glob)${glob}`], { cwd: root, encoding: 'utf8' }).split('\n').filter(Boolean);
const frontmatter = (path: string): string => /^---\n([\s\S]*?)\n---\n/.exec(read(path))?.[1] ?? '';

const skills = tracked('skills/*/SKILL.md');
const modelInvoked = skills.filter((path) => !/^disable-model-invocation: true$/m.test(frontmatter(path)));
const rules = tracked('rules/*.md');
const alwaysLoaded = rules.filter((path) => !/^paths:/m.test(frontmatter(path)));
const personas = tracked('agents/*.md');
const denyRules: string[] = JSON.parse(read('settings.json')).permissions.deny;

const documented: [doc: string, pattern: RegExp, actual: number][] = [
  ['docs/architecture.md', /(\d+) workflows/, skills.length],
  ['docs/architecture.md', /(\d+) detailed standards/, rules.length],
  ['docs/architecture.md', /(\d+) expert personas/, personas.length],
  ['docs/architecture.md', /the (\d+) rules without `paths:`/, alwaysLoaded.length],
  ['docs/skills.md', /(\d+) skills work this way/, modelInvoked.length],
  ['docs/personas.md', /^(\d+) personas:/m, personas.length],
  ['docs/hooks.md', /`settings\.json` holds (\d+) rules/, denyRules.length],
];

describe('documented counts', () => {
  for (const [doc, pattern, actual] of documented) {
    it(`${doc} matches ${pattern.source}`, () => {
      assert.equal(Number(pattern.exec(read(doc))?.[1]), actual);
    });
  }
});
