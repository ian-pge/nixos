.pragma library
.import "../../ui/TextSearch.js" as TextSearch

function chatTitle(chat) { return chat ? String(chat.title || chat.name || "Conversation") : "Messages"; }
function isChatUnread(chat) { return !!chat && (chat.unreadCount > 0 || chat.isMarkedUnread === true); }
function orderChats(chats, unreadFirst) {
  // Stable partition of the view only: keep Beeper's order within each group
  // and leave its source list intact for the return to normal ordering.
  if (!unreadFirst) return chats;
  const unread = [], read = [];
  for (const chat of chats) (isChatUnread(chat) ? unread : read).push(chat);
  return unread.concat(read);
}
// Beeper owns priority; unread markers and incoming activity do not change it.
function isChatInInbox(chat) { return !!chat && !chat.isLowPriority; }
function isChatInView(chat, lowPriorityOnly) { return lowPriorityOnly ? chat?.isLowPriority === true : isChatInInbox(chat); }
function chatSubtitle(chat) {
  if (!chat) return "All your conversations, in one place";
  let subtitle = "";
  if (chat.type === "group") {
    const participants = chat.participants;
    const count = typeof participants?.total === "number" && isFinite(participants.total) && participants.total >= 0
      ? participants.total : participants?.hasMore === false && Array.isArray(participants.items) ? participants.items.length : null;
    subtitle = count === null ? "Group conversation" : count + (count === 1 ? " member" : " members");
  }
  return subtitle + (chat.isMuted ? (subtitle ? "  ·  " : "") + "Muted" : "");
}
function chatAvatarSource(chat) {
  let source = chat?.imgURL || "";
  if (!source && chat?.type === "single") {
    const contact = (chat.participants?.items || []).find(participant => participant.isSelf === false && participant.imgURL);
    source = contact?.imgURL || "";
  }
  return source.startsWith("/") ? "file://" + source : source;
}
function initials(title) { return String(title || "?").trim().split(/\s+/).slice(0, 2).map(s => s.charAt(0)).join("").toUpperCase(); }
function stableHash(value) {
  const text = String(value || "");
  let hash = 2166136261;
  for (let i = 0; i < text.length; ++i) hash = Math.imul(hash ^ text.charCodeAt(i), 16777619) >>> 0;
  return hash;
}
function networkBadge(network) {
  const name = String(network || "").trim();
  const key = name.toLowerCase().replace(/[\s_-]/g, "");
  // Brand glyphs from the installed Nerd Font; no remote icon downloads.
  if (key === "all") return {key: "all", name: "All", glyph: "", iconName: "messages-square", logo: true};
  if (key.startsWith("whatsapp")) return {key: "whatsapp", name: "WhatsApp", glyph: "\uf232", logo: true};
  if (key.startsWith("telegram")) return {key: "telegram", name: "Telegram", glyph: "\ue217", logo: true};
  if (key.startsWith("instagram")) return {key: "instagram", name: "Instagram", glyph: "\uf16d", logo: true};
  if (/^(?:local|bridge)?(?:facebook(?:\/?messenger|go)?|messenger)$/.test(key))
    return {key: "messenger", name: "Messenger", glyph: "\u{f020e}", logo: true};
  if (key === "sms" || key === "sms/rcs" || key === "rcs" || key === "androidsms" || key.startsWith("googlemessages"))
    return {key: "sms", name: "SMS", glyph: "", iconName: "message-circle", logo: true};
  if (key === "signal") return {key: "signal", name: "Signal", glyph: "S", logo: false};
  return {key: "other", name: name, glyph: Array.from(name)[0]?.toUpperCase() || "", logo: false};
}
function quickReactions(chat) {
  const reactions = networkBadge(chat?.network).key === "telegram"
    ? ["👍", "🤣", "❤️", "🔥", "💯", "🤡"] : ["👍", "😂", "💜", "🔥", "💯", "🤡"];
  return reactions.map(reaction => allowedReaction(chat, reaction) || reaction);
}
function reactionIdentity(reaction) {
  // Beeper's Telegram capabilities include e.g. 👍 + VS16. Presentation
  // selectors are not different reactions; skin tones and ZWJ sequences are.
  return String(reaction || "").replace(/[\uFE0E\uFE0F]/g, "");
}
function allowedReaction(chat, reaction) {
  const allowed = chat?.capabilities?.allowedReactions;
  if (!Array.isArray(allowed)) return reaction;
  return allowed.find(key => reactionIdentity(key) === reactionIdentity(reaction)) || "";
}
function accountConnectionIssues(accounts, chats) {
  const issues = {};
  const labels = {
    connecting: "Connecting…", connection_required: "Connection required",
    reconnect_required: "Reconnection required", attention_required: "Connection needs attention",
    disconnected: "Disconnected", disabled: "Account disabled"
  };
  for (const account of accounts || []) {
    const id = account.accountID || account.id;
    const message = labels[account.status];
    // Backfilling is a connected account importing history. An absent or new
    // status is not evidence of a failure on older/newer API versions.
    if (!id || typeof message !== "string") continue;
    const chat = (chats || []).find(chat => chat.accountID === id);
    const network = networkBadge(account.network || chat?.network || account.bridge?.type);
    issues[id] = {network: network.key, name: network.name || "Account", message: message};
  }
  return issues;
}
function serviceConnectionIssue(state) {
  return ({
    "loading-token": "Connecting to Beeper…", connecting: "Reconnecting to Beeper…",
    offline: "Beeper is offline", "needs-token": "Connect to Beeper",
    "invalid-token": "Beeper connection needs attention", "keyring-unavailable": "Unlock the keyring to reconnect to Beeper"
  })[state] || "";
}
function networkConnectionIssue(network, issues, serviceIssue) {
  if (serviceIssue) return serviceIssue;
  const messages = Object.values(issues || {}).filter(issue => network === "all" || issue.network === network)
    .map(issue => (network === "all" ? issue.name + ": " : "") + issue.message);
  return Array.from(new Set(messages)).join("\n");
}
function chatConnectionIssue(chat, issues, serviceIssue) {
  if (!chat) return "";
  if (serviceIssue) return serviceIssue;
  if (chat.accountID) return issues?.[chat.accountID]?.message || "";
  return networkConnectionIssue(networkBadge(chat.network).key, issues, "");
}
function senderKey(message) {
  return message?.senderID || (message?.isSender ? "self" : "name:" + (message?.senderName || "Contact"));
}
function selfParticipantIDs(chat, accounts) {
  const ids = (chat?.participants?.items || []).filter(person => person.isSelf === true).map(person => person.id);
  const account = (accounts || []).find(account => (account.id || account.accountID) === chat?.accountID);
  if (account?.user?.id) ids.push(account.user.id);
  return Array.from(new Set(ids.filter(Boolean)));
}
function ownReactionKeys(message, selfIDs) {
  return Array.from(new Set((message?.reactions || [])
    .filter(reaction => selfIDs.includes(reaction.participantID))
    .map(reaction => reaction.reactionKey).filter(Boolean)));
}
function withOwnReactions(message, selfIDs, keys) {
  if (!selfIDs.length) return message;
  const reactions = message.reactions || [];
  const others = reactions.filter(reaction => !selfIDs.includes(reaction.participantID));
  return Object.assign({}, message, {reactions: others.concat(keys.map(key =>
    reactions.find(reaction => selfIDs.includes(reaction.participantID) && reaction.reactionKey === key)
      || {participantID: selfIDs[0], reactionKey: key, emoji: true}))});
}
// The q shortcut only exists in this conversation, for this sender.
function isShelbyCollapseChat(chat) { return !!chat && chatTitle(chat).trim().toLowerCase() === "gausst"; }
function isShelby(profile) { return /(^|\s)shelby(\s|$)/i.test(String(profile?.title || "")); }
function senderProfile(message, chat, accounts) {
  const people = chat?.participants?.items || [];
  let person = message.senderID ? people.find(person => person.id === message.senderID) : null;
  if (!person && message.isSender) {
    const accountID = message.accountID || chat?.accountID;
    person = people.find(person => person.isSelf === true)
      || (accounts || []).find(account => (account.id || account.accountID) === accountID)?.user;
  }
  return {
    id: senderKey(message),
    title: message.isSender ? "You" : message.senderName || person?.fullName || person?.displayName || "Contact",
    imgURL: person?.imgURL || (!message.isSender && chat?.type === "single" ? chat.imgURL || "" : "")
  };
}
function participantProfile(id, chat, accounts, accountID) {
  const person = (chat?.participants?.items || []).find(person => person.id === id);
  const account = (accounts || []).find(account => (account.id || account.accountID) === (accountID || chat?.accountID));
  const isSelf = person?.isSelf === true || (!!id && id === account?.user?.id);
  const user = isSelf ? person || account?.user : person;
  return {
    id: id || "unknown-participant", isSelf: isSelf, anonymous: !id,
    title: isSelf ? "You" : user?.fullName || user?.displayName || user?.username || user?.phoneNumber || id || "?",
    // Only a known peer in a private chat may use that conversation's photo.
    // Never put the group's or sender's picture on an unidentified reactor.
    imgURL: user?.imgURL || (isSelf ? account?.user?.imgURL || "" : person && chat?.type === "single" ? chat.imgURL || "" : "")
  };
}
function messageReactions(message, chat, accounts) {
  const seen = new Set(), reactions = [];
  for (const reaction of message?.reactions || []) {
    const key = reaction.reactionKey || (typeof reaction.emoji === "string" ? reaction.emoji : "") || "♡";
    const participantID = reaction.participantID || "";
    const identity = JSON.stringify([participantID, key]);
    if (participantID && seen.has(identity)) continue;
    seen.add(identity);
    reactions.push({key: key, imgURL: reaction.imgURL || "",
      person: participantProfile(participantID, chat, accounts, message?.accountID),
      // Older aggregate-only data cannot identify the people behind its count.
      count: participantID ? 1 : Math.max(1, Number(reaction.count) || 1)});
  }
  return reactions;
}
function hasReadReceipt(value) {
  return value === true || (typeof value === "string" && value !== "" && !isNaN(Date.parse(value)));
}
// Keep unchanged empty reader models stable when another message gets a receipt.
var emptyReaders = Object.freeze([]);
function messageReaders(message, chat, accounts) {
  // Public API `seen`: boolean, ISO timestamp, or participant ID -> either.
  // Delivery success and our own unread marker do not identify any readers.
  const seen = message?.seen;
  if (seen && typeof seen === "object" && !Array.isArray(seen)) {
    const readers = [];
    for (const id of Object.keys(seen)) {
      if (!hasReadReceipt(seen[id]) || id === message.senderID) continue;
      const person = participantProfile(id, chat, accounts, message?.accountID);
      if (!person.isSelf) readers.push(person);
    }
    return readers.length ? readers : emptyReaders;
  }
  if (!hasReadReceipt(seen) || !message.isSender) return emptyReaders;
  if (chat?.type === "single") {
    for (const person of chat.participants?.items || []) {
      if (person.isSelf !== false) continue;
      const contact = participantProfile(person.id, chat, accounts, message.accountID);
      if (!contact.isSelf) return [contact];
    }
    if (chat.title || chat.name) return [{id: "contact:" + (chat.id || ""),
      title: chat.title || chat.name, imgURL: chat.imgURL || "", isSelf: false, anonymous: false}];
  }
  return [{id: "unidentified-reader", title: "?", imgURL: "", isSelf: false, anonymous: true}];
}
function readersLabel(readers) {
  return !readers?.length ? "" : readers[0].anonymous ? "Read" : "Read by " + readers.map(person => person.title).join(", ");
}
function readReceiptLabel(message, chat, accounts) { return readersLabel(messageReaders(message, chat, accounts)); }
function sameReaders(before, after) {
  return before?.length === after.length && after.every((person, i) => {
    const old = before[i];
    return old.id === person.id && old.title === person.title && old.imgURL === person.imgURL
      && old.isSelf === person.isSelf && old.anonymous === person.anonymous;
  });
}
function readReceiptReaders(messages, chat, accounts, cache) {
  const readers = Object.create(null), rows = Object.create(null);
  const account = (accounts || []).find(account => (account.id || account.accountID) === chat?.accountID);
  const latestOnly = chat?.type === "single" && networkBadge(chat.network || account?.network).key === "telegram";
  const sameProfiles = cache && cache.chat === chat && cache.accounts === accounts;
  let found = false;
  function sent(message) {
    const status = message.sendStatus?.status || "";
    return message.isSender && status !== "PENDING" && !status.startsWith("FAIL");
  }
  // Telegram private chats display a single read-through marker. Walk back
  // in history order so older receipts never need their profiles resolved.
  for (let i = messages.length - 1; i >= 0; --i) {
    const message = messages[i], id = message.id;
    readers[id] = emptyReaders;
    if (!message.seen || (latestOnly && (found || !sent(message)))) continue;
    const previous = cache?.rows?.[id];
    let people = sameProfiles && previous?.message === message ? previous.people : messageReaders(message, chat, accounts);
    if (!people.length) continue;
    // Keep reader Repeaters and photos intact across equivalent API snapshots.
    if (previous && people !== previous.people && sameReaders(previous.people, people)) people = previous.people;
    readers[id] = people;
    if (cache) rows[id] = {message: message, people: people};
    found = true;
  }
  if (cache) { cache.chat = chat; cache.accounts = accounts; cache.rows = rows; }
  return readers;
}
function readReceiptLabels(messages, chat, accounts) {
  const readers = readReceiptReaders(messages, chat, accounts), labels = {};
  for (const id of Object.keys(readers)) labels[id] = readersLabel(readers[id]);
  return labels;
}
function assignSenderColors(previous, identities, palette) {
  const colors = Object.assign({}, previous);
  const used = new Set(Object.values(colors));
  for (const identity of Array.from(new Set(identities)).sort()) {
    if (Object.prototype.hasOwnProperty.call(colors, identity)) continue;
    const hash = stableHash(identity);
    let color = "";
    for (let offset = 0; offset < palette.length; ++offset) {
      const candidate = palette[(hash + offset) % palette.length];
      if (!used.has(candidate)) { color = candidate; break; }
    }
    // Larger groups keep distinct pastel values after the named palette is used.
    let step = Object.keys(colors).length;
    while (!color || used.has(color)) {
      color = Qt.hsla((hash / 4294967296 + step++ * 0.61803398875) % 1, 0.55, 0.76, 1).toString();
    }
    colors[identity] = color;
    used.add(color);
  }
  return colors;
}
function text(message) { return message ? String(message.plainText !== undefined ? message.plainText : message.text || "") : ""; }
// Shared with the assistant chat: one implementation of literal, case- and
// accent-insensitive matching with original offsets.
function escapeTextMarkup(value) { return TextSearch.escapeTextMarkup(value); }
function searchTextRanges(text, query) { return TextSearch.searchTextRanges(text, query); }
function searchExcerpt(message, query, maxLength = 145) {
  const body = (activityBody(message) || "Message").replace(/\s+/g, " ").trim();
  const ranges = searchTextRanges(body, query);
  let start = 0, end = body.length;
  if (end > maxLength) {
    if (maxLength < 3) return maxLength > 0 ? "…" : "";
    const budget = Math.floor(maxLength) - 2;
    const first = ranges[0] || {start: 0, end: 0};
    // Keep the first hit near the left even when the popup is narrow.
    const context = Math.min(Math.floor(budget / 4), Math.max(0, budget - (first.end - first.start)));
    start = Math.max(0, Math.min(first.start - context, end - budget));
    end = start + budget;
    if (start && body[start - 1] !== " ") {
      const space = body.indexOf(" ", start);
      if (space >= 0 && space < first.start) start = space + 1;
    }
    if (end < body.length) {
      const space = body.lastIndexOf(" ", end);
      if (space >= first.end && space > start + budget * 0.7) end = space;
    }
    // The match offsets use UTF-16. Never split a surrogate pair or accent.
    const continuation = /[\uDC00-\uDFFF\u0300-\u036F]/;
    while (start < end && continuation.test(body[start])) ++start;
    while (end > start && continuation.test(body[end])) --end;
  }
  let html = start ? "…" : "", cursor = start;
  for (const range of ranges) {
    if (range.start >= end) break;
    const stop = Math.min(range.end, end);
    html += escapeTextMarkup(body.slice(cursor, range.start))
      + "<b>" + escapeTextMarkup(body.slice(range.start, stop)) + "</b>";
    cursor = stop;
  }
  return html + escapeTextMarkup(body.slice(cursor, end)) + (end < body.length ? "…" : "");
}
// Escaped markup laid out like the plain messageBody: preserved whitespace and
// line breaks, and the same 120 % line height.
function paragraphMarkup(html) {
  return '<p style="white-space:pre-wrap;line-height:120%;margin-top:0;margin-bottom:0;margin-left:0;margin-right:0">'
    + html.replace(/\n/g, '<br/>') + '</p>';
}
function highlightText(text, query, background, foreground) {
  const ranges = searchTextRanges(text, query);
  return ranges.length ? paragraphMarkup(TextSearch.highlightPlain(text, ranges, background, foreground)) : "";
}
// The mouse selection layer: the same escaped text, without any spans.
function selectableText(text) {
  return paragraphMarkup(escapeTextMarkup(text));
}
function quotePreview(message) {
  const body = text(message).trim();
  if (body) return body;
  const attachment = message?.attachments?.[0];
  if (!attachment) return "Message";
  if (attachment.isSticker) return "Sticker";
  const kind = attachmentType(attachment);
  if (kind === "audio") return attachment.isVoiceNote || String(attachment.type || "").startsWith("voice") ? "Voice message" : "Audio";
  return ({image: "Photo", gif: "GIF", video: "Video"})[kind]
    || attachment.fileName || "Attachment";
}
function attachmentType(attachment) {
  const type = String(attachment.type || "").toLowerCase();
  const mime = String(attachment.mimeType || attachment.mime || "").toLowerCase();
  if (attachment.isVoiceNote || type === "voice-note" || type === "voicenote" || type === "voice_note" || type === "audio" || mime.startsWith("audio/")) return "audio";
  if (type === "video" || mime.startsWith("video/")) return "video";
  if (attachment.isGif || type === "gif" || mime === "image/gif") return "gif";
  if (attachment.isSticker || type === "img" || type === "image" || type === "sticker" || mime.startsWith("image/")) return "image";
  return "file";
}
// Presentation only: filename extensions must not change which media player opens.
var attachmentFileStyles = {
  pdf: {kind: "pdf", icon: "file-text", label: "PDF"},
  document: {kind: "document", icon: "file-pen-line", label: "Document"},
  spreadsheet: {kind: "spreadsheet", icon: "file-spreadsheet", label: "Spreadsheet"},
  presentation: {kind: "presentation", icon: "file-chart-column", label: "Presentation"},
  archive: {kind: "archive", icon: "file-archive", label: "Archive"},
  code: {kind: "code", icon: "file-code", label: "Code"},
  text: {kind: "text", icon: "file-text", label: "Text"},
  image: {kind: "image", icon: "file-image", label: "Image"},
  audio: {kind: "audio", icon: "file-music", label: "Audio"},
  video: {kind: "video", icon: "file-video-camera", label: "Video"},
  file: {kind: "file", icon: "file", label: "File"}
};
var attachmentFileExtensions = {
  pdf: ["pdf"],
  document: ["doc", "docx", "docm", "odt", "rtf", "pages"],
  spreadsheet: ["xls", "xlsx", "xlsm", "xlsb", "ods", "csv", "tsv", "numbers"],
  presentation: ["ppt", "pptx", "pptm", "odp", "key"],
  archive: ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst"],
  code: ["js", "jsx", "ts", "tsx", "json", "py", "go", "rs", "c", "h", "cpp", "hpp", "java", "sh", "bash", "nix", "qml", "html", "css", "xml", "yaml", "yml", "toml", "sql"],
  text: ["txt", "md", "markdown", "log"],
  image: ["jpg", "jpeg", "png", "gif", "webp", "svg", "heic", "avif", "bmp", "tif", "tiff"],
  audio: ["mp3", "m4a", "ogg", "opus", "wav", "flac", "aac"],
  video: ["mp4", "mov", "mkv", "webm", "avi", "m4v"]
};
function attachmentFileStyle(attachment) {
  const mime = String(attachment?.mimeType || attachment?.mime || "").split(";", 1)[0].trim().toLowerCase();
  // Prefer a specific MIME type; generic binary/plain-text metadata can fall
  // back to the filename, including uppercase extensions and staged paths.
  if (["application/pdf", "application/x-pdf"].includes(mime)) return attachmentFileStyles.pdf;
  if (/^application\/(vnd\.(ms-excel|openxmlformats-officedocument\.spreadsheetml|oasis\.opendocument\.spreadsheet|apple\.numbers))/.test(mime)
      || ["text/csv", "text/tab-separated-values"].includes(mime)) return attachmentFileStyles.spreadsheet;
  if (/^application\/vnd\.(ms-powerpoint|openxmlformats-officedocument\.presentationml|oasis\.opendocument\.presentation|apple\.keynote)/.test(mime)) return attachmentFileStyles.presentation;
  if (["application/msword", "application/rtf", "text/rtf"].includes(mime)
      || /^application\/vnd\.(ms-word|openxmlformats-officedocument\.wordprocessingml|oasis\.opendocument\.text|apple\.pages)/.test(mime)) return attachmentFileStyles.document;
  if (/^application\/(zip|gzip|x-gzip|x-zip-compressed|x-rar-compressed|vnd\.rar|x-7z-compressed|x-tar|x-bzip2?|x-xz|zstd)$/.test(mime)) return attachmentFileStyles.archive;
  if (mime.startsWith("image/")) return attachmentFileStyles.image;
  if (mime.startsWith("audio/")) return attachmentFileStyles.audio;
  if (mime.startsWith("video/")) return attachmentFileStyles.video;
  if (/^(application|text)\/(json|ld\+json|javascript|x-javascript|typescript|xml|yaml|x-yaml|toml|x-python|x-shellscript|html|css)$/.test(mime)) return attachmentFileStyles.code;
  const name = String(attachment?.fileName || attachment?.path || "").split(/[\\/]/).pop();
  const extension = /\.([a-z0-9]+)$/i.exec(name)?.[1].toLowerCase() || "";
  for (const kind of Object.keys(attachmentFileExtensions))
    if (attachmentFileExtensions[kind].includes(extension)) return attachmentFileStyles[kind];
  const media = attachmentType(attachment || {});
  return attachmentFileStyles[media === "gif" ? "image" : media !== "file" ? media : mime.startsWith("text/") ? "text" : "file"];
}
function attachmentSource(attachment) {
  const source = attachment.srcURL || attachment.url || attachment.path || attachment.id || "";
  return source.startsWith("/") ? "file://" + source : source;
}
function previewKey(chat) { return JSON.stringify([chat.preview, chat.lastActivity]); }
function activityBody(message) {
  if (!message || message.isDeleted) return "";
  if (message.previewReaction) return "Reacted" + (typeof message.previewReaction === "string" ? " " + message.previewReaction : "") + " to your message";
  if (message.isHidden || message.type === "REACTION" || message.type === "NOTICE") return "";
  const body = text(message).trim();
  if (body) return body;
  if (message.attachments?.length) return quotePreview(message);
  return ({IMAGE: "Photo", VIDEO: "Video", VOICE: "Voice message", AUDIO: "Audio", FILE: "File", STICKER: "Sticker", LOCATION: "Location"})[message.type] || "";
}
function preview(chat, previews) {
  if (typeof chat?.preview === "string") return chat.preview;
  const cached = previews?.[JSON.stringify(chat?.id)];
  const resolved = cached && !cached.pending && cached.key === previewKey(chat || {});
  const message = resolved ? cached.message : chat?.preview;
  const body = activityBody(message);
  if (!body) return chat?.preview?.id ? (resolved ? "Message" : "…") : "No messages";
  const sender = message.isSender ? "You" : chat?.type === "group" ? message.senderName : "";
  return (sender ? sender + ": " : "") + body;
}
function time(value) {
  if (!value) return "";
  const date = new Date(typeof value === "number" && value < 100000000000 ? value * 1000 : value);
  return isNaN(date.getTime()) ? "" : Qt.formatDateTime(date, "HH:mm");
}
function dateLabel(value) {
  if (!value) return "";
  const date = new Date(value);
  return isNaN(date.getTime()) ? "" : date.toLocaleDateString(Qt.locale("en_GB"), "dddd d MMMM");
}
function duration(milliseconds) {
  const seconds = Math.floor(Math.max(0, milliseconds) / 1000);
  return Math.floor(seconds / 60) + ":" + (seconds % 60 < 10 ? "0" : "") + seconds % 60;
}
function bytes(value) {
  if (!value) return "";
  return value > 1048576 ? (value / 1048576).toFixed(1) + " MiB" : Math.ceil(value / 1024) + " KiB";
}
function mergeMessages(before, after, indexes, deleted) {
  // History is already chronological. Keep its references for repeat pages,
  // so a no-op refresh does not invalidate every quote, receipt and layout.
  if (!indexes) {
    after = before.concat(after);
    before = [];
    indexes = Object.create(null);
  }
  const updates = Object.create(null), incoming = [];
  for (const message of after) {
    const id = message.id;
    if (!id || deleted?.[id]) continue;
    if (!updates[id]) incoming.push(id);
    updates[id] = message;
  }
  let result = before, reorder = false;
  for (const id of incoming) {
    const index = indexes[id], current = before[index], next = updates[id];
    if (current === next || (current && JSON.stringify(current) === JSON.stringify(next))) continue;
    if (!current && (next.isHidden || next.isDeleted)) continue;
    if (result === before) result = before.slice();
    if (current) result[index] = next;
    else result.push(next);
    if (!current || current.timestamp !== next.timestamp || next.isDeleted || next.isHidden) reorder = true;
  }
  if (!reorder) return result;
  const rows = [];
  for (const message of result) {
    if (!message.isDeleted && !message.isHidden && !deleted?.[message.id])
      rows.push({message, order: rows.length, time: new Date(message.timestamp || 0).getTime()});
  }
  rows.sort((a, b) => a.time - b.time || a.order - b.order);
  return rows.map(row => row.message);
}
function shouldSend(key, modifiers, composing) {
  return !composing && (key === Qt.Key_Return || key === Qt.Key_Enter) && !(modifiers & Qt.ShiftModifier);
}
function supports(chat, operation, message) {
  if (!chat || chat.isReadOnly) return false;
  const capability = chat.capabilities ? chat.capabilities[operation] : undefined;
  if (capability === false || typeof capability === "number" && capability <= 0) return false;
  const maxAge = chat.capabilities ? chat.capabilities[operation + "MaxAge"] : 0;
  if (message && maxAge > 0 && Date.now() - new Date(message.timestamp) > maxAge * 1000) return false;
  return true;
}
function links(message) {
  return (message?.links || []).filter(link => /^(https?:|mailto:)/i.test(link.url || ""));
}
function trimLinkPunctuation(url) {
  const counts = {}, opening = {")": "(", "]": "[", "}": "{"};
  for (const character of url) if ("()[]{}".includes(character)) counts[character] = (counts[character] || 0) + 1;
  while (url) {
    const last = url.slice(-1), first = opening[last];
    if (/[.,;:!?]/.test(last)) url = url.slice(0, -1);
    else if (first && (counts[last] || 0) > (counts[first] || 0)) { --counts[last]; url = url.slice(0, -1); }
    else break;
  }
  return url;
}
function textLinkRanges(body) {
  const ranges = [], pattern = /\b(?:https?:\/\/|mailto:|www\.)[^\s<>"'`“”‘’«»]+/gi;
  let match;
  while ((match = pattern.exec(body)) !== null) {
    const raw = trimLinkPunctuation(match[0]);
    if (raw) ranges.push({start: match.index, end: match.index + raw.length,
      url: /^www\./i.test(raw) ? "https://" + raw : raw});
  }
  return ranges;
}
function youtubeVideoID(host, path, query) {
  let match;
  if (host === "youtu.be") match = /^\/([A-Za-z0-9_-]{11})\/?$/.exec(path);
  else if (["youtube.com", "m.youtube.com", "music.youtube.com"].includes(host)) {
    if (path === "/watch") match = /(?:^|&)v=([A-Za-z0-9_-]{11})(?:&|$)/.exec(query || "");
    else match = /^\/(?:shorts|embed|live)\/([A-Za-z0-9_-]{11})\/?$/.exec(path);
  }
  return match ? match[1] : "";
}
// Use a platform-scoped content key; the full shared URL remains the click/copy target.
function socialPreview(host, path, query) {
  const youtube = youtubeVideoID(host, path, query);
  if (youtube) return {site: "YouTube", id: youtube, video: true, poster: "https://i.ytimg.com/vi/" + youtube + "/hqdefault.jpg"};
  let m;
  if (["instagram.com", "instagr.am"].includes(host)) {
    if (/^\/share\/(?:reel\/)?[\w-]+\/?$/.test(path)) return {site: "Instagram", id: path.replace(/\/$/, ""), video: path.startsWith("/share/reel/"), page: "https://www.instagram.com" + path};
    m = /^\/(?:[\w.]+\/)?(reels?|tv|p)\/([\w-]+)\/?$/.exec(path);
    if (m) return {site: "Instagram", id: m[2], video: m[1] !== "p", page: "https://www.instagram.com/" + (m[1] === "reels" ? "reel" : m[1]) + "/" + m[2] + "/"};
  }
  if (["tiktok.com", "m.tiktok.com", "vm.tiktok.com", "vt.tiktok.com"].includes(host)) {
    m = /^\/@[\w.-]+\/(video|photo)\/(\d+)\/?$/.exec(path);
    if (m) return {site: "TikTok", id: m[2], video: m[1] === "video", page: "https://www.tiktok.com" + path};
    m = (host === "vm.tiktok.com" || host === "vt.tiktok.com" ? /^\/([\w-]+)\/?$/ : /^\/t\/([\w-]+)\/?$/).exec(path);
    if (m) return {site: "TikTok", id: "share/" + m[1], video: true, page: "https://" + host + path};
  }
  if (host === "vimeo.com" || host === "player.vimeo.com") {
    m = /^\/(?:video\/)?(\d+)(?:\/([a-f\d]+))?\/?$/.exec(path);
    if (m) {
      const hash = m[2] || /(?:^|&)h=([a-f\d]+)(?:&|$)/i.exec(query || "")?.[1];
      return {site: "Vimeo", id: m[1], video: true, page: "https://vimeo.com/" + m[1] + (hash ? "/" + hash : "")};
    }
  }
  if (host === "dailymotion.com" || host === "dai.ly") {
    m = (host === "dai.ly" ? /^\/([a-zA-Z0-9]+)\/?$/ : /^\/(?:embed\/)?video\/([a-zA-Z0-9]+)(?:_[^/]*)?\/?$/).exec(path);
    if (m) return {site: "Dailymotion", id: m[1], video: true, poster: "https://www.dailymotion.com/thumbnail/video/" + m[1]};
  }
  return null;
}
function linkPresentation(link) {
  const url = String(link?.url || "").trim();
  if (/^mailto:[^\s]+$/i.test(url)) return {url: url, site: "Email", title: link.title || "Envoyer un e-mail", address: url.slice(7).split("?")[0], key: url, video: false};
  const match = /^(https?):\/\/([^\s/?#]+)([^\s?#]*)(?:\?([^\s#]*))?(?:#[^\s]*)?$/i.exec(url);
  if (!match) return null;
  const host = match[2].slice(match[2].lastIndexOf("@") + 1).toLowerCase().replace(/^www\./, "");
  if (!host) return null;
  const media = socialPreview(host, match[3], match[4]);
  let path = match[3] === "/" ? "" : match[3];
  if (media?.site === "YouTube" && path === "/watch") path += "?v=" + media.id;
  try { path = decodeURI(path); } catch (_) {}
  const title = typeof link.title === "string" ? link.title.trim() : "";
  const img = typeof link.img === "string" ? link.img.trim() : "";
  const authority = match[2], scheme = match[1].toLowerCase();
  // Beeper sometimes drops www from a preview URL. Keep the full path, query and
  // fragment when matching that record, and always open the original text URL.
  const previewKey = authority.includes("@") ? url : scheme + "://" + host + url.slice(match[1].length + 3 + authority.length);
  return {url: url, site: media?.site || host, key: media ? media.site + ":" + media.id : url, previewKey: previewKey,
    title: title && title !== url ? title : media?.video ? "Vidéo " + media.site : media?.site || host,
    summary: typeof link.summary === "string" ? link.summary.trim() : "",
    address: host + path, video: !!media?.video, poster: media?.poster || "", page: media ? media.page || "" : authority.includes("@") ? "" : url,
    img: /^(?:https?:\/\/|(?:local)?mxc:\/\/|file:\/\/\/|\/(?!\/)|data:image\/(?:jpeg|png|webp|gif|avif);base64,)/i.test(img) ? (img.startsWith("/") ? "file://" + img : img) : ""};
}
// Cards are presentation only. Copying a whole message still uses text(message),
// including its original URLs, punctuation, tracking parameters and line breaks.
function messageParts(message) {
  const body = text(message), ranges = textLinkRanges(body);
  if (!ranges.length && !message?.links?.length) return [];
  const metadata = new Map(), aliases = new Map(), used = new Set(), parts = [];
  const byAddress = new Map();
  for (const link of links(message)) {
    const view = linkPresentation(link);
    if (!view) continue;
    const original = linkPresentation({url: link.originalURL});
    if (original && original.key !== view.key) aliases.set(original.key, view.key);
    const previous = metadata.get(view.key);
    if (previous) {
      if (!link.title || link.title === link.url) view.title = previous.title;
      view.img = view.img || previous.img;
      view.summary = view.summary || previous.summary;
    }
    metadata.set(view.key, view);
    if (view.previewKey) byAddress.set(view.previewKey, view.key);
  }
  // A bridge can supply separate preview records for the short and resolved URL.
  for (const [alias, key] of aliases) {
    const short = metadata.get(alias), resolved = metadata.get(key);
    if (!short || !resolved) continue;
    resolved.img = resolved.img || short.img;
    resolved.summary = resolved.summary || short.summary;
    metadata.delete(alias);
  }
  let cursor = 0, cardCount = 0;
  function addText(value) {
    value = value.trim().replace(/\n[ \t]*\n(?:[ \t]*\n)+/g, "\n\n");
    if (value && !/^[\s.,;:!?()[\]{}<>"'“”‘’«»]+$/.test(value)) parts.push({kind: "text", text: value});
  }
  for (const range of ranges) {
    // Literal markup and code remain text, never a link or an HTML resource.
    const before = body.slice(0, range.start), tagStart = before.lastIndexOf("<");
    if (tagStart > before.lastIndexOf(">") && tagStart !== range.start - 1 || before.split("`").length % 2 === 0) continue;
    const view = linkPresentation({url: range.url});
    if (!view) continue;
    const wrapped = body[range.start - 1] === "<" && body[range.end] === ">";
    addText(body.slice(cursor, wrapped ? range.start - 1 : range.start));
    const matched = metadata.has(view.key) ? view.key : byAddress.get(view.previewKey) || view.key;
    const key = aliases.get(view.key) || aliases.get(matched) || matched;
    const preview = metadata.get(key) || view;
    if (!used.has(key)) {
      parts.push({kind: "link", link: Object.assign({}, preview, {url: view.url, address: view.address,
        page: preview.page === preview.url ? view.url : preview.page})});
      used.add(key);
      ++cardCount;
    }
    cursor = wrapped ? range.end + 1 : range.end;
  }
  addText(body.slice(cursor));
  for (const [key, view] of metadata) {
    if (!used.has(key)) { parts.push({kind: "link", link: view}); ++cardCount; }
  }
  return cardCount ? parts : [];
}
// Keyboard navigation follows the same targets and order as the visible cards.
function messageLinks(message) {
  const result = [], seen = new Set();
  for (const part of messageParts(message)) {
    if (part.kind !== "link" || seen.has(part.link.url)) continue;
    seen.add(part.link.url);
    result.push(part.link);
  }
  return result;
}
