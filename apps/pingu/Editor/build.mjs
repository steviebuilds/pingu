#!/usr/bin/env node
// Usage: node build.mjs
// Bundles src/ with esbuild and writes ../Shared/Resources/PinguEditor.html with the JS and CSS inlined.

import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { build, transform } from 'esbuild';

const here = dirname(fileURLToPath(import.meta.url));
const output = join(here, '..', 'Shared', 'Resources', 'PinguEditor.html');

const js = await build({
  entryPoints: [join(here, 'src', 'main.js')],
  bundle: true,
  minify: true,
  format: 'iife',
  target: ['safari16'],
  legalComments: 'none',
  charset: 'utf8',
  write: false,
});
const css = await transform(readFileSync(join(here, 'src', 'style.css'), 'utf8'), {
  loader: 'css',
  minify: true,
  target: ['safari16'],
  legalComments: 'none',
});

const safeForScript = (code) => code.replace(/<\/(script)/gi, '<\\/$1').replace(/<!--/g, '<\\!--');

const html = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:">
<meta name="color-scheme" content="light dark">
<style>${css.code.trim()}</style>
</head>
<body>
<div id="editor"></div>
<script>${safeForScript(js.outputFiles[0].text.trim())}</script>
</body>
</html>
`;

writeFileSync(output, html);
console.log(`wrote ${output} (${(Buffer.byteLength(html) / 1024).toFixed(1)} KB)`);
