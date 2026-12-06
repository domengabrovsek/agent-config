/**
 * Tests for hooks/lib/deny-gate.ts: glob and path matching, command splitting,
 * normalization, the evaluation per tool, and the hook wrapper's exit codes.
 */

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  candidatePaths,
  commandGlobMatches,
  commandSegments,
  evaluate,
  normalizeSegment,
  pathGlobToRegex,
  stripHeredocs,
} from '../hooks/lib/deny-gate.ts';
import { type DenyRule, loadGateConfig } from '../hooks/lib/deny-rules.ts';

const HOME = '/home/u';
const CWD = '/work/app';

const rules: DenyRule[] = [
  { family: 'path-read', pattern: '**/.env', source: 'Read(**/.env)' },
  { family: 'path-read', pattern: '~/.ssh/**', source: 'Read(~/.ssh/**)' },
  { family: 'path-read', pattern: '**/*.pem', source: 'Read(**/*.pem)' },
  { family: 'path-write', pattern: '**/.env.local', source: 'Edit(**/.env.local)' },
  { family: 'bash', pattern: 'sudo *', source: 'Bash(sudo *)' },
  { family: 'bash', pattern: '*DROP TABLE*', source: 'Bash(*DROP TABLE*)' },
  { family: 'mcp', pattern: 'mcp__jira__*', source: 'mcp__jira__*' },
];

const bash = (command: string) => ({ tool_name: 'Bash', tool_input: { command }, cwd: CWD });

describe('commandGlobMatches', () => {
  it('treats * as any text and nothing else as special', () => {
    assert.equal(commandGlobMatches('sudo *', 'sudo rm x'), true);
    assert.equal(commandGlobMatches('a.b *', 'aXb c'), false);
  });

  it('lets a trailing space-star match the bare command', () => {
    assert.equal(commandGlobMatches('git push *', 'git push'), true);
  });
});

describe('commandSegments', () => {
  it('splits top-level operators but not quoted text', () => {
    assert.deepEqual(commandSegments("cd x && ssh h 'a; sudo b' | tail"), [
      "cd x && ssh h 'a; sudo b' | tail",
      'cd x',
      "ssh h 'a; sudo b'",
      'tail',
    ]);
  });

  it('keeps heredoc bodies out of the segments', () => {
    assert.deepEqual(commandSegments('cat > f <<EOF\nsudo x\nEOF').slice(1), ['cat > f <<EOF']);
  });
});

describe('pathGlobToRegex', () => {
  it('anchors ~/ at home and ** across directories', () => {
    assert.equal(pathGlobToRegex('~/.ssh/**', HOME).test('/home/u/.ssh/id_rsa'), true);
    assert.equal(pathGlobToRegex('~/.ssh/**', HOME).test('/other/.ssh/id_rsa'), false);
  });

  it('matches an unanchored name at any depth, * within one segment', () => {
    assert.equal(pathGlobToRegex('**/.env', HOME).test('/work/app/.env'), true);
    assert.equal(pathGlobToRegex('**/.env', HOME).test('/work/app/.env.example'), false);
    assert.equal(pathGlobToRegex('**/*.pem', HOME).test('/a/b/c.pem'), true);
  });
});

describe('stripHeredocs', () => {
  it('drops the body through the terminator', () => {
    assert.equal(stripHeredocs("a <<'X'\nsecret\nX\nb"), "a <<'X'\nb");
  });
});

describe('candidatePaths', () => {
  it('resolves words against cwd and home, skipping flags, assignments, and prose', () => {
    assert.deepEqual(candidatePaths('grep -n x ~/.npmrc "two words" KEY=/a/.env src/.env', CWD, HOME), [
      '/work/app/grep',
      '/work/app/x',
      '/home/u/.npmrc',
      '/work/app/src/.env',
    ]);
  });
});

