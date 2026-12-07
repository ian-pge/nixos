// Exercise the real extension in a private headless Chrome profile.
// Usage: node test.mjs "$(nix build .#vimNavigationExtension --no-link --print-out-paths)"
// (the packaged directory: Nix renders the icons).
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdtemp, readFile, rm} from 'node:fs/promises';
import {createServer} from 'node:http';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
assert.ok(process.argv[2] ?? process.env.VIM_EXTENSION, 'Pass the packaged extension directory');
const extension = path.resolve(process.argv[2] ?? process.env.VIM_EXTENSION);
const expectedID = (await readFile(path.join(here, 'extension-id'), 'utf8')).trim();
const directory = await mkdtemp('/tmp/vim-navigation-test-');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
let stderr = '';
async function until(check, label, timeout = 8000) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) { try { last = await check(); if (last) return last; } catch (error) { last = error; } await delay(40); }
  throw Error(`Timeout: ${label} (last: ${last})\n${stderr.slice(-1200)}`);
}

const page = `<!doctype html><meta charset="utf-8"><title>Test</title>
<style>body{margin:0;font:16px sans-serif}a,button,input,div{display:block;margin:8px}#tall{height:5000px}</style>
<a id="next" href="/next">Suivant</a>
<button id="button" onclick="clicks++">Bouton</button>
<input id="field">
<div id="fake" style="cursor:pointer"><span>Faux bouton</span></div>
<a id="hidden" href="/hidden" style="display:none">Caché</a>
<a id="far" href="/far" style="position:absolute;top:4000px">Loin</a>
<div id="tall"></div>
<script>
  window.clicks = 0; window.fakeClicks = 0; window.keys = []; window.leaked = [];
  document.querySelector('#fake').addEventListener('click', () => fakeClicks++);
  document.addEventListener('keydown', e => keys.push(e.key), true);
  for (const type of ['keydown', 'keypress', 'keyup', 'beforeinput', 'input', 'textInput'])
    window.addEventListener(type, e => { if (e.target.localName === 'vim-navigation') leaked.push(type); }, true);
</script>`;
const pane = `<!doctype html><meta charset="utf-8"><style>html,body{margin:0;height:100%;overflow:hidden}
#side{position:fixed;left:0;width:100px;height:100%;overflow:auto}#side div{height:3000px}
#pane{margin-left:100px;height:100%;overflow:auto}#pane div{height:6000px}</style>
<nav id="side"><div></div></nav><main id="pane"><div>Contenu</div></main>`;
const server = createServer((request, response) => {
  response.setHeader('Content-Type', 'text/html; charset=utf-8');
  response.end(request.url === '/pane' ? pane : page);
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${server.address().port}`;

let browser, socket;
try {
  browser = spawn('google-chrome-stable', ['--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--disable-component-update', '--disable-sync', '--user-data-dir=' + path.join(directory, 'profile'),
    '--remote-debugging-port=0', '--enable-unsafe-extension-debugging', '--window-size=1200,800', 'about:blank'],
    {detached: true, stdio: ['ignore', 'pipe', 'pipe']});
  for (const stream of [browser.stdout, browser.stderr]) stream.on('data', data => { stderr = (stderr + data).slice(-4000); });
  const port = await until(async () => Number((await readFile(path.join(directory, 'profile/DevToolsActivePort'), 'utf8')).split('\n')[0]), 'browser');
  const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
  socket = new WebSocket(version.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => { socket.addEventListener('open', resolve, {once: true}); socket.addEventListener('error', reject, {once: true}); });
  let serial = 0;
  const pending = new Map();
  socket.addEventListener('message', event => { const message = JSON.parse(event.data); pending.get(message.id)?.(message); });
  const call = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    const id = ++serial;
    const timer = setTimeout(() => { pending.delete(id); reject(Error('CDP timeout: ' + method)); }, 15000);
    pending.set(id, message => { clearTimeout(timer); pending.delete(id); message.error ? reject(Error(JSON.stringify(message.error))) : resolve(message.result); });
    socket.send(JSON.stringify({id, method, params, sessionId}));
  });

  const installed = await call('Extensions.loadUnpacked', {path: extension});
  assert.equal(installed.id, expectedID, 'the manifest key gives the expected extension ID');
  const {targetId} = await call('Target.createTarget', {url: origin + '/'});
  const {sessionId} = await call('Target.attachToTarget', {targetId, flatten: true});
  await call('Page.bringToFront', {}, sessionId);
  await call('Emulation.setFocusEmulationEnabled', {enabled: true}, sessionId);
  await call('Browser.grantPermissions', {origin, permissions: ['clipboardReadWrite', 'clipboardSanitizedWrite']});
  const evaluate = async expression => {
    const response = await call('Runtime.evaluate', {expression, returnByValue: true, awaitPromise: true}, sessionId);
    if (response.exceptionDetails) throw Error(JSON.stringify(response.exceptionDetails));
    return response.result.value;
  };
  const loaded = pathname => until(() => evaluate(`location.pathname === ${JSON.stringify(pathname)} && document.readyState === 'complete'`), 'load ' + pathname);
  const vk = key => /^[a-z\d]$/i.test(key) ? key.toUpperCase().charCodeAt(0) : {Escape: 27, Enter: 13, Backspace: 8}[key] ?? 0;
  async function press(key) {
    const shift = key.length === 1 && key !== key.toLowerCase();
    const params = {key, windowsVirtualKeyCode: vk(key), modifiers: shift ? 8 : 0,
      code: /^[a-z]$/i.test(key) ? 'Key' + key.toUpperCase() : key, ...(key.length === 1 ? {text: key} : {})};
    await call('Input.dispatchKeyEvent', {...params, type: 'keyDown'}, sessionId);
    await call('Input.dispatchKeyEvent', {...params, type: 'keyUp'}, sessionId);
  }
  const keys = async sequence => { for (const key of sequence) await press(key); };
  // The overlay lives in a closed shadow root; DevTools can still pierce it.
  async function overlay() {
    const {root} = await call('DOM.getDocument', {depth: -1, pierce: true}, sessionId);
    const text = node => node.nodeType === 3 ? node.nodeValue : (node.children ?? []).map(text).join('');
    const found = {hints: [], bar: false};
    (function walk(node) {
      const attributes = Object.fromEntries((node.attributes ?? []).reduce((pairs, value, i, all) => i % 2 ? pairs : [...pairs, [value, all[i + 1]]], []));
      if (attributes.class === 'hint' && !('hidden' in attributes)) found.hints.push(text(node));
      if (attributes.class === 'bar') found.bar = true;
      for (const child of [...(node.children ?? []), ...(node.shadowRoots ?? [])]) walk(child);
    })(root);
    return found;
  }
  await loaded('/');
  await delay(200);

  // Scrolling is smooth but lands exactly on its target.
  await keys('jjj');
  await until(async () => await evaluate('scrollY') === 210, 'j scrolls 3 × 70 px');
  assert.ok(!(await evaluate('keys')).includes('j'), 'bound keys never reach the page');
  await press('k');
  await until(async () => await evaluate('scrollY') === 140, 'k scrolls back');
  await press('G');
  await until(async () => await evaluate('scrollY === document.documentElement.scrollHeight - innerHeight'), 'G reaches the bottom');
  await keys('gg');
  await until(async () => await evaluate('scrollY') === 0, 'gg reaches the top');
  await press('d');
  await until(async () => await evaluate('scrollY === Math.round(innerHeight / 2)'), 'd scrolls half a page');
  await press('u');
  await until(async () => await evaluate('scrollY') === 0, 'u scrolls back up');

  // Hints: only visible clickable elements, in document order.
  await press('f');
  assert.deepEqual((await until(overlay, 'hints')).hints, ['a', 's', 'd', 'f']);
  await press('s');
  await until(async () => await evaluate('clicks') === 1, 'hint clicks the button');
  assert.deepEqual((await overlay()).hints, [], 'hints close after a choice');
  await keys('ff');
  await until(async () => await evaluate('fakeClicks') === 1, 'hint clicks a pointer-cursor element');
  await press('f');
  await until(async () => (await overlay()).hints.length === 4, 'hints again');
  await press('Escape');
  await until(async () => (await overlay()).hints.length === 0, 'Escape closes hints');

  // Insert mode: keys go to the field; Escape gives them back.
  await keys('fd');
  await until(() => evaluate('document.activeElement.id === "field"'), 'hint focuses the field');
  await keys('jk');
  assert.equal(await evaluate('field.value'), 'jk', 'typing in a field is untouched');
  assert.equal(await evaluate('scrollY'), 0);
  await press('Escape');
  await until(() => evaluate('document.activeElement === document.body'), 'Escape leaves the field');
  await keys('gi');
  await until(() => evaluate('document.activeElement.id === "field"'), 'gi focuses the only field');
  await press('Escape');
  await until(() => evaluate('document.activeElement === document.body'), 'Escape again');

  // Copy the URL.
  await keys('yy');
  await until(async () => await evaluate('navigator.clipboard.readText()') === origin + '/', 'yy copies the URL');

  // URL bar: prefilled, typed text never reaches the page.
  await evaluate('keys.length = 0');
  await press('o');
  await until(async () => (await overlay()).bar, 'o opens the bar');
  await keys([...'127.0.0.1:' + server.address().port + '/typed']);
  assert.deepEqual(await evaluate('leaked'), [], 'no bar event leaks to the page');
  assert.deepEqual(await evaluate('keys'), [], 'no bar keystroke reaches the page');
  await press('Enter');
  await loaded('/typed');

  // History.
  await delay(200);
  await press('H');
  await loaded('/');
  await delay(200);
  await press('L');
  await loaded('/typed');
  await delay(200);
  await keys('fa');
  await loaded('/next');

  // Alt+V. DevTools cannot press a Chrome command, so send what it sends.
  const worker = await until(async () => (await call('Target.getTargets')).targetInfos
    .find(info => info.type === 'service_worker' && info.url.startsWith(`chrome-extension://${expectedID}/`)), 'service worker');
  const {sessionId: workerSession} = await call('Target.attachToTarget', {targetId: worker.targetId, flatten: true});
  const inWorker = async expression => (await call('Runtime.evaluate', {expression, returnByValue: true, awaitPromise: true}, workerSession)).result.value;
  const toggle = () => inWorker("chrome.tabs.query({active: true}).then(([tab]) => chrome.tabs.sendMessage(tab.id, {action: 'toggle'}, {frameId: 0}))");
  const badge = () => inWorker("chrome.tabs.query({active: true}).then(([tab]) => chrome.action.getBadgeText({tabId: tab.id}))");
  await toggle();
  await until(async () => await badge() === 'OFF', 'OFF badge');
  await evaluate('keys.length = 0');
  await keys('jf');
  assert.deepEqual(await evaluate('keys'), ['j', 'f'], 'a disabled site gets every key');
  assert.equal(await evaluate('scrollY'), 0);
  assert.deepEqual((await overlay()).hints, []);
  await evaluate('location.reload()');
  await delay(300);
  await loaded('/next');
  await until(async () => await badge() === 'OFF', 'still OFF after reload');
  await keys('j');
  assert.deepEqual(await evaluate('keys'), ['j'], 'the site stays disabled after a reload');
  await toggle();
  await until(async () => await badge() === '', 'badge cleared');
  await keys('j');
  await until(async () => await evaluate('scrollY') === 70, 'the site is enabled again');

  // Web apps that scroll an inner pane instead of the page.
  await evaluate(`location.href = ${JSON.stringify(origin + '/pane')}`);
  await loaded('/pane');
  await delay(200);
  await keys('jj');
  await until(async () => await evaluate('pane.scrollTop') === 140, 'j scrolls the largest pane');
  assert.equal(await evaluate('side.scrollTop'), 0);
  console.log('vim-navigation: all tests passed');
} finally {
  socket?.close();
  if (browser?.pid) try { process.kill(-browser.pid); } catch {}
  server.close();
  await delay(300);
  await rm(directory, {recursive: true, force: true});
}
