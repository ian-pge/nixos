// Tab-level actions that a content script cannot do itself. Every message
// acts only on the tab that sent it.
const allowed = new Set(['http:', 'https:', 'file:', 'chrome:', 'about:', 'view-source:']);

chrome.action.setBadgeBackgroundColor({color: '#ed8796'});
chrome.action.setBadgeTextColor?.({color: '#24273a'});

// Alt+V is a Chrome command: Chrome catches it before the page, so it still
// works on a site where the extension is off. The top frame owns the site.
chrome.commands.onCommand.addListener((command, tab) => {
  if (command === 'toggle-site' && tab?.id !== undefined) chrome.tabs.sendMessage(tab.id, {action: 'toggle'}, {frameId: 0}).catch(() => {});
});

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  const tabId = sender.tab?.id;
  if (sender.id !== chrome.runtime.id || tabId === undefined) return false;
  if (message?.action === 'open' && typeof message.url === 'string') {
    let url;
    try { url = new URL(message.url); } catch { reply({ok: false}); return false; }
    if (!allowed.has(url.protocol)) { reply({ok: false}); return false; }
    chrome.tabs.update(tabId, {url: url.href}).then(() => reply({ok: true}), () => reply({ok: false}));
    return true;
  }
  if (message?.action === 'state' && sender.frameId === 0) {
    chrome.action.setBadgeText({tabId, text: message.disabled ? 'OFF' : ''}).catch(() => {});
    return false;
  }
  // The URL bar and the tab URL belong to the top frame, even when the keys
  // were typed inside an iframe.
  if (message?.action === 'bar' || message?.action === 'url') {
    chrome.tabs.sendMessage(tabId, {action: message.action}, {frameId: 0}).then(reply, () => reply(null));
    return true;
  }
  return false;
});
