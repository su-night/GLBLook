import { build } from 'esbuild';
import { readFile, mkdir, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';

const { outputFiles } = await build({
  entryPoints: ['main.js'],
  bundle: true,
  minify: true,
  target: 'chrome108',
  format: 'iife',
  write: false,
  legalComments: 'inline'
});
const template = (await readFile('index.html', 'utf8')).replaceAll('\r\n', '\n');
const css = template.match(/<style>([\s\S]+?)<\/style>/)?.[1];
if (!css || !template.includes('<!--csp-->') || !template.includes('<!--bundle-->')) {
  throw new Error('Missing template style or placeholder');
}
const script = outputFiles[0].text;
const hash = source => "'sha256-" + createHash('sha256').update(source).digest('base64') + "'";
const csp = [
  "default-src 'none'", "base-uri 'none'", "form-action 'none'",
  "connect-src blob:", "img-src blob:", "worker-src 'none'",
  'script-src ' + hash(script), 'style-src ' + hash(css)
].join('; ');
const license = await readFile('node_modules/three/LICENSE', 'utf8');
const page = template
  .replace('<!--csp-->', '<meta http-equiv="Content-Security-Policy" content="' + csp + '">')
  .replace('<!--bundle-->', () => '<!-- three.js\n' + license + '-->\n<script>' + script + '</script>');
await mkdir('dist', { recursive: true });
await writeFile('dist/index.html', page);