describe('evaluate', () => {
  it('blocks a shell command that names a denied path', () => {
    assert.equal(evaluate(bash('cat .env'), rules, { home: HOME })?.rule, 'Read(**/.env)');
    assert.equal(evaluate(bash('sed -n 1p ~/.ssh/config'), rules, { home: HOME })?.rule, 'Read(~/.ssh/**)');
  });

  it('lets existence checks and quoted prose through', () => {
    assert.equal(evaluate(bash('test -f .env && ls .env'), rules, { home: HOME }), undefined);
    assert.equal(evaluate(bash('git commit -m "ignore .env"'), rules, { home: HOME }), undefined);
  });

  it('applies Bash rules to each segment, not to quoted text', () => {
    assert.equal(evaluate(bash('cd x && sudo ls'), rules, { home: HOME })?.rule, 'Bash(sudo *)');
    assert.equal(evaluate(bash("ssh h 'sudo ls'"), rules, { home: HOME }), undefined);
  });

  it('checks edits and MCP tools', () => {
    const edit = { tool_name: 'Edit', tool_input: { file_path: 'app/.env.local' }, cwd: '/w' };
    assert.equal(evaluate(edit, rules, { home: HOME })?.subject, '/w/app/.env.local');
    assert.equal(evaluate({ tool_name: 'mcp__jira__getIssue' }, rules)?.rule, 'mcp__jira__*');
    assert.equal(evaluate({ tool_name: 'mcp__slack__post' }, rules), undefined);
  });
});

describe('normalizeSegment', () => {
  it('drops assignments, wrappers, program dirs, and git global options', () => {
    assert.equal(normalizeSegment('FOO=1 BAR=2 git push -f'), 'git push -f');
    assert.equal(normalizeSegment('command rm -rf x'), 'rm -rf x');
    assert.equal(normalizeSegment('env -u X builtin exec /bin/rm -rf x'), 'rm -rf x');
    assert.equal(normalizeSegment('time -p nice -n 5 nohup git push -f origin x'), 'git push -f origin x');
    assert.equal(normalizeSegment('timeout -s KILL 60 rm -rf x'), 'rm -rf x');
    assert.equal(normalizeSegment('git --attr-source HEAD push -f origin x'), 'git push -f origin x');
    assert.equal(normalizeSegment('git -C . -c a=b --no-pager --git-dir=.git --work-tree . push --force'), 'git push --force');
    assert.equal(normalizeSegment('gh  pr   merge 1'), 'gh pr merge 1');
  });
});

