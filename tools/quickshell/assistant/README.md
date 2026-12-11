# Quickshell Assistant — backend Go

Conversations Gemini (Antigravity) et Qwen 4 (pi, en local) de l'encoche du bas de Quickshell, et moteur de correction orthographique partagé par la messagerie et l'extension Chrome.
Les deux passent par **ACP** : le serveur d'Antigravity (`agy acp --include-default-customizations=false`, paquet `antigravity-cli` de `llm-agents`) et `pi-acp` (paquet `pi-acp` de `llm-agents`), qui lance `pi --mode rpc`. Aucune donnée Beeper n'entre dans ce processus.

| Conversation | Modèle | Adaptateur ACP | Mode / permissions |
| --- | --- | --- | --- |
| `gemini` | `gemini-4-hydrogen` (`low`, vert) / `gemini-4-neon` (`xhigh`, rouge) | `agy acp` | `accept-edits`, règles `permissions` puis cartes interactives |
| `qwen` | `qwen4` sur `llama-server` (`127.0.0.1:8012`, `system/llama-cpp.nix`) | `quickshell-pi-acp` | ses propres règles `permissions` (`packages/quickshell/pi-agent/permissions.json`), puis cartes interactives |

Le backend lance `agy acp` à la demande au premier message dans son répertoire privé `~/.local/state/quickshell-assistant/sessions/gemini/` (qui porte ses consignes `GEMINI.md` générées par Home Manager). Il sauvegarde l'identifiant de session ACP et appelle `session/load` au redémarrage (en ignorant les mises à jour rejouées pendant le chargement, et en ouvrant une nouvelle session si l'ancienne n'existe plus). Réinitialiser le chat ferme le processus et ouvre une session vierge au prochain message.

### Qwen 4 avec pi

`quickshell-pi-acp` (paquet `packages/quickshell/assistant.nix`) lance `pi-acp` avec son propre répertoire d'agent pi, `~/.local/state/quickshell-assistant/pi/` (`PI_CODING_AGENT_DIR`) : `~/.pi/agent` et ses extensions restent ceux de l'utilisateur. À chaque démarrage, il y copie `packages/quickshell/pi-agent/` : `models.json` (fournisseur `llama-cpp`, API `openai-completions`, réflexion de Qwen par `chat_template_kwargs.enable_thinking`, contexte 32k), `settings.json` (modèle par défaut) et `extensions/`, dont les fichiers remplacent ceux du dossier. pi y garde ses sessions ; `pi-acp` note leur correspondance dans `~/.pi/pi-acp/`, qui n'est pas persisté : après un redémarrage, la conversation reprend dans une nouvelle session pi, l'historique affiché restant intact.

pi ne demande jamais d'autorisation de lui-même. L'extension `confirm-actions.ts` pose la question avant chaque `bash`, `write` et `edit` (`ctx.ui.confirm`, titre = l'outil, message = la commande ou le chemin absolu) ; `pi-acp` la transmet en `session/request_permission` pour un appel `pi-ui-<id>`. Le backend la juge avec les règles de Qwen, `packages/quickshell/pi-agent/permissions.json` (même format que celles d'Antigravity, chemin donné par `QUICKSHELL_ASSISTANT_QWEN_PERMISSIONS`) : `bash` comme `command(…)`, `write` et `edit` comme `write_file(…)`. Toutes les commandes et écritures y sont autorisées sauf les commandes risquées (`rm`, `sudo`, `dd`, `kill`, `systemctl`, `nixos-rebuild`, `git push`, `xargs`, `bash -c`…), dans `ask` : une commande ou une écriture autorisée passe sans carte, les autres affichent une carte (« Lancer cette commande ? », « Écrire ce fichier ? », « Modifier ce fichier ? » avec la commande ou le chemin), sans créer d'étape. Les lectures et recherches de pi (`read`, `ls`, `grep`, `find`) ne demandent jamais rien. Les outils de pi arrivent sans `toolSummary` : `read`, `write`, `edit`, `ls`, `grep` et `find` reçoivent un résumé en français (« Lit config.json »), et `bash` garde sa commande pour titre.

### Gmail, Google Tasks et Google Agenda

Gemini passe par MCP configuré dans `~/.gemini/config/mcp_config.json` (hors Git/Nix, persisté avec `~/.gemini` sous Impermanence) via le pont MCP local stdio unifié `quickshell-workspace-mcp` (`quickshell-assistant --workspace-mcp <gmail|calendar|tasks>`) :

