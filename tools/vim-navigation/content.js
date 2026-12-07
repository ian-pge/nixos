(() => {
  'use strict';
  // Hint letters: home row first. Never ';', which is the ★ latch of the
  // Lafayette layout.
  const ALPHABET = 'asdfjklghrueiwo';
  const STEP = 70;
  const MODIFIERS = new Set(['Shift', 'Control', 'Alt', 'AltGraph', 'Meta', 'CapsLock', 'Fn', 'Dead', 'Process', 'Unidentified']);
  const TEXT_INPUTS = new Set(['text', 'search', 'url', 'tel', 'email', 'password', 'number', 'date', 'datetime-local', 'month', 'week', 'time']);
  const CLICK_ROLES = new Set(['button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
    'option', 'treeitem', 'combobox', 'textbox', 'searchbox', 'slider', 'spinbutton']);
  const CSS = `
    .hint{position:fixed;font:700 12px/1.25 ui-monospace,"JetBrains Mono","DejaVu Sans Mono",monospace;padding:1px 4px;
      border-radius:4px;background:#eed49f;color:#24273a;box-shadow:0 1px 3px #0008,0 0 0 1px #24273a66;
      text-transform:uppercase;letter-spacing:.04em;white-space:nowrap}
    .hint[hidden]{display:none}
    .hint .typed{color:#24273a59}
    .bar{position:fixed;top:18vh;left:50%;transform:translateX(-50%);width:min(680px,90vw);box-sizing:border-box;
      pointer-events:auto;background:#24273a;border:1px solid #494d64;border-radius:14px;padding:6px;box-shadow:0 18px 50px #000b}
    .bar input{all:unset;box-sizing:border-box;display:block;width:100%;padding:10px 14px;font:16px/1.4 system-ui,sans-serif;
      color:#cad3f5;caret-color:#c6a0f6}
    .bar input::placeholder{color:#6e738d}
    .bar input::selection{background:#5b6078}
    .toast{position:fixed;bottom:28px;left:50%;transform:translateX(-50%);background:#24273a;color:#cad3f5;
      border:1px solid #494d64;border-radius:10px;padding:8px 14px;font:13px/1.3 system-ui,sans-serif;box-shadow:0 8px 24px #0009}`;

  // ---------- DOM helpers

  const isTop = window === window.top;
  const parentOf = el => el.parentElement ?? (el.parentNode instanceof ShadowRoot ? el.parentNode.host : null);
  function deepActive() {
    let el = document.activeElement;
    while (el?.shadowRoot?.activeElement) el = el.shadowRoot.activeElement;
    return el;
  }
  function editable(el) {
    if (document.designMode === 'on') return true;
    if (!(el instanceof Element)) return false;
    if (el instanceof HTMLTextAreaElement) return !el.disabled && !el.readOnly;
    if (el instanceof HTMLInputElement) return !el.disabled && !el.readOnly && TEXT_INPUTS.has(el.type);
    if (el instanceof HTMLSelectElement) return !el.disabled;
    if (el.isContentEditable) return true;
    return ['textbox', 'searchbox', 'combobox'].includes(el.getAttribute('role'));
  }
  function* elements(root = document) {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let el = walker.nextNode(); el; el = walker.nextNode()) {
      yield el;
      if (el.shadowRoot) yield* elements(el.shadowRoot);
    }
  }
  const inViewport = r => r.width > 0 && r.height > 0 && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
  // First rectangle of the element that is on screen and not covered.
  function visibleRect(el) {
    const root = el.getRootNode();
    for (const r of el.getClientRects()) {
      if (r.width < 3 || r.height < 3 || !inViewport(r)) continue;
      const left = Math.max(r.left, 0), right = Math.min(r.right, innerWidth);
      const top = Math.max(r.top, 0), bottom = Math.min(r.bottom, innerHeight);
      for (const [x, y] of [[(left + right) / 2, (top + bottom) / 2], [left + 2, top + 2], [right - 2, bottom - 2]]) {
        const hit = root.elementFromPoint?.(x, y);
        if (hit && (hit === el || el.contains(hit))) return r;
      }
    }
    return null;
  }

  // ---------- Overlay (closed shadow root, top layer)

  let ui = null;
  function overlay() {
    if (ui?.host.isConnected) return ui;
    const host = document.createElement('vim-navigation');
    host.setAttribute('style', 'all:initial!important;display:block!important;position:fixed!important;inset:0!important;'
      + 'width:100vw!important;height:100vh!important;margin:0!important;padding:0!important;border:0!important;'
      + 'background:transparent!important;overflow:visible!important;pointer-events:none!important;z-index:2147483647!important');
    host.setAttribute('popover', 'manual');
    const root = host.attachShadow({mode: 'closed'});
    const style = document.createElement('style');
    style.textContent = CSS;
    root.append(style);
    document.documentElement.append(host);
    // The top layer keeps hints above modal dialogs and fullscreen elements.
    try { host.showPopover(); } catch {}
    ui = {host, root};
    return ui;
  }
  function release() {
    if (ui && !hints && !bar && !ui.root.querySelector('.toast')) { ui.host.remove(); ui = null; }
  }
  let toastTimer = 0;
  function toast(text) {
    const {root} = overlay();
    root.querySelector('.toast')?.remove();
    const node = document.createElement('div');
    node.className = 'toast';
    node.textContent = text;
    root.append(node);
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { node.remove(); release(); }, 1400);
  }

  // ---------- Hints

  let hints = null;
  // Prefix-free labels: as many single letters as possible, then pairs.
  function labels(count) {
    const queue = [''];
    let next = 0;
    while (queue.length - next < count || queue.length === 1) {
      const prefix = queue[next++];
      for (const letter of ALPHABET) queue.push(prefix + letter);
    }
    return queue.slice(next, next + count);
  }
  function clickable(el) {
    switch (el.localName) {
      case 'a': return el.hasAttribute('href');
      case 'button': case 'select': case 'textarea': return !el.disabled;
      case 'input': return el.type !== 'hidden' && !el.disabled;
      case 'summary': return true;
    }
    if (el.isContentEditable) return !parentOf(el)?.isContentEditable;
    const role = el.getAttribute('role');
    if (role && CLICK_ROLES.has(role)) return el.getAttribute('aria-disabled') !== 'true';
    if (el.hasAttribute('onclick')) return true;
    const tabindex = el.getAttribute('tabindex');
    if (tabindex !== null && Number(tabindex) >= 0) return true;
    return null;
  }
  const textField = el => editable(el) && !(el instanceof HTMLSelectElement) && (!el.isContentEditable || !parentOf(el)?.isContentEditable);
  function collect(test) {
    const found = [];
    for (const el of elements()) {
      if (el === ui?.host) continue;
      let match = test(el);
      if (match === false) continue;
      if (match === null) {
        // Plain elements with click handlers usually show a pointer cursor.
        // Only the outermost one gets a hint.
        if (!inViewport(el.getBoundingClientRect()) || getComputedStyle(el).cursor !== 'pointer') continue;
        const parent = parentOf(el);
        if (parent && getComputedStyle(parent).cursor === 'pointer') continue;
      }
      const rect = visibleRect(el);
      if (!rect) continue;
      // Skip a child that exactly covers an element that already has a hint.
      const near = (a, b) => Math.abs(a.left - b.left) < 4 && Math.abs(a.top - b.top) < 4 && Math.abs(a.width - b.width) < 8;
      if (found.slice(-3).some(item => item.el.contains(el) && near(item.rect, rect))) continue;
      found.push({el, rect});
    }
    return found;
  }
  function showHints(items) {
    exitHints();
    const {root} = overlay();
    const layer = document.createElement('div');
    const names = labels(items.length);
    hints = {typed: '', layer, items: items.map(({el, rect}, index) => {
      const node = document.createElement('span');
      node.className = 'hint';
      node.style.left = Math.max(0, Math.min(rect.left, innerWidth - 32)) + 'px';
      node.style.top = Math.max(0, Math.min(rect.top, innerHeight - 18)) + 'px';
      node.textContent = names[index];
      layer.append(node);
      return {el, node, label: names[index]};
    })};
    root.append(layer);
  }
  function exitHints() {
    if (!hints) return;
    hints.layer.remove();
    hints = null;
    release();
  }
  function hintKey(event) {
    if (event.key === 'Escape') { exitHints(); return; }
    let typed = hints.typed;
    if (event.key === 'Backspace') typed = typed.slice(0, -1);
    else {
      const letter = event.key.toLowerCase();
      if (letter.length !== 1 || !ALPHABET.includes(letter)) return;
      typed += letter;
    }
    const matches = hints.items.filter(item => item.label.startsWith(typed));
    if (!matches.length) return;
    if (matches.length === 1 && matches[0].label === typed) {
      const target = matches[0].el;
      exitHints();
      activate(target);
      return;
    }
    hints.typed = typed;
    for (const item of hints.items) {
      item.node.hidden = !item.label.startsWith(typed);
      const done = document.createElement('span');
      done.className = 'typed';
      done.textContent = typed;
      item.node.replaceChildren(done, item.label.slice(typed.length));
    }
  }
  let lastTarget = null;
  function activate(el) {
    lastTarget = el;
    if (el instanceof HTMLSelectElement) {
      el.focus();
      try { el.showPicker(); } catch {}
      return;
    }
    if (textField(el)) { el.focus(); return; }
    const r = el.getClientRects()[0] ?? el.getBoundingClientRect();
    const position = {clientX: r.left + Math.min(r.width / 2, 20), clientY: r.top + r.height / 2};
    const mouse = (type, buttons) => ({bubbles: true, cancelable: true, composed: true, view: window, button: 0, buttons, detail: 1, ...position});
    el.dispatchEvent(new PointerEvent('pointerover', mouse('pointerover', 0)));
    el.dispatchEvent(new MouseEvent('mouseover', mouse('mouseover', 0)));
    el.dispatchEvent(new PointerEvent('pointerdown', {...mouse('pointerdown', 1), pointerType: 'mouse', isPrimary: true}));
    el.dispatchEvent(new MouseEvent('mousedown', mouse('mousedown', 1)));
    el.dispatchEvent(new PointerEvent('pointerup', {...mouse('pointerup', 0), pointerType: 'mouse', isPrimary: true}));
    el.dispatchEvent(new MouseEvent('mouseup', mouse('mouseup', 0)));
    // A dispatched click still follows links and toggles controls.
    el.dispatchEvent(new MouseEvent('click', mouse('click', 0)));
  }

  // ---------- Scrolling

  function scrollable(el, vertical) {
    const room = vertical ? el.scrollHeight - el.clientHeight : el.scrollWidth - el.clientWidth;
    if (room <= 1) return false;
    const overflow = node => node ? getComputedStyle(node)[vertical ? 'overflowY' : 'overflowX'] : 'visible';
    if (el === document.scrollingElement) {
      const html = overflow(document.documentElement);
      return html !== 'hidden' && html !== 'clip' && (html !== 'visible' || !['hidden', 'clip'].includes(overflow(document.body)));
    }
    return ['auto', 'scroll', 'overlay'].includes(overflow(el));
  }
  // The pane the user last clicked, else the page, else the largest pane on
  // screen (web apps that never scroll the document itself).
  function scroller(vertical) {
    const page = document.scrollingElement ?? document.documentElement;
    for (let el = lastTarget?.isConnected ? lastTarget : deepActive(); el && el !== page && el !== document.body; el = parentOf(el)) {
      if (el instanceof Element && scrollable(el, vertical)) return el;
    }
    if (scrollable(page, vertical)) return page;
    let best = null, area = 0;
    for (const el of elements()) {
      if (vertical ? el.scrollHeight - el.clientHeight <= 1 : el.scrollWidth - el.clientWidth <= 1) continue;
      const r = el.getBoundingClientRect();
      const visible = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0)) * Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
      if (visible > area && scrollable(el, vertical)) { best = el; area = visible; }
    }
    return best ?? page;
  }
  // Each key moves a target; frames ease toward it, so held keys stay smooth.
  const motion = {el: null, x: 0, y: 0, frame: 0};
  function moveTo(el, x, y) {
    motion.el = el;
    motion.x = Math.round(Math.max(0, Math.min(x, el.scrollWidth - el.clientWidth)));
    motion.y = Math.round(Math.max(0, Math.min(y, el.scrollHeight - el.clientHeight)));
    if (!motion.frame) motion.frame = requestAnimationFrame(animate);
  }
  function animate() {
    motion.frame = 0;
    const el = motion.el;
    if (!el?.isConnected) return;
    const dx = motion.x - el.scrollLeft, dy = motion.y - el.scrollTop;
    if (Math.abs(dx) < 1 && Math.abs(dy) < 1) {
      if (dx || dy) el.scrollTo({left: motion.x, top: motion.y, behavior: 'instant'});
      return;
    }
    const step = delta => Math.abs(delta) < 3 ? delta : delta * 0.3;
    const before = [el.scrollLeft, el.scrollTop];
    el.scrollTo({left: before[0] + step(dx), top: before[1] + step(dy), behavior: 'instant'});
    if (el.scrollLeft === before[0] && el.scrollTop === before[1]) return;
    motion.frame = requestAnimationFrame(animate);
  }
  function target(vertical) {
    const current = motion.frame && motion.el?.isConnected && scrollable(motion.el, vertical) ? motion.el : scroller(vertical);
    const moving = motion.frame && current === motion.el;
    return {el: current, x: moving ? motion.x : current.scrollLeft, y: moving ? motion.y : current.scrollTop};
  }
  function scrollBy(vertical, amount) {
    const {el, x, y} = target(vertical);
    const delta = typeof amount === 'function' ? amount(el) : amount;
    moveTo(el, vertical ? x : x + delta, vertical ? y + delta : y);
  }
  const halfPage = el => Math.round((el === document.scrollingElement ? innerHeight : el.clientHeight) / 2);

  // ---------- Inputs, URL, history

  function focusInput() {
    const fields = collect(el => textField(el));
    if (fields.length === 1) { activate(fields[0].el); return; }
    if (fields.length > 1) { showHints(fields); return; }
    // Nothing on screen: the first usable field of the page.
    for (const el of elements()) {
      if (textField(el) && el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden') {
        el.scrollIntoView({block: 'center'});
        activate(el);
        return;
      }
    }
    toast('Aucune zone de saisie');
  }
  async function copyUrl() {
    const url = isTop ? location.href : await chrome.runtime.sendMessage({action: 'url'}).catch(() => null) ?? location.href;
    try {
      await navigator.clipboard.writeText(url);
    } catch {
      const copy = event => { event.clipboardData.setData('text/plain', url); event.preventDefault(); event.stopImmediatePropagation(); };
      window.addEventListener('copy', copy, {capture: true, once: true});
      document.execCommand('copy');
      window.removeEventListener('copy', copy, true);
    }
    toast('URL copiée');
  }
  function resolve(text) {
    const value = text.trim();
    if (!value) return null;
    if (/^(https?|file|chrome|view-source):/i.test(value) || /^about:\w/i.test(value)) return value;
    const host = /^(localhost|\d{1,3}(\.\d{1,3}){3}|\[[\da-f:]+\]|([\p{L}\d-]+\.)+\p{L}[\p{L}\d-]*)(:\d{1,5})?([/?#]\S*)?$/iu;
    if (host.test(value)) return (/^(localhost|\d|\[)/i.test(value) ? 'http://' : 'https://') + value;
    return 'https://www.google.com/search?q=' + encodeURIComponent(value);
  }

  let bar = null;
  function openBar() {
    if (isTop) showBar();
    else chrome.runtime.sendMessage({action: 'bar'}).catch(() => {});
  }
  function showBar() {
    exitHints();
    if (bar) { bar.input.focus(); bar.input.select(); return; }
    const {root} = overlay();
    const box = document.createElement('div');
    box.className = 'bar';
    const input = document.createElement('input');
    input.spellcheck = false;
    input.autocomplete = 'off';
    input.placeholder = 'Adresse ou recherche Google';
    input.value = location.href;
    box.append(input);
    root.append(box);
    bar = {box, input, restore: deepActive()};
    input.addEventListener('blur', () => { if (document.hasFocus()) closeBar(false); });
    input.focus();
    input.select();
  }
  function closeBar(restoreFocus) {
    if (!bar) return;
    const {box, restore} = bar;
    bar = null;
    box.remove();
    release();
    if (restoreFocus && restore?.isConnected && restore !== document.body) restore.focus?.({preventScroll: true});
  }
  async function submitBar() {
    const url = resolve(bar.input.value);
    closeBar(!url);
    if (!url) return;
    const result = await chrome.runtime.sendMessage({action: 'open', url}).catch(() => null);
    if (!result?.ok) {
      if (/^https?:/i.test(url)) location.assign(url);
      else toast('Adresse impossible à ouvrir');
    }
  }

  // ---------- Per-site switch (Alt+V)

  // The tab's site, even inside an iframe; www. is the same site.
  const site = (() => {
    let host = location.hostname;
    if (!isTop) try { host = new URL(location.ancestorOrigins[location.ancestorOrigins.length - 1]).hostname; } catch {}
    return host.replace(/^www\./, '') || location.protocol.slice(0, -1);
  })();
  // Off until storage answers, so a disabled site never sees a stolen key.
  let disabled = true;
  function setDisabled(value) {
    disabled = value;
    if (value) { exitHints(); closeBar(false); pending = ''; }
    if (isTop) chrome.runtime.sendMessage({action: 'state', disabled: value}).catch(() => {});
  }
  const listed = sites => Array.isArray(sites) && sites.includes(site);
  chrome.storage.local.get('disabledSites').then(stored => setDisabled(listed(stored.disabledSites)), () => setDisabled(false));
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area === 'local' && changes.disabledSites) setDisabled(listed(changes.disabledSites.newValue));
  });
  async function toggleSite() {
    const {disabledSites = []} = await chrome.storage.local.get('disabledSites');
    const off = !disabledSites.includes(site);
    await chrome.storage.local.set({disabledSites: off ? [...disabledSites, site] : disabledSites.filter(entry => entry !== site)});
    toast(`Navigation Vim ${off ? 'désactivée' : 'réactivée'} sur ${site}`);
  }

  // ---------- Keys

  const repeatable = new Set(['j', 'k', 'h', 'l', 'd', 'u']);
  const bindings = {
    j: () => scrollBy(true, STEP),
    k: () => scrollBy(true, -STEP),
    h: () => scrollBy(false, -STEP),
    l: () => scrollBy(false, STEP),
    d: () => scrollBy(true, halfPage),
    u: () => scrollBy(true, el => -halfPage(el)),
    gg: () => { const {el, x} = target(true); moveTo(el, x, 0); },
    G: () => { const {el, x} = target(true); moveTo(el, x, el.scrollHeight); },
    f: () => { const items = collect(clickable); if (items.length) showHints(items); else toast('Rien à cliquer ici'); },
    gi: focusInput,
    H: () => history.back(),
    L: () => history.forward(),
    yy: () => void copyUrl(),
    o: openBar,
  };
  const prefixes = new Set(Object.keys(bindings).flatMap(keys => [...keys].slice(0, -1).map((_, i) => keys.slice(0, i + 1))));
  let pending = '', lastEscape = -Infinity;
  const swallowed = new Set();
  function swallow(event) {
    event.preventDefault();
    event.stopImmediatePropagation();
    swallowed.add(event.code);
  }
  function blurActive() {
    deepActive()?.blur?.();
    if (document.activeElement !== document.body) document.activeElement?.blur?.();
  }

  window.addEventListener('keydown', event => {
    if (!event.isTrusted || disabled) return;
    // Our URL bar: typing stays in it and is never seen by the page.
    if (bar && event.target === ui?.host) {
      event.stopImmediatePropagation();
      if (event.isComposing) return;
      if (event.key === 'Enter') { event.preventDefault(); void submitBar(); }
      else if (event.key === 'Escape') { event.preventDefault(); closeBar(true); }
      return;
    }
    if (hints) {
      if (event.ctrlKey || event.altKey || event.metaKey) { exitHints(); return; }
      if (MODIFIERS.has(event.key)) return;
      swallow(event);
      hintKey(event);
      return;
    }
    if (event.isComposing || MODIFIERS.has(event.key)) return;
    // Insert mode while a text field has focus. Escape leaves it, unless the
    // page uses it first (closing a suggestion list); twice always leaves.
    if (editable(deepActive())) {
      if (event.key === 'Escape' && !event.ctrlKey && !event.altKey && !event.metaKey) {
        if (event.timeStamp - lastEscape < 600) { swallow(event); blurActive(); lastEscape = -Infinity; }
        else lastEscape = event.timeStamp;
      }
      return;
    }
    if (event.ctrlKey || event.altKey || event.metaKey || event.key === 'Escape') { pending = ''; return; }
    let keys = pending + event.key;
    if (!bindings[keys] && !prefixes.has(keys)) keys = event.key;
    pending = '';
    if (prefixes.has(keys)) { pending = keys; swallow(event); return; }
    if (!bindings[keys]) return;
    swallow(event);
    if (event.repeat && !repeatable.has(keys)) return;
    bindings[keys]();
  }, true);
  window.addEventListener('keydown', event => {
    if (event.isTrusted && !disabled && event.key === 'Escape' && !event.defaultPrevented && editable(deepActive())) {
      blurActive();
      lastEscape = -Infinity;
    }
  });
  window.addEventListener('keyup', event => {
    if (!event.isTrusted) return;
    if (swallowed.delete(event.code) || bar && event.target === ui?.host) event.stopImmediatePropagation();
  }, true);
  // Nothing typed in the URL bar leaks to page listeners.
  for (const type of ['keypress', 'beforeinput', 'input', 'textInput', 'compositionstart', 'compositionupdate', 'compositionend', 'paste', 'copy', 'cut']) {
    window.addEventListener(type, event => { if (bar && event.target === ui?.host) event.stopImmediatePropagation(); }, true);
  }
  window.addEventListener('pointerdown', event => {
    if (!event.isTrusted) return;
    lastTarget = event.composedPath()[0];
    pending = '';
    exitHints();
  }, true);
  window.addEventListener('focusin', () => { pending = ''; }, true);
  // Page scroll, resize or window blur move the targets: hints would lie.
  // Bubbling only, so an element's own scroll (a carousel) does not count.
  for (const type of ['scroll', 'resize', 'blur']) window.addEventListener(type, () => exitHints());
  window.addEventListener('pagehide', () => { exitHints(); closeBar(false); });

  chrome.runtime.onMessage.addListener((message, sender, reply) => {
    if (sender.id !== chrome.runtime.id || !isTop) return false;
    if (message?.action === 'toggle') { void toggleSite(); reply(true); }
    else if (message?.action === 'bar' && !disabled) { showBar(); reply(true); }
    else if (message?.action === 'url') reply(location.href);
    return false;
  });
})();
