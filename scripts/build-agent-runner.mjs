// Build the bundled, self-contained helper without changing the human upload page.
import { readFile, writeFile } from 'node:fs/promises';

const file = path => new URL('../' + path, import.meta.url);
const read = path => readFile(file(path), 'utf8');
const [shell, browser, node, python] = await Promise.all([
  read('request-page/agent/runner.sh'), read('request-page/public/request.mjs'),
  read('request-page/agent/resolve.cjs'), read('request-page/agent/resolve.py'),
]);
const script = shell.replace('@@NODE@@', () => browser.trimEnd() + '\n\n' + node.trimEnd())
  .replace('@@PYTHON@@', () => python.trimEnd()).trimEnd() + '\n';
const output = file('request-page/public/send-v1.sh');
if (process.argv[2] === '--check') {
  if (await readFile(output, 'utf8') !== script) throw new Error('Run node scripts/build-agent-runner.mjs to regenerate send-v1.sh.');
} else {
  await writeFile(output, script);
}