describe('Bash rule bypasses', () => {
  const config = loadGateConfig(join(dirname(fileURLToPath(import.meta.url)), '..', 'settings.json'));
  const realRules = config.status === 'ok' ? config.rules : [];
  const denied = (command: string) => evaluate(bash(command), realRules, { home: HOME })?.rule;

  it('reads the real deny list', () => {
    assert.equal(config.status, 'ok');
  });

  it('blocks every force-push form', () => {
    for (const command of [
      'git push --force origin x',
      'git push --force-with-lease',
      'git push --force-with-lease=x:abc origin x',
      'git push --force-if-includes origin x',
      'git push -uf origin x',
      'git push --mirror origin',
      'git push origin +x',
      'git push origin +HEAD:feat/x',
      'git push --repo origin +HEAD:feat/x',
      'git push --repo=origin +HEAD:feat/x',
      'git -C . push --force',
      'time git push -f origin x',
      'nice git push -f origin x',
      'timeout 60 git push --force origin x',
      '/usr/bin/env git push -f origin x',
      'command -p git push -f origin x',
      'exec -a name git push -f origin x',
      '/usr/bin/time /usr/bin/nice git push -f origin x',
      'timeout --signal KILL 60 git push -f origin x',
      'timeout -- 60 git push -f origin x',
      'env --unset X --chdir . git push -f origin x',
      'nice --adjustment 5 git push -f origin x',
      'git --attr-source HEAD push -f origin x',
      'FOO=1 git push -f',
      'cd /tmp && command git -c k=v push -f origin x',
    ]) {
      assert.notEqual(denied(command), undefined, command);
    }
  });

  it('blocks a push that names main or master as a destination', () => {
    for (const command of [
      'git push origin main',
      'git push origin HEAD:main',
      'git push --repo origin main',
      'git push --repo=origin HEAD:main',
      'git push origin x:refs/heads/master',
      'git push origin :main',
      'git push -u origin master',
      'git push origin --delete main',
      'git --no-pager push origin HEAD:master',
    ]) {
      assert.notEqual(denied(command), undefined, command);
    }
  });

  it('blocks rm with a recursive and a force flag in any order', () => {
    for (const command of ['rm -rf x', 'rm -fr x', 'rm -r -f x', 'rm -Rf x', 'rm -rfv x', 'rm --recursive --force x', 'command rm -rf x', 'X=1 rm -fr x', 'nohup rm -rf x']) {
      assert.notEqual(denied(command), undefined, command);
    }
  });

  it('blocks extra whitespace in a denied command', () => {
    assert.equal(denied('gh  pr merge 1'), 'Bash(gh pr merge *)');
  });

  it('blocks glab and REST API merges', () => {
    for (const command of [
      'glab mr merge 58 --yes',
      'glab mr merge',
      'glab mr accept 58',
      'glab mr accept 58 --yes',
      'glab api -X PUT projects/1/merge_requests/58/merge',
      'glab api --method PUT "projects/g%2Fx/merge_requests/58/merge"',
      'gh api -X PUT repos/o/r/pulls/7/merge',
    ]) {
      assert.notEqual(denied(command), undefined, command);
    }
  });

  it('blocks destructive SQL in common cases', () => {
    for (const command of [
      'psql -c "DROP TABLE x"',
      'psql -c "drop table x"',
      'psql -c "Drop Table x"',
      'psql -c "DROP DATABASE x"',
      'psql -c "drop database x"',
      'psql -c "Drop Database x"',
      'psql -c "TRUNCATE TABLE x"',
      'mysql -e "TRUNCATE TABLE x"',
      'mysql -e "truncate table x"',
      'psql -c "TRUNCATE x"',
      'docker exec db psql -U u -c "truncate member_preferences cascade"',
    ]) {
      assert.notEqual(denied(command), undefined, command);
    }
  });

  it('guards the live gcloud login script but lets the excluded command and worktrees through', () => {
    const edit = (file_path: string) => evaluate({ tool_name: 'Edit', tool_input: { file_path }, cwd: CWD }, realRules, { home: HOME })?.rule;
    const rule = 'Edit(**/agent-config/scripts/gcloud-agent-login.sh)';
    assert.equal(edit(`${HOME}/dev/agent-config/scripts/gcloud-agent-login.sh`), rule);
    assert.equal(denied(`echo x > ${HOME}/dev/agent-config/scripts/gcloud-agent-login.sh`), rule);
    assert.equal(edit(`${HOME}/dev/agent-config/.claude/worktrees/x/scripts/gcloud-agent-login.sh`), undefined);
    assert.equal(denied('~/.agents/scripts/gcloud-agent-login.sh nonprod'), undefined);
  });

  it('guards the live worktree fill script but lets the excluded command and worktrees through', () => {
    const edit = (file_path: string) => evaluate({ tool_name: 'Edit', tool_input: { file_path }, cwd: CWD }, realRules, { home: HOME })?.rule;
    const rule = 'Edit(**/agent-config/scripts/worktree-fill-protected.sh)';
    assert.equal(edit(`${HOME}/dev/agent-config/scripts/worktree-fill-protected.sh`), rule);
    assert.equal(denied(`echo x > ${HOME}/dev/agent-config/scripts/worktree-fill-protected.sh`), rule);
    assert.equal(edit(`${HOME}/dev/agent-config/.claude/worktrees/x/scripts/worktree-fill-protected.sh`), undefined);
    assert.equal(denied(`~/.agents/scripts/worktree-fill-protected.sh ${HOME}/dev/r/.claude/worktrees/x`), undefined);
  });

  it('guards the live draw.io export script but lets the excluded command and worktrees through', () => {
    const edit = (file_path: string) => evaluate({ tool_name: 'Edit', tool_input: { file_path }, cwd: CWD }, realRules, { home: HOME })?.rule;
    const rule = 'Edit(**/agent-config/scripts/drawio-export.sh)';
    assert.equal(edit(`${HOME}/dev/agent-config/scripts/drawio-export.sh`), rule);
    assert.equal(denied(`echo x > ${HOME}/dev/agent-config/scripts/drawio-export.sh`), rule);
    assert.equal(edit(`${HOME}/dev/agent-config/.claude/worktrees/x/scripts/drawio-export.sh`), undefined);
    assert.equal(denied('~/.agents/scripts/drawio-export.sh docs/diagrams/flow.drawio'), undefined);
  });

  it('matches a file tool target through a symlinked directory', () => {
    const home = mkdtempSync(join(tmpdir(), 'deny-gate-home-'));
    try {
      mkdirSync(join(home, 'dev', 'agent-config', 'scripts'), { recursive: true });
      writeFileSync(join(home, 'dev', 'agent-config', 'scripts', 'gcloud-agent-login.sh'), '');
      mkdirSync(join(home, '.agents'));
      symlinkSync(join(home, 'dev', 'agent-config', 'scripts'), join(home, '.agents', 'scripts'));
      const write = (file_path: string) => evaluate({ tool_name: 'Write', tool_input: { file_path }, cwd: home }, realRules, { home })?.rule;
      const rule = 'Edit(**/agent-config/scripts/gcloud-agent-login.sh)';
      assert.equal(write(join(home, '.agents', 'scripts', 'gcloud-agent-login.sh')), rule);
      assert.equal(write(join(home, '.agents', 'scripts', 'new', '..', 'gcloud-agent-login.sh')), rule);
      assert.equal(write(join(home, '.agents', 'scripts', 'other.sh')), undefined);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  it('still allows the forms the rules do not cover', () => {
    for (const command of [
      'git push -u origin feat/x',
      'git push origin feat/main-fix',
      'git push origin HEAD:feat/x',
      'git push --follow-tags origin feat/x',
      'git -C ../repo push origin feat/x',
      'rm -r dir',
      'rm -f file',
      'gh pr view 1',
      'git commit -m "explain rm -rf and git push -f"',
      'glab mr view 58',
      'glab mr list',
      'glab api projects/1/merge_requests/58/notes',
      'gh api repos/o/r/pulls/7/comments',
      'git merge --ff-only origin/main',
      'git log --merges',
      'truncate -s 0 file.log',
      'grep -rn "TRUNCATE " migrations/',
      'git commit -m "docs: explain TRUNCATE usage"',
    ]) {
      assert.equal(denied(command), undefined, command);
    }
  });
});

describe('hook wrapper', () => {
  const dir = mkdtempSync(join(tmpdir(), 'deny-gate-'));
  after(() => rmSync(dir, { recursive: true, force: true }));
  const source = join(dir, 'settings.json');
  writeFileSync(source, JSON.stringify({ permissions: { deny: ['Read(**/.env)', 'Bash(sudo *)'] } }));
  const wrapper = join(dirname(fileURLToPath(import.meta.url)), '..', 'hooks', 'deny-gate.sh');
  const run = (payload: object, host?: string) =>
    spawnSync('bash', [wrapper], {
      input: JSON.stringify(payload),
      env: { ...process.env, DENY_RULES_SOURCE: source, AGENT_HOOK_HOST: host ?? '' },
      encoding: 'utf8',
    });

  it('exits 2 with the rule on stderr', () => {
    const result = run({ ...bash('cat .env'), cwd: dir });
    assert.equal(result.status, 2);
    assert.match(result.stderr, /Read\(\*\*\/\.env\)/);
  });

  it('enforces Bash rules on every host', () => {
    assert.equal(run(bash('sudo ls')).status, 2);
    assert.equal(run(bash('sudo ls'), 'codex').status, 2);
    assert.equal(run(bash('sudo ls'), 'pi').status, 2);
  });

  it('passes a malformed payload', () => {
    const result = spawnSync('bash', [wrapper], { input: 'not json', env: { ...process.env, DENY_RULES_SOURCE: source }, encoding: 'utf8' });
    assert.equal(result.status, 0);
  });

  it('blocks on Codex when node is missing, and passes elsewhere', () => {
    const empty = mkdtempSync(join(tmpdir(), 'deny-gate-path-'));
    const runBare = (host: string) =>
      spawnSync('/bin/bash', [wrapper], {
        input: JSON.stringify(bash('ls')),
        env: { PATH: empty, DENY_RULES_SOURCE: source, AGENT_HOOK_HOST: host },
        encoding: 'utf8',
      });
    const codex = runBare('codex');
    assert.equal(codex.status, 2);
    assert.match(codex.stderr, /node is not on PATH/);
    assert.equal(runBare('').status, 0);
    rmSync(empty, { recursive: true, force: true });
  });

  it('blocks on Codex when node cannot run the gate', () => {
    const broken = (host: string) =>
      spawnSync('bash', [wrapper], {
        input: JSON.stringify(bash('ls')),
        env: { ...process.env, DENY_RULES_SOURCE: source, AGENT_HOOK_HOST: host, NODE_OPTIONS: '--no-such-node-flag' },
        encoding: 'utf8',
      });
    assert.equal(broken('codex').status, 2);
    assert.notEqual(broken('').status, 2);
  });

  it('blocks on Codex when the deny list cannot be read, and passes elsewhere', () => {
    const missing = (host: string) =>
      spawnSync('bash', [wrapper], {
        input: JSON.stringify(bash('ls')),
        env: { ...process.env, DENY_RULES_SOURCE: join(dir, 'absent.json'), AGENT_HOOK_HOST: host },
        encoding: 'utf8',
      });
    assert.equal(missing('codex').status, 2);
    assert.equal(missing('').status, 0);
  });
});
