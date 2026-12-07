// Relays the content script to the quickshell-assistant native host: proofreading
// and its review only, never general shell or chat access.
const HOST = 'com.quickshell.spelling';
const ACTIONS = new Set(['correct', 'status', 'decide', 'wait']);
const PROVIDERS = new Set(['gemini', 'qwen']);
const MAX_BYTES = 8000;

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (sender.id !== chrome.runtime.id || !sender.tab || !ACTIONS.has(message?.action) || !PROVIDERS.has(message.provider)
      || typeof message.text !== 'string' || new TextEncoder().encode(message.text).length > MAX_BYTES) return false;
  const {action, text, provider, reportId, status, review} = message;
  chrome.runtime.sendNativeMessage(HOST, {action, text, provider, reportId, status, review}, result => {
    if (chrome.runtime.lastError) reply({ok: false, error: 'Le moteur de correction est indisponible. Applique la configuration NixOS et vérifie Quickshell.'});
    else reply(result);
  });
  return true;
});
