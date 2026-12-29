// DI 的舞台 bundle 构建入口（Folia/di-stage/），不碰 Folia 自己的 vite.config.ts。
// 产物在 dist-di/，由 DI 的 build.sh 拷进 App Resources/FoliaStage/。
import path from 'path';
import { fileURLToPath } from 'url';
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { traditionalLocalePlugin } from './dev/i18n/traditionalLocalePlugin.mjs';
import { nebbiaStrokesPlugin } from './dev/nebbia/nebbiaStrokesPlugin.mjs';
import { createStageNotices } from './di-stage/dependencyNotices.ts';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const notices = createStageNotices(__dirname);

export default defineConfig({
  base: './',
  plugins: [react(), traditionalLocalePlugin(), nebbiaStrokesPlugin(), notices.page],
  worker: { plugins: notices.workers },
  build: {
    outDir: 'dist-di',
    emptyOutDir: true,
    rollupOptions: {
      input: path.resolve(__dirname, 'di-stage/index.html'),
    },
    chunkSizeWarningLimit: 12000,
  },
  optimizeDeps: {
    entries: ['di-stage/index.html'],
  },
});