- Gmail (`quickshell-workspace-mcp gmail`) : appelle directement l'API REST officielle `gmail.googleapis.com` (fils, messages, brouillons, envoi/réponse/transfert en texte ou HTML, pièces jointes locales et téléchargement dans `~/.cache/quickshell-workspace-mcp/attachments`, signature Gmail, spam, libellés et filtres)
- Google Agenda (`quickshell-workspace-mcp calendar`) : appelle directement l'API REST officielle `www.googleapis.com/calendar/v3` (agendas partagés via `list_calendars`, événements, liens Google Meet, rappels, récurrence, disponibilité/visibilité, `suggest_time` via FreeBusy)
- Google Tasks (`quickshell-workspace-mcp tasks`) : appelle directement l'API REST officielle `tasks.googleapis.com` (tâches, sous-tâches, déplacement et gestion complète des listes)

Les trois serveurs appellent directement les API REST de Google. L'identifiant du client OAuth et le jeton de rafraîchissement sont dans le trousseau GNOME (`application=quickshell-assistant`, `service=google-oauth`) ; chaque processus garde son jeton d'accès en mémoire et le renouvelle seul. Rien n'est écrit sur disque.

Connexion : un projet Google Cloud en audience **Personnel** (pas de validation, pas d'expiration à 7 jours, seul le compte créateur peut se connecter), avec `gmail.googleapis.com`, `calendar-json.googleapis.com` et `tasks.googleapis.com` activées et un client OAuth **Application de bureau**. Puis `quickshell-workspace-mcp login client_secret_….json` : redirection locale sur `127.0.0.1` avec PKCE, sans domaine autorisé, droits complets Gmail, Agenda et Tasks. Le widget agenda (`quickshell-agenda login`) réutilise le même client, en lecture seule. `agy acp --include-default-customizations=false` charge automatiquement `~/.gemini/config/mcp_config.json`.

### Messages Beeper

`quickshell-workspace-mcp beeper` donne à Gemini cinq outils sur l'API locale de Beeper Desktop (`http://localhost:23373/v1`, ou `BEEPER_API_URL` si elle reste locale) : `search_chats` (par titre puis par participant), `list_messages` (plus anciens d'abord, `olderCursor` pour remonter), `search_messages`, `draft_message` et `send_message` (texte, réponse facultative). Le jeton est celui du panneau Messages, lu via `secret-tool` dans le trousseau (`application=quickshell-beeper`, `service=beeper-api`) ou `BEEPER_ACCESS_TOKEN` ; il n'est jamais transmis à l'agent. Lire ne marque pas la conversation lue.

`draft_message` est la voie par défaut pour écrire un message : le texte et les fichiers éventuels (`attachments`, chemins absolus, copiés par le panneau comme une pièce jointe choisie à la main) arrivent dans le champ de saisie de la conversation du panneau Messages, qui s'ouvre dessus, et l'utilisateur l'envoie lui-même. Rien ne part vers Beeper, donc aucune confirmation. L'outil appelle la commande IPC `draftBeeperMessage` du shell (`qs --config top-bar ipc call topbar draftBeeperMessage '<json>'`) et refuse si la conversation contient déjà un brouillon, en mémoire dans le shell ou enregistré dans `~/.local/state/quickshell-beeper/state.json`. `send_message` ne sert que si l'utilisateur demande explicitement d'envoyer.

`draft_message` et `send_message` exigent le `chatTitle` renvoyé par `search_chats`, et le serveur refuse si le titre réel de `chatID` diffère. Pour `send_message`, la carte de confirmation affiche ce titre avec le texte. Un échec réseau ou HTTP 5xx n'est jamais réessayé : l'outil répond que l'envoi est incertain. Règles dans `settings.json` : `mcp(beeper/*)` en `allow`, `mcp(beeper/send_message)` en `ask`. Les étapes de ces outils ont le type `messages`.

### Fenêtre Chrome de l'utilisateur

Le serveur `chrome` est le serveur officiel Chrome DevTools MCP (`packages/chrome-devtools-mcp.nix`, lancé par `quickshell-chrome-mcp`). Avec `--autoConnect`, il s'attache au Chrome stable déjà ouvert : onglets, pages, formulaires, captures, JavaScript, avec les sessions de l'utilisateur. Prérequis unique : activer le débogage distant dans `chrome://inspect/#remote-debugging`. Chrome demande d'autoriser chaque connexion et affiche son bandeau d'automatisation tant qu'elle dure ; après 10 minutes sans appel, le serveur se déconnecte. Les nouveaux onglets s'ouvrent en arrière-plan, les statistiques d'usage et l'envoi d'URL à CrUX sont désactivés, et les fichiers (captures, envois) sont limités au dossier personnel et au dossier temporaire. Règle `mcp(chrome/*)` en `allow` : aucune carte de confirmation. Les étapes ont le type `browser`.

