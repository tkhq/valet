import { defineConfig } from 'vitest/config';
import { apiProjects } from './packages/api/vitest.config';
import { TESTED_PLUGINS } from './scripts/e2e/lib';

export default defineConfig({
  test: {
    projects: [
      'packages/shared',
      'packages/sdk',
      ...apiProjects,
      'packages/workflow',
      ...TESTED_PLUGINS.map((name) => `packages/${name.replace('@valet/', '')}`),
      {
        test: {
          name: '@valet/sandbox-docker:unit',
          include: [
            'packages/sandbox-docker/test/run-args.test.ts',
            'packages/sandbox-docker/test/browser-companion.test.ts',
            'packages/sandbox-docker/test/browser-companion-lifecycle.test.ts',
          ],
          testTimeout: 60_000,
        },
      },
      'packages/engine',
      'packages/web',
      // The `make e2e` runner's pure library (step table, scorecard) and the
      // post-deploy journeys' pure library (polling, report).
      {
        test: {
          name: 'scripts',
          include: ['scripts/e2e/*.test.ts', 'scripts/post-deploy/*.test.ts'],
        },
      },
    ],
  },
});
