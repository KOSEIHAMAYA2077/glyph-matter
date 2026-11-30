import { defineConfig } from 'vite';
import { fileURLToPath } from 'node:url';
export default defineConfig({
  base: './',
  server: { fs: { allow: ['../..'] } },
  build: { rolldownOptions: { input: {
    main: fileURLToPath(new URL('./index.html', import.meta.url)),
    strokes: fileURLToPath(new URL('./strokes.html', import.meta.url)),
    widget: fileURLToPath(new URL('./widget.html', import.meta.url)),
    program: fileURLToPath(new URL('./program.html', import.meta.url)),
    skeleton: fileURLToPath(new URL('./skeleton.html', import.meta.url)),
    ambientLab: fileURLToPath(new URL('./ambient-lab.html', import.meta.url)),
  } } },
});