### Permissions interactives ACP

Lorsqu'Antigravity envoie une requête ACP `session/request_permission` pendant un tour, le backend évalue d'abord les règles `permissions` (`deny` > `ask` > `allow`) de `~/.gemini/antigravity-cli/settings.json` (celles de Qwen, ci-dessus, suivent les mêmes principes) pour les outils `mcp(…)`, `read_file(…)`, `write_file(…)`, `command(…)` et `read_url(…)` / `download_url(…)` / `execute_url(…)` (un domaine, ses sous-domaines compris, ou `*`) (afin que les règles configurées s'appliquent aussi en mode ACP). `command(*)` autorise toute commande terminal, `command(git)` celles qui commencent par `git`. Une ligne de commande vaut sa commande la plus risquée : elle est découpée aux `;`, `&`, `|`, retours à la ligne, parenthèses et backquotes, sans mots-clés de shell (`do`, `then`…) ni affectations `VAR=valeur` en tête ; chaque commande doit être autorisée, et une seule qui demande ou refuse décide (`git status && rm -rf ~` demande si `rm` est dans `ask`). La session tourne en mode `accept-edits`, pas `auto` : le mode `auto` lance les commandes dans le sandbox `bwrap` d'Antigravity, qui échoue souvent juste après le démarrage du serveur. En `accept-edits`, les commandes tournent directement et Antigravity demande une permission pour chacune ; la règle `command(*)` y répond sans carte. Antigravity n'applique pas lui-même `command(*)` en ACP. Si une confirmation manuelle reste requise, il attache la demande en cours (`permission`) au message assistant dans les snapshots `changed` et `status`, et suspend uniquement l'exécution de l'outil jusqu'à réception de `respondPermission`. Le choix de l'utilisateur renvoie `{"outcome": {"outcome": "selected", "optionId": "…"}}` à l'agent et poursuit le même tour. Annuler (`cancel`), réinitialiser (`reset`) ou fermer Quickshell répond `{"outcome": {"outcome": "cancelled"}}`.

### Correction orthographique (partagée avec Beeper et Chrome)

La correction locale Qwen (`Ctrl+Alt+Tab`) appelle directement `llama-server` (Qwen4-35B-A3B, `system/llama-cpp.nix`) par son API compatible OpenAI sur `127.0.0.1:8012` : sans réflexion (`enable_thinking: false`), sortie contrainte par un schéma JSON, 4 096 tokens max, délai 75 s ; une réponse coupée (`finish_reason` autre que `stop`) est refusée.
La correction Gemini (`Alt+Tab`) lance un `agy acp` éphémère dans un répertoire temporaire vide, distinct du chat : modèle `gemini-4-hydrogen`, `thought_level` `low` (environ cinq secondes), toute demande d’outil refusée, session fermée (`session/close`) à la fin. Antigravity garde son propre prompt système, où un `systemPrompt` ajouté pèse peu : les consignes partent donc dans le message, avec le texte délimité par `<texte>…</texte>`.

## Développement

Depuis la racine NixOS : `nix develop .#go`, puis `cd tools/quickshell/assistant` et `go test -race ./...`. Le binaire de test joue lui-même un serveur ACP scripté (`--fake-acp`) et des serveurs HTTP locaux remplacent llama-server : les tests ne contactent aucun modèle. Le paquet est `packages/quickshell/assistant.nix`. Quand les dépendances changent, remettre `vendorHash` à `lib.fakeHash`, construire une fois, puis reporter le hash indiqué par Nix.

## Persistance

`$XDG_STATE_HOME/quickshell-assistant` (sinon `~/.local/state/quickshell-assistant`), en `0700`, conservé par l'impermanence :

- `state.json` (`0600`, écrit atomiquement) : messages affichés, brouillon, niveau de réflexion et identifiant de session ACP de `gemini`. Les clés de conversations obsolètes sont ignorées au chargement.
- `sessions/gemini/` : répertoire de travail d'`agy acp`, contenant `GEMINI.md`.

Une réponse en cours lors d'un arrêt devient « interrupted » ; elle n'est jamais relancée.

## Protocole QML

Une ligne JSON par requête : `{"id":1,"method":"status","params":{"conversation":"gemini"}}`.
Réponse : `{"id":1,"result":…}` ou `{"id":1,"error":{"code":"…","message":"…"}}`.
`conversation` vaut `gemini` ou `qwen` ; absent, c'est la conversation sélectionnée (`select`, enregistrée dans `state.json`, `gemini` au départ). Les commandes sont traitées dans l'ordre ; seule `correctText` s'exécute dans une file dédiée (quatre au plus).

| Méthode | Paramètres → résultat |
| --- | --- |
| `select` | `{conversation}` → snapshot de `status` ; mémorise la conversation affichée (Ctrl+Tab). Les autres continuent en arrière-plan |
| `status` | `{conversation}` → `{conversation, revision, resetRevision, generating, thinkingLevel, thinkingLevels, items, hasMore, oldestCursor, draft}` (50 derniers messages) |
| `messages` | `{conversation, cursor?}` → page ; curseurs opaques |
| `send` | `{conversation, text, images?}` (16 Ko au plus) → `{messageID}`. Un seul tour actif. `images` : jusqu'à 8 chemins rendus par `pasteImage` ; le texte peut alors être vide. Les images partent dans le prompt ACP en blocs `image` (base64) |
| `pasteImage` | `{conversation}` → `{path, url, mimeType}`. Copie l'image du presse-papiers (`wl-paste`, PNG, JPEG, WebP ou GIF, 20 Mo au plus) dans `attachments/`. `reset` supprime les images des messages effacés ; au démarrage, les images collées non envoyées de plus d'un jour sont supprimées |
| `respondPermission` | `{conversation, requestId, optionId}` → `{ok: true}` ; répond à la demande de permission ACP en attente sur le tour courant |
| `cancel` | `{conversation}` envoie `session/cancel` ACP et conserve le texte reçu (`stopped`) |
| `reset` | `{conversation}` → snapshot vide, nouvelle session ACP, brouillon gardé |
| `setThinking` | `{conversation, level}` (Gemini : `low` = Hydrogen rapide, `xhigh` = Neon réflexion poussée ; Qwen : `off` = sans réflexion, `high` = avec) → métadonnées, met à jour `thought_level` (et `model` pour Gemini) immédiatement via `session/set_config_option` sur une session active |
| `search` | `{conversation, query}` → `{ids}` ; chaque mot, sans casse ni accents |
| `getDraft`, `saveDraft` | `{conversation}` / `{conversation, text}` → `{text}` |
| `correctText` | `{text, conversation: qwen ou gemini, reportId, review: true}` → proposition `{text, edits, skipped, explanations, reportId}` |
| `decideCorrection` | `{reportId, status: accept ou reject}` valide une proposition prête ou annule le calcul ; événement `accepted` ou `dismissed` |
| `finishCorrection` | `{reportId, status, text?}` confirme l'application, l'annulation ou l'absence de correction |

Un message vaut `{id, role, isSender, timestamp, text, html, state, thinking, thought?, thoughtHtml?, steps?, durationMs?, activity?, permission?}`. `text` ne garde que la réponse finale. Chaque appel d'outil devient une étape `{kind, action?, summary, detail?, status}` : `kind` (terminal, mail, calendar, tasks, file, web, browser, tool) choisit l'icône ; pour les outils Chrome, `action` dit ce qu'ils font à la page (click, hover, navigate, type, read, look, wait, script), `summary` est le `toolSummary` de l'agent, `detail` la commande ou les arguments exacts, `status` vaut running, done, failed ou stopped. Le texte écrit avant un appel d'outil devient une étape `note` ; s'il n'y a rien après le dernier outil, la dernière note redevient la réponse. Pendant la génération, `activity` résume en une ligne ce que fait l'agent : l'outil en cours, sinon le titre ou la première phrase de sa dernière réflexion (`agent_thought_chunk`). `durationMs` est la durée totale du tour. `images` liste les URL des images à afficher : pour l'utilisateur, ses images collées (`file://`) ; pour l'agent, les images Markdown `![…](…)` de sa réponse (http(s), `file://`, chemin absolu ou `~/`) et ses liens vers des fichiers image locaux. Le HTML ne contient jamais de balise `<img>` : le panneau affiche ces images sous le texte. `html` est le rendu Goldmark pour l'agent, ou le texte échappé de l'utilisateur ; aucune ressource n'est chargée et seuls les liens HTTP(S)/mailto sont actifs. Les formules deviennent des `<span data-math>` rendus par le worker MathJax local.

L'événement `changed` diffuse des snapshots révisionnés portant `conversation`. `resetRevision` écarte les pages antérieures à une réinitialisation. `warning` signale un échec d'écriture.

Le host Native Messaging de Chrome passe par le socket privé `$XDG_RUNTIME_DIR/quickshell-assistant/correction.sock` (`0600`, dossier `0700`).
