# quickshell-agenda

Lit Google Agenda et Google Tasks pour le calendrier Quickshell, en lecture seule.
C'est un outil indépendant de l'assistant : son propre client OAuth, ses propres
droits (`calendar.calendarlist.readonly`, `calendar.events.readonly`,
`tasks.readonly`), aucune IA dans la boucle.

```sh
quickshell-agenda                          # une ligne JSON pour Quickshell
quickshell-agenda login --client FICHIER   # autorisation unique dans le navigateur
quickshell-agenda logout                   # oublie l'autorisation et le cache
```

## Mise en place (une fois)

1. Le projet Google Cloud en mode Personnel (`possible-flame-516812-m5`) est partagé avec
   le pont Gmail/Agenda/Tasks de l'assistant : Google Calendar API et Google
   Tasks API y sont activées.
2. Son audience est **Personnel** (*Google Auth Platform*, choix définitif à la
   création) : pas de validation, pas d'écran « application non validée », pas
   d'expiration à 7 jours ; seul le compte créateur peut se connecter.
3. Le client OAuth est de type **Application de bureau** (redirection locale
   `127.0.0.1`, aucun domaine autorisé).
4. Après le rebuild : `quickshell-agenda login --client ~/Downloads/client_secret_….json`,
   accepter dans le navigateur. Le même JSON sert à `quickshell-workspace-mcp login`.

L'identifiant du client et le jeton de rafraîchissement sont rangés ensemble dans
le trousseau GNOME (`application=quickshell-agenda`, `service=google-oauth`) ;
`~/.local/share/keyrings` est déjà persisté. Rien n'est écrit dans `~/.config`.

## Fonctionnement

- Calendriers : ceux cochés dans Google Agenda (plus le principal), récurrences
  développées, événements annulés, refusés et « lieu de travail » ignorés.
  Fenêtre : du 1er du mois d'il y a deux mois au 1er du mois dans sept mois.
- Tâches : toutes les listes, sans les tâches terminées ni masquées. L'API ne
  donne que la date d'échéance, jamais l'heure ; les tâches sans date sont dans
  `undated`.
- Sortie : `{"state":"ok|auth|error","stale":bool,"error":"…","data":{…}}`, avec
  `data.days["AAAA-MM-JJ"]` déjà triés (journées entières, heures, tâches).
- Cache privé `$XDG_CACHE_HOME/quickshell-agenda/agenda.json` (0600) : hors ligne
  ou jeton révoqué, le dernier agenda reste affiché comme périmé.
- Quickshell lance l'outil à l'ouverture du calendrier (au plus une fois par
  minute) et toutes les dix minutes. Google n'envoie pas de notifications push
  sans webhook public : quelques minutes de décalage sont normales.

## Tests

Depuis la racine : `nix develop .#go`, puis `cd tools/quickshell/agenda` et
`go test -race ./...`. Un serveur HTTP local remplace Google ; aucun réseau.
Bibliothèque standard uniquement, donc `vendorHash = null` dans
`packages/quickshell/agenda.nix`.
