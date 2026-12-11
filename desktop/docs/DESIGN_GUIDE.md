# Guide de maintenance du shell Quickshell

Ce guide conserve les raisons des choix et les contraintes difficiles à déduire
d'un seul composant. Le [README](../README.md) centralise installation, commandes
de test et diagnostic. Les valeurs exactes, raccourcis et protocoles détaillés
restent dans le code, l'aide intégrée et les README des outils concernés.

## Architecture et durée de vie

`shell.qml` crée les contrôleurs une fois par session. Son registre `services`
contient uniquement leurs références : pas d'alias de champs, de fonctions
relais ou d'état métier. Les vues parlent à leur contrôleur et demandent les
changements de présentation par signaux.

`ShellCoordinator` décide du mode central, du moniteur cible, des priorités et
de la restauration après authentification. Il ne possède ni modèle de
périphérique, ni mot de passe, ni parseur de protocole, ni processus métier.
`ShellIntegration` expose l'IPC et restaure l'indication de bordure Hyprland.
Les sources QML restent dans `desktop/`, les helpers dans `tools/` et
l'installation dans Home Manager ; séparer les dossiers ne multiplie pas les
services ou les processus par écran.

Chaque écran possède ses vues, mais partage les données et opérations. Un clic
cible son écran ; un raccourci sans cible utilise le moniteur focalisé. Déplacer
un panneau vers un autre écran ne doit ni dupliquer une opération ni effacer un
brouillon. Les écrans non concernés gardent leurs workspaces et n'animent pas
une copie cachée du panneau.

La durée de vie d'une opération n'est pas celle de sa vue. Fermer le Wi-Fi
nettoie scanner, connexion interactive, secret et speed test. Fermer Bluetooth
arrête la découverte, mais une opération native déjà lancée garde son état.
Masquer les updates ne termine pas leur processus. Polkit est un service
générique : une demande externe interrompt puis restaure le panneau et son
moniteur, si celui-ci existe encore.

## Surfaces, géométrie et transitions

### Une surface Wayland stable

Le `PanelWindow` de rendu garde toute la surface du moniteur. Une surface
transparente sans région d'entrée réserve une hauteur fixe : une rangée de
widgets et la marge supérieure. Le rendu ignore cette réserve pour positionner
les groupes sur l'écran physique, sans boucle de redimensionnement.
Animer sa hauteur provoquait des déplacements des modules latéraux lors des
recalculs layer-shell. Seuls les éléments internes changent de taille.
Le masque d'entrée suit les capsules et le panneau réellement présenté ;
l'espace transparent entre eux reste traversable aux clics. Le survol ne
déplace pas les widgets ni leurs zones de clic.

Dans le thème opaque, `DimmingPolicy` prend une décision commune par écran :
assombrir si un special workspace, le chat ou un widget central autre que
workspaces/volume/luminosité/notification/dictée/média est ouvert. La taille du widget
n'intervient pas ; Bluetooth suit aussi cette règle. Notifications, dictée
(enregistrement comme transcription) et indicateur lecture/pause ne demandent pas de voile.
Une exception ne supprime jamais la demande d'un autre élément encore ouvert.
Quand un special workspace est actif, Hyprland conserve son voile natif sous
ses fenêtres : `PanelBackdrop` est immédiatement masqué, même pendant son fondu,
pour ne pas empiler un second voile au-dessus du special workspace. Sa présence
vient de l'instantané par moniteur déjà rafraîchi par `WorkspaceMonitorSync`,
sans polling, temporisation de fermeture ou modification globale de Hyprland.
Hors special workspace, `PanelBackdrop` dessine le voile sous les widgets.
Sa force vient du même `decoration.dim_special` Hyprland, transmis par Home Manager
via `QS_PANEL_DIM_AMOUNT` (repli à 0,6 pour les aperçus). Le voile couvre tout
le fond, y compris entre et derrière les widgets de la barre : réserver une bande
claire en haut créerait une démarcation horizontale. Les widgets de la top bar
et les panneaux sont dessinés au-dessus et ne sont donc pas assombris. Il suit un
fondu court à l'ouverture et à la fermeture, sans bloquer les clics ni ajouter
de zone exclusive. Le plein écran média garde ce même voile sous le chat,
sans ajouter de fond ni modifier l'assombrissement à l'ouverture ou à la fermeture.
La surface Wayland couvre toute la largeur pour ne laisser aucune bande claire
sur les côtés ; `barContent` conserve les marges visuelles de 10 px.
Liquid Glass reste inchangé : son rendu analytique élimine les pixels hors des
régions de verre, donc ce voile non réfractif est désactivé dans ce mode.

Les indicateurs forment une seule rangée en haut, y compris à l'intérieur
des groupes : batteries et quotas GPT/Claude/Gemini à gauche ; mises à jour,
connectivité (micro, notifications, Bluetooth, Wi-Fi), stockage, luminosité,
son et système à droite. Les batteries ajoutent des cadrans horizontalement. La luminosité
précède le son. Les mises à jour et le stockage restent des capsules autonomes,
avec le même espacement que les autres groupes et la marge supérieure
(`barTopInset`, 12 px à l'échelle actuelle). Un seul `GlassShape` appartient
à chaque bloc, les cellules internes gardant leurs propres zones de clic et de
molette. Date, heure et météo occupent une encoche centrée au bord inférieur de
chaque écran, sans contour ni espace réservé dans Hyprland. Elle peut recouvrir
les fenêtres. Son fond reprend les épaules concaves de l'encoche haute, retournées
verticalement ; le texte reste droit. L'encoche partage la hauteur et l'échelle
des autres widgets, y compris pour ses textes et sa pastille. La date française et la météo encadrent une
pastille d'heure cyan électrique (`#00f5ff`), avec texte noir sur cyan et fond
noir pur autour. L'heure est exactement centrée dans l'encoche, avec deux zones
latérales de largeur égale pour la date et la météo. Sa pastille a des extrémités
en demi-cercles. Elle est une seule cible de survol et de clic ouvrant
le calendrier ; ses cellules sont uniquement visuelles. Bluetooth, Wi-Fi, micro et notifications
gardent chacun leur sélection circulaire, sans teinter tout le bloc réseau.
Le volume et la luminosité partagent leur fond, mais seule la sélection du
cadran concerné s'allume pendant un réglage ou l'ouverture de son panneau,
uniquement sur l'écran ciblé. Le fond du bloc commun reste inchangé.
Les mises à jour ont un cercle continu atténué (`barTrackOpacity`, identique à
la piste vide d'une jauge) de leur couleur autour de la capsule entière, en
retrait du fond avec la même marge et la même épaisseur que les cadrans. Il réutilise la région de verre du fond,
sans contour autour de chaque icône. Les icônes et logos des blocs partagent
la taille `barIconSize` de `Theme.js`.
Les pastilles de workspace ont une marge compacte sur les quatre
côtés, y compris pour le workspace spécial. Leur hauteur intérieure est déduite
de la hauteur de la capsule moins deux marges, sans arrondi indépendant : les
demi-cercles intérieur et extérieur restent ainsi concentriques aux extrémités.
La capsule calendrier utilise une typographie compacte avec l'heure en gras. La connectivité garde son fond
commun sans liseré global : micro, notifications et Bluetooth ont un cercle
continu atténué (`barTrackOpacity`, comme la piste vide d'une jauge), et le Wi-Fi utilise un cadran (`BarDial`) dont l'anneau suit la puissance du signal
(plein en Ethernet, piste pointillée hors connexion), de même diamètre
et épaisseur que les cadrans voisins, sans région de verre supplémentaire.
Les cercles et icônes de connectivité gardent leur bleu, atténué à 45 % quand
Bluetooth est éteint, le réseau hors connexion, le micro coupé/indisponible
ou le mode Ne pas déranger actif. Une connexion Ethernet reste pleinement
colorée. L'icône Bluetooth de la barre dépend uniquement de l'alimentation de
l'adaptateur : normale s'il est activé, barrée s'il est éteint ou absent. Le nombre
d'appareils connectés et les annonces BLE passives n'interviennent pas.
Les icônes barrées et les zones de clic restent présentes ; le survol
conserve son accent normal pour que ces commandes restent faciles à trouver.
Les sélections des capsules autonomes sont en retrait du bord,
avec la même marge que les cadrans. Toutes utilisent le même voile d'accent,
défini dans `Theme.js`, par-dessus le fond existant ; le survol ne remplace pas
le matériau du bloc. Les accents propres à chaque catégorie sont conservés.
Il n'y a plus de largeur réservée sur les côtés. La réserve supérieure reste fixe
quand les périphériques changent. `Theme.barGroupHeight` définit la hauteur de
référence, partagée par les workspaces et le notch calendrier du bas. Les courbes
du notch reprennent le rayon des capsules du haut, avec des épaules concaves au
raccord de l'écran. Les workspaces et panneaux
centraux sont centrés sur l'écran physique, indépendamment de la largeur des groupes latéraux.
Les infobulles s'ouvrent sous les cadrans. `Bar.capsuleTopInset` fournit la même
origine verticale aux panneaux centraux et à la messagerie, y compris pendant
leurs transitions. Chaque capsule conserve sa propre région d'entrée ; les
espaces entre elles restent traversables aux clics.
Les marges latérales sont de 10 pixels logiques sur chaque écran, comme les
marges extérieures des fenêtres Hyprland en mosaïque.

CPU, charge GPU, VRAM, RAM, stockage, batteries, son et luminosité affichent leur niveau dans
un cadran complet autour de l'icône. La piste couvre toujours le tour entier ;
la partie remplie part de midi et grandit dans le sens horaire avec la valeur.
La VRAM est le rapport mémoire graphique utilisée / totale, distinct de la
charge du GPU. Les compteurs CPU/GPU/VRAM/RAM utilisent les mesures numériques fraîches ; un GPU
éteint ou une mesure périmée reste inconnu, sans afficher un faux zéro. Les
blocs de cadrans ont les mêmes marges horizontales et verticales ; les coins
restent arrondis autour de la grille, et un cadran seul a un fond rond.
Une mesure absente reste distincte
de zéro (piste pointillée et icône atténuée), et chaque batterie conserve sa
propre couleur d'état. Le survol affiche seulement le pourcentage (`42%`), ou
un tiret pour une mesure inconnue. Les noms et états détaillés restent accessibles
aux technologies d'assistance, sans changer la largeur des blocs.
Le fond de l'infobulle déclare son propre `GlassShape` : il sort des capsules
de la barre. Sans cette géométrie, le compositeur Liquid Glass élimine ses pixels,
même si Qt indique `visible` et `opened`. Vérifier aussi le rendu avec le plugin
chargé dans le compositeur de test, pas seulement l'état QML.

Le cadran des Pixel Buds porte une petite coche lorsque leur connexion audio
au PC est établie : adresse Bluetooth configurée, appareil connecté et sortie
audio Bluetooth présente dans PipeWire. Il ne suffit pas de recevoir une annonce
de batterie. La coche reste présente en pause, même si une autre sortie est celle
par défaut ; elle n'indique pas qu'un morceau joue. `DialBadge` est partagé avec
les compteurs de quota : tous utilisent une petite bulle compacte en surimpression
sur le cadran (en haut à droite pour la coche audio, en bas à droite en lavande
`usageAccent` pour les crédits de reset afin de dégager la tranche 12h–3h). Aucun badge n'ajoute de largeur : les espaces, les
comptes à rebours et les widgets voisins ne bougent pas selon sa présence.
La coche ne modifie ni le pourcentage du boîtier ni les alertes de batterie.
Les propriétés PipeWire des sorties sont suivies par le tracker natif existant,
sans commande périodique, découverte Bluetooth ou modification du routage audio.

Le plafond des widgets centraux vient de `CentralCapsule.panelWidth`, borné par
la largeur de la fenêtre. Il reste indépendant du nombre de workspaces : les
boutons d'un écran ne doivent pas rétrécir les panneaux détaillés.
Seul le calendrier a son propre plafond, `CentralCapsule.calendarPanelWidth`
(460 px, lui aussi borné par la fenêtre) : sa grille de sept colonnes, la météo
et les lignes de l'agenda Google y gagnent en lisibilité.
Mesurer le contenu à sa largeur cible, pas à
sa largeur animée : sinon les retours à la ligne font gonfler puis rétrécir les
notifications et panneaux pendant leur ouverture.

Les capsules centrales sur une seule ligne, hors workspaces compacts, suivent `Theme.barSize`, comme la
barre : hauteur de 41 px à l'échelle actuelle (115 %), avec contenu, marges et largeur
utile proportionnés. Volume, luminosité, musique, dictée et Bluetooth suivent cette
règle ; Wi-Fi et updates ne l'appliquent qu'à leur état compact. Le speed test,
les listes détaillées, le calendrier, le système, le stockage, les lanceurs et
les notifications conservent leur échelle, sous le plafond central défini par `CentralCapsule.panelWidth` (le calendrier
sous `calendarPanelWidth`).
Ne pas agrandir ces panneaux ni ajouter un défilement pour aligner une capsule.
La forme d'onde du chat garde son échelle indépendante de celle de la dictée en barre.

En plein écran, toute la barre du moniteur concerné monte en couche Overlay.
Elle redescend après la fin de la fermeture, sans changer sa géométrie ni sa
réserve. Il n'existe pas d'OSD indépendant à instancier pour ce cas.

### Animation commune

La transformation centrale est monotone, avec décélération à l'arrivée :
pas de ressort, de dépassement de la cible ou de trajet aller-retour.
Une interruption reprend les valeurs effectivement affichées. Source et
destination restent brièvement rendues ensemble, pilotées par une seule
progression ; les composants ne relancent pas chacun leur propre entrée.
`ui/Morph.js` définit les fondus et les rapports de taille communs.
`ui/MorphScale.qml` applique à tous les contenus centraux, chat compris, une
transformation native avec deux rapports indépendants : largeur de la surface
sur largeur du contenu, et hauteur de la surface sur hauteur du contenu.
La mise en page ne suit pas les bords animés : le contenu est temporairement
étiré ou comprimé, puis retrouve ses proportions normales à l'arrivée.
Chaque facteur est borné indépendamment entre `Morph.minScale` et `Morph.maxScale`,
par rapport à la taille normale du contenu. Ce n'est pas une limite d'écart entre
largeur et hauteur : un changement de largeur seul garde la hauteur inchangée.
La même borne continue s'applique à l'entrée, à la sortie et aux interruptions,
sans distinction petit/grand panneau. Quand le plancher de zoom laisse dépasser
le contenu d'une surface encore petite, son `clip` existant masque ce débordement ;
le fond poursuit sa transformation avec les fondus, sans réduire davantage le contenu.
Le centrage suit la surface sans glissement ajouté. Lors d'une interruption,
conserver les largeurs de mise en page visibles et reprendre les rapports
depuis la géométrie réellement affichée, sans seconde horloge d'animation.
L'ajout d'un workspace spécial conserve la largeur affichée des boutons existants.
Seule la place du nouveau bouton grandit, avec la durée, la décélération et les
fondus communs ; son contenu utilise `MorphScale` et reste découpé dans cette place.
La capsule vise la largeur finale, tandis que la rangée suit la largeur présentée,
y compris lorsqu'on inverse le mouvement avant sa fin.
Lors d'une séquence rapide de modes, capturer les opacités
courantes au lieu de faire disparaître brutalement les couches intermédiaires.
Un passage entre deux panneaux ne doit pas afficher les workspaces entre eux.

La recherche d'applications dimensionne sa hauteur selon le
nombre de lignes, sous son plafond existant. L'état vide garde assez d'espace
pour son message. Une fois le lanceur ouvert, le viewport suit la hauteur animée
de la capsule : le champ de recherche reste en haut, sans zoom ni second fondu
à chaque frappe. La capsule reste l'unique propriétaire de cette animation.

Les widgets ne rebondissent pas, y compris la capsule de mises à jour.
Le survol et les états actifs changent seulement la teinte de sélection.
Les animations d'ouverture, de fermeture et de progression restent fluides ;
masquer ou désactiver une vue termine ses animations.

### Passage entre capsule et messagerie

`BeeperBubble` part du rectangle de la capsule. L'ouverture fige ce rectangle
avant de changer de mode ; la fermeture rejoint la destination actuelle.
Pour passer du chat à un panneau, établir d'abord le panneau cible, puis
fermer le chat. Une seule surface peint le verre jusqu'au relais au même
rectangle final. Deux fonds ou une seconde animation de hauteur produiraient
un dernier mouvement parasite.
Les animations de taille de la capsule pilotent ses dimensions intermédiaires,
pas les dimensions empruntées au chat. Au relais, une ancienne animation de
capsule est terminée hors écran : elle ne doit jamais écraser la géométrie du chat.

Les fondus du chat suivent le temps écoulé, comme ceux des autres panneaux,
et non la progression géométrique déjà accélérée. Ils partagent l'horloge du
mouvement et repartent des opacités affichées lors d'une interruption.
Le rayon suit la même règle que la capsule centrale, bornée par sa demi-hauteur,
pour éviter un changement de contour au passage entre les deux surfaces.
Pendant ce passage, la capsule reprend le rectangle animé du chat et ses
contenus suivent les mêmes centrage et zoom indépendant sur chaque axe. Le contenu sortant
est conservé à l'ouverture ; le widget entrant utilise le fondu du chat à la
fermeture, sans lui superposer un second fondu. La géométrie de destination
reste indépendante de ce rectangle animé pour éviter une boucle de taille.

Pendant la fermeture, désactiver le contenu, pas son conteneur visuel :
le collecteur de `GlassShape` ignore les éléments désactivés, même par un
parent, ce qui ferait disparaître le verre avant la fin du trajet.
Les workspaces restent masqués jusqu'au retour réel à la capsule, y compris
lorsqu'un OSD apparaît puis expire pendant que le chat est ouvert.

Le chat est centré dans la zone de travail. Les marges externes de
`BeeperBubble` correspondent aux `general.gaps_out` de Hyprland ; les maintenir
cohérentes. Son contenu garde sa mise en page finale pendant la transformation.

### Encoche du bas et Gemini

L'encoche noire date/heure/météo est une seule surface (`BottomNotch`) qui
possède sa géométrie, son fond à épaules concaves et son `GlassShape`.
`CalendarNotch` n'y est qu'un contenu sans fond. Ouvrir Gemini agrandit cette
surface vers le haut, bord inférieur fixe, avec le langage de la capsule centrale :
taille OutCubic de `Morph.duration`, fondus temporels `Morph.incoming/outgoing`
qui repartent des opacités affichées, `MorphScale` indépendant sur chaque axe.
Le panneau est mis en page à sa taille finale ; ne jamais le faire suivre les
bords animés. Le clic gauche reste le calendrier, le clic droit et Cmd+I ouvrent
Gemini. Le masque d'entrée suit la surface animée. La rangée date/heure/météo reste toujours à sa taille naturelle contre le bord,
sous le chat. Pendant que Gemini pilote Chrome (`AssistantController.compact`), une ligne
centrée de `Theme.barSize(26)` s'ajoute au-dessus, à la largeur de l'encoche,
sans clavier ni assombrissement. Elle montre la dernière action Chrome jusqu'à la
suivante : une icône Lucide et un accent Catppuccin par type d'action
(`Format.browserActions` : clic, survol, navigation, saisie, lecture, capture, attente,
script ; le chat garde une seule icône sarcelle pour toutes les étapes Chrome), le résumé de Gemini, puis son statut comme sur
les étapes du chat (spinner pendant l'action, puis coche, croix ou tiret). Cmd+I bascule entre elle et le chat, qui se
rouvre sur la réponse à la fin.

Un `AssistantData` et un processus `quickshell-assistant` servent toute la
session ; chaque écran n'active que sa vue. Fermer l'encoche n'interrompt pas une
réponse. Le chat passe par ACP : Antigravity (`agy acp`) pour Gemini, avec les outils
Google Workspace fournis par le pont MCP local `quickshell-workspace-mcp`, et pi
(`pi-acp`) pour Qwen 4, chacun lancé à la demande dans son dossier de session
dédié (`sessions/gemini/`, `sessions/qwen/`). Pas de
barre d'en-tête : une conversation vide affiche au centre le logo du modèle, son
nom et le mode actif. Le bouton de reset (balai, `Ctrl+S`) réinitialise la
conversation et sa session ACP en conservant le brouillon. `Ctrl+Tab` (ou `Ctrl+Shift+Tab`) passe de Gemini à **Qwen 4**
(Sky, logo Qwen monochrome de lobe-icons), qui tourne en local avec pi via
`pi-acp` : chaque modèle garde sa conversation et son brouillon, et le choix est
mémorisé par le backend. Le sélecteur de mode est un gros point à droite du
champ de saisie, raccourci d'autant (`Ctrl+L` ou clic), vert pour le mode rapide
et rouge pour le mode approfondi. Pour Gemini : **Gemini 4 Hydrogen** (`low`,
défaut) ou **Gemini 4 Neon** en réflexion poussée (`xhigh`). Pour Qwen, dont le
modèle ne fait qu'activer ou couper sa réflexion : sans réflexion (`off`,
défaut) ou avec (`high`). Le basculement met à jour `thought_level`, et aussi
`model` pour Gemini, sur la session ACP active via
`session/set_config_option`. Lorsqu'une action demande validation
(`session/request_permission`), le chat est flouté en arrière-plan et une carte
centrée affiche l'action proposée (`Entrée` accepte, `Échap` refuse, sans texte
d'instructions).
L'encoche et la messagerie sont exclusives,
comme l'encoche et les panneaux clavier du haut ; les retours passifs (volume, luminosité, notifications, média, dictée)
coexistent. Le focus suit la règle du chat : `HyprlandFocusGrab` sans lien avec
la visibilité, un clic extérieur rend le clavier sans fermer.

Les messages arrivent en HTML produit par le backend : Goldmark pour les réponses,
texte échappé pour ceux de l'utilisateur. Un seul lecteur Qt natif sélectionnable
les affiche ; la recherche ne surligne que les nœuds texte. Une sélection active
conserve sa révision affichée jusqu'à sa libération pour que le streaming ne
déplace pas le texte copié. Les snapshots sont révisionnés : un fragment ancien
ne remplace jamais un état plus récent, et une réinitialisation invalide les pages
en vol. L'historique ancré en bas suit le streaming ; un geste vers le haut libère
l'ancre, et une page plus ancienne conserve la position de lecture.

Les corrections orthographiques de la messagerie et de l'extension Chrome passent
aussi par `quickshell-assistant` : `Ctrl+Alt+Tab` vers Qwen 4 local (llama.cpp) et
`Alt+Tab` vers Gemini via un `agy acp` éphémère qui refuse tout outil. Le texte part
seul, sans historique, et n'est appliqué qu'au brouillon, curseur et focus
inchangés.

## Couleurs et verre

Les pictogrammes d'interface passent par `ui/Icon.qml` et le catalogue Lucide
local. Les contrôleurs retournent des noms sémantiques (`wifi`, `volume-x`,
etc.), pas des caractères de police. La taille, l'épaisseur et la couleur sont
des propriétés du composant ; conserver les boîtes de mise en page lors des
changements d'état. Les libellés restent séparés de l'icône (`iconName` dans
les boutons et cellules partagés). Les workspaces gardent volontairement
Pac-Man, les fantômes et les points vides en Nerd Font. Les logos d'applications, avatars, emojis
utilisateur et notations clavier gardent leur rendu propre. Ne pas ajouter de
shader par icône : Qt met en cache les SVG générés pour la couleur et la taille.

[Theme.js](../ui/Theme.js) est la source des couleurs. Les widgets latéraux et
leurs panneaux centraux partagent leur accent ; ne pas recopier leurs codes
hexadécimaux dans les vues ou dans une seconde table documentaire.
Les couleurs de plateforme Beeper et les repères du clavier sont indépendants
de ces accents, afin qu'un changement de couleur de la barre ne les recolore pas.

Le rose d'action et le jaune d'état ont des rôles distincts dans les workspaces
et contrôles génériques. Les panneaux ayant leur propre accent l'utilisent
pour leurs sélections. Un compteur élevé ne constitue pas à lui seul une erreur ;
distinguer une valeur indisponible de zéro. Les images et icônes fournies par
les applications gardent leurs couleurs. Le thème des bordures Hyprland est
indépendant de celui de Quickshell.

`GlassState.enabled` dépend de la disponibilité du plugin. Le repli opaque
doit rester lisible : ne pas rendre `Theme.background` transparent globalement,
car il sert aussi au texte inversé. `GlassShape` appartient au rectangle qui
porte les transformations et suit son rayon. Après une modification du module
C++, redémarrer le runtime déployé ; un rechargement QML ne recharge pas ce module.

Les sélections internes réutilisent `SelectionSurface` et le verre existant.
Elles ne sont pas une deuxième vitre : pas de `GlassShape`, de flou ou de shader
par ligne. Les sélections pleines inversent le texte pour le contraste ; les
teintes translucides gardent leurs libellés clairs. Le liseré tournant et les
reflets synthétiques de bord ont été retirés volontairement.

## Messagerie

### État, envoi et API

Un `BeeperData` et un backend Go servent toute la session. Les vues par écran
n'activent que le panneau ciblé. La connexion reste vivante quand le chat est
masqué, notamment pour recevoir les notifications. L'interface est en anglais ;
les contenus et noms des conversations ne sont pas traduits.

Ouvrir une conversation, défiler ou écrire ne la marque pas lue. Seuls une
action explicite ou un envoi accepté le font. Un envoi marque jusqu'au dernier
message connu au départ, pour laisser non lus ceux arrivés entre-temps.
Un échec ou un résultat incertain ne change pas la lecture.

Au départ d'un envoi, texte, pièces jointes et réponse sont transférés dans un
instantané persistant distinct du prochain brouillon. Un succès tardif ne doit
jamais effacer ce nouveau brouillon, même s'il est identique. En cas d'échec,
restaurer l'ancien seulement si la saisie est vide ; sinon proposer sa
récupération séparément, sans écraser ni renvoyer automatiquement.
Les pièces jointes des envois incertains restent protégées après redémarrage.
Vérifier la conversation avant de retenter un envoi non confirmé.
Un lot utilise les envois unitaires de l'API dans l'ordre de sélection ; seul le
premier porte le texte et la réponse. Persister la progression avant le fichier
suivant et ne conserver en récupération que les fichiers non encore acceptés.
Une erreur arrête le lot. Les anciens brouillons `attachment` restent lisibles
avec les nouveaux brouillons `attachments`.

Brouillons, sélection et réponses asynchrones sont associés au `chatID`.
Une réponse tardive ne déplace ni le défilement ni la sélection d'un autre chat.
Après succès, seule la conversation concernée retourne en bas ; un geste
manuel libère cette ancre.

`isLowPriority` vient de Beeper. Attendre le succès d'une modification, rejeter
les lectures antérieures puis accepter les modifications d'autres clients.
Ne pas réintroduire de classement local persistant ou de migration distante
des anciens choix d'archives. Les non-lus comptent les conversations, y compris
les marquages manuels, dans tout le catalogue et non dans les seules pages
chargées. Une erreur ou un catalogue incomplet donne un état indisponible,
jamais un zéro ou un total partiel présenté comme exact.

Les réactions sont ordonnées par message et préservent celles des autres
participants. Comparer sans VS15/VS16, puis envoyer la variante exacte admise
par la plateforme ; conserver tons de peau et jointures ZWJ. Identifier notre
participant par les données API, pas par son nom affiché.
Les reçus de lecture doivent être confirmés : la livraison seule ne suffit
pas. Dans Telegram privé, le dernier marqueur confirmé couvre les anciens
messages envoyés ; ne pas étendre cette inférence aux groupes, aux messages
plus récents ou aux envois en attente.

Pour les auteurs, membres et réactions, ne pas inventer une personne à partir
de la photo du groupe. Un total de participants ne se déduit d'une liste
partielle que lorsque l'API garantit sa complétude. Les identités et couleurs
des auteurs restent stables pendant navigation, pagination et transfert d'écran.
Les détails de protocole et de persistance appartiennent au
[backend](../../tools/quickshell/beeper/README.md).

### Pagination, modèles et défilement

La messagerie n'affiche que du texte brut et des cartes de liens ; aucun contenu
Beeper n'est interprété comme du HTML. Gemini vit dans l'encoche du bas (voir
[Encoche du bas et Gemini](#encoche-du-bas-et-gemini)) ; le backend Beeper ne
contacte jamais le modèle local.

`KeyedListModel` réconcilie les snapshots par identité. Remplacer tout le modèle
détruit les delegates, relance les décodeurs et casse les ancres de lecture.
Cela concerne aussi les pièces jointes et les réactions.
Retirer les lignes absentes avant de réordonner les survivantes ; déplacer les
blocs contigus en une opération native, en choisissant le côté le plus court.
Un archivage ou un reclassement ne doit pas provoquer un déplacement par ligne
du catalogue. `immutableRows` évite de sérialiser à nouveau les messages inchangés,
dont `BeeperData` remplace les snapshots modifiés ; les modèles de pièces jointes
et de réactions continuent de vérifier leur contenu.

La barre latérale conserve uniquement les identifiants dans son modèle natif ;
ses lignes visibles lisent les snapshots originaux de conversations. Pour un
filtrage ou un tri massif, `bulkThreshold` autorise la réaffectation des cellules
existantes en une passe, sans vider le modèle. Conserver l'ancre du viewport,
la sélection par identifiant et le brouillon ; le retour explicite en haut lors
du tri reste prioritaire. Ce mode ne doit pas être activé pour les historiques
ou médias, dont l'identité des delegates assure la continuité des lecteurs.

La liste anime nativement les déplacements et la disparition des conversations.
Pendant ce mouvement, fixer les hauteurs de layout finales et animer séparément
la hauteur visuelle, les avatars et le texte avec le même rythme. Le fond de
sélection suit la ligne entrante, sans ajouter un second déplacement. Animer
les hauteurs de layout simultanément changerait les destinations calculées par
ListView et ferait se chevaucher les lignes.
Une navigation supplémentaire pendant ce mouvement change immédiatement de
conversation et de sélection, puis redimensionne les lignes une fois leurs
positions stabilisées ; elle ne modifie pas les destinations en cours.

La sélection de conversation est un identifiant, pas le `currentIndex` natif
d'une ListView : une activité de fond peut réordonner le catalogue sans ramener
le viewport sur une sélection hors champ. Une navigation explicite révèle la
ligne après avoir arrêté le mouvement précédent ; un geste utilisateur
interrompt le suivi d'une ligne qui grandit. Aucun `forceLayout()` ou parcours
du catalogue à chaque image.

En mode non-lues d'abord, un marquage manuel comme lu confirmé passe à la
conversation non lue suivante, ou à la précédente si c'était la dernière de
cette section. Sans non-lue restante, revenir en haut de la liste. Conserver
le brouillon ; une réponse tardive ne remplace pas une navigation ultérieure.
Le reclassement d'une conversation devenue lue ne doit jamais entraîner le
viewport vers la section des conversations lues, même si l'événement arrive
avant la réponse au marquage.

La sélection et son brouillon changent immédiatement, mais le chargement de
l'historique attend une courte pause de navigation. Cela évite de construire
les conversations traversées pendant une répétition de touche. Une cible
explicite, telle qu'une notification, contourne ce délai. Chaque requête porte
sa génération pour rejeter les réponses périmées.

Les curseurs API restent opaques : ne pas en fabriquer depuis un identifiant
ou `sortKey`. Une seule pagination à la fois ; un curseur inchangé termine les
pages et une erreur suspend les tentatives jusqu'à une reprise explicite.
Précharger pendant le défilement avec un throttle, sans attendre sa fin.
La recherche dispose de sa propre génération et pagination ; changer de chat,
de requête, fermer ou naviguer manuellement interrompt la localisation d'un
ancien résultat, sans limite arbitraire de pages.

`BeeperHistory` conserve les hauteurs exactes des messages dans un Flickable :
l'estimation des delegates variables d'une ListView faisait varier le curseur
de défilement pendant un simple scroll. L'Instantiator asynchrone répartit les
créations entre images ; révéler les nouvelles bulles et activer leurs médias
après restauration du viewport. Les panneaux invisibles ne reconstruisent pas
d'historique ; un panneau en cours de fermeture conserve son contenu.

Le modèle indique les lignes modifiées et la première position affectée.
Mesurer seulement ces bulles, puis repositionner leurs suivantes sans refaire
leur texte. Une mise à jour identique ne relance pas le layout. Le zoom applique
la nouvelle taille au viewport en premier, puis aux autres bulles par petits
lots cadencés par les images. Préserver l'ancre courante ou le bas du chat à
chaque lot, et décaler aussi la destination d'un scroll en cours. Une nouvelle
taille ou un changement d'historique remplace les travaux encore en attente.

Les positions de layout restent présentes, mais seuls les avatars, médias et
citations proches du viewport chargent leurs ressources. Conserver les dimensions
décodées après déchargement : sinon une pièce jointe change de hauteur à chaque
retour à l'écran. Une recherche binaire limite les mises à jour de visibilité
aux lignes concernées. Seuls les nouveaux messages arrivant en bas d'une
conversation déjà ouverte jouent une entrée, jamais les anciennes pages ou
un rafraîchissement.

`AcceleratedScroll` conserve le nom historique, sans multiplicateur de cadence.
La molette accumule une distance avec durée bornée ; le pavé tactile garde ses
deltas natifs. Sous Wayland, une molette peut fournir simultanément un angle
et des pixels, avec même un périphérique Qt typé `TouchPad` : reconnaître le
geste natif par ses phases, pas par les pixels ou ce type. Les événements vides ou
horizontaux ne doivent pas couper un mouvement vertical en cours.
Ne pas ajouter de `Behavior on contentY` en concurrence avec
Flickable, ni restaurer une ancre au milieu d'un geste.
Voir l'[avertissement Qt sur les hauteurs variables](https://doc.qt.io/qt-6/qml-qtquick-controls-scrollbar.html#varying-delegate-sizes).

### Texte, focus et saisie

Le texte des messages reste brut. Recherche et sélection peignent une couche
échappée avec la même police et le même interligne ; le texte original détermine
seul la géométrie. Ne pas basculer un même Text entre formats brut et riche :
l'ordre des bindings pourrait interpréter brièvement du contenu utilisateur
comme du HTML. Préserver les indices UTF-16 en ignorant casse et accents.
Les liens ouvrables sont limités à HTTP(S) et mailto.

La sélection de texte ne vole pas le focus aux raccourcis de navigation.
Les touches de navigation restent du texte dans les champs ; respecter les
compositions, AltGr et touches mortes. `Ctrl+H/L` passe entre les panneaux en
conservant brouillon, réponse et pièce jointe. Le sélecteur Yazi/Ghostty ouvert
par `Ctrl+F` garde la conversation d'origine, même si la sélection change ;
annulation ou fermeture restaure la saisie sans envoyer. La classe de fenêtre
`dev.me.file` conserve les règles flottantes de Yazi. Pendant son ouverture,
le chat se replie avec son animation habituelle avant de lancer Yazi. Attendre
la fin réelle de cette transition, pas un délai fixe. Il libère alors son grab
et son masque d'entrée ; la barre garde
sa couche normale. À la fermeture de Yazi, le même panneau et le brouillon sont
réaffichés. Ne pas forcer la réouverture si l'utilisateur a fermé le chat ou
choisi un autre panneau entre-temps.

L'ordre des annulations compte : mode Vim, sélection de texte, lecture audio,
modale et aperçus de réponse/pièce jointe ont leurs traitements contextuels
avant la fermeture du chat. L'aide `?` et les handlers sont la référence des
touches exactes ; ne pas maintenir une deuxième liste ici.

En mode normal Vim, le champ doit réellement être en lecture seule, y compris
pour les entrées IME, collages et dépôts. Les commandes utilisent le caractère
produit, pas seulement le code de touche ; une touche morte seule ne doit pas
perdre la commande en attente. Une commande ou session d'insertion forme une
seule étape d'annulation, car l'undo natif Qt peut scinder un remplacement.
La prise de focus interne démarre la saisie ; un simple retour dans la fenêtre
ne doit pas réinitialiser arbitrairement son mode.

La saisie d'emojis restaure le curseur et la sélection, sans envoyer. Le catalogue
et sa licence sont inclus dans `BeeperEmojiData.js` ; `generate-emojis.mjs`
produit son patch de régénération avec les clés de recherche déjà normalisées.
La grille réutilise un nombre borné de cellules pour la portion visible du
catalogue ; une recherche ou un scroll change leur contenu sans recréer le
catalogue. Une seule infobulle est partagée. Une recherche annule le mouvement
de molette précédent et replace la sélection au premier résultat.
Un vocal reste un brouillon après arrêt.
Annuler sa préparation à la fermeture ou au changement de chat : un retour
tardif ne doit pas ouvrir le micro. Une connexion perdue n'empêche jamais
d'arrêter un enregistrement déjà lancé.

### Médias et rendu

L'audio possède un lecteur partagé indépendant des delegates, du moniteur et
du chat sélectionné. Scroll, rafraîchissement, changement de conversation ou
fermeture du panneau ne l'interrompent pas. Les contrôles recréés se rattachent
à la même position ; une pause explicite permet de passer à un autre vocal.
Les formes d'onde réelles viennent du backend ; seule la démo peut en inventer.
La molette au-dessus du lecteur continue de faire défiler les messages.

Le plein écran multimédia utilise une surface séparée sans redimensionner la
barre. Une vidéo démarre à l'ouverture, met les lecteurs inline en pause et
s'arrête à la fermeture, même si son téléchargement finit plus tard.
Une vidéo en pause reste en pause après un seek. Les durées API sont en
secondes, celles de Qt Multimedia en millisecondes.

Sur cette machine NVIDIA/Wayland, le chemin VAAPI d'export des textures peut
bloquer le shell. Le runtime choisit donc le décodage logiciel FFmpeg
(`QT_FFMPEG_DECODING_HW_DEVICE_TYPES=,`), tout en gardant le rendu Qt Quick et
Liquid Glass sur GPU. Vérifier des pixels réellement décodés et l'arrêt des
lecteurs avec le harnais `--video` ; `PlayingState` seul ne prouve rien.

Les photos attendent d'être prêtes avant le trajet depuis leur vignette.
Animer transform/opacité, sans redimensionner l'image décodée. Si la vignette
est masquée, rognée ou réaffectée, utiliser un fondu plutôt qu'un trajet vers
une autre image. La règle Hyprland `no_anim` de la surface photo évite un second
fondu de couche ; la visionneuse reste transparente autour du média et conserve
l'assombrissement déjà présent derrière le chat, sans flou supplémentaire.

Garder chat et photo dans le même périmètre de focus. À la fermeture, retirer
l'ancien grab avant de masquer la fenêtre puis créer celui du chat au tour
suivant : réactiver le grab existant laisse un événement `cleared` tardif
annuler le clavier. Tester avec le pointeur hors du chat et une autre fenêtre
ouverte. Un clic extérieur libère le focus sans fermer le chat ; ne pas lier
le grab à la seule visibilité ni reprendre le clavier à l'autre application.

Les bulles utilisent un chemin rempli unique pour éviter un joint transparent
entre pointe et corps. Ce chemin (`ui/MessageBubbleShape.qml`) et la recherche
sans casse ni accents avec surlignage (`ui/TextSearch.js`) sont partagés avec le
chat de l'encoche du bas : les modifier change les deux chats. Les médias ne peignent pas une seconde carte dessous.
Conserver texte, avatars et résolution de décodage stables pendant les
animations de sélection ; les transforms évitent les recalculs coûteux de
texte à chaque image. `ClippingRectangle` réalise le masque circulaire :
un rectangle arrondi ordinaire ne découpe pas ses enfants.

## Notifications et coexistence des panneaux

Quickshell possède un seul serveur de notifications et une seule carte,
présentée sur l'écran ciblé à réception. Une nouvelle carte remplace l'ancienne ;
pas d'historique, de file ni de rejeu. Garder l'objet retenu pendant le fade de
fermeture pour que son image reste disponible. Une carte de messagerie porte
sur la photo le badge réseau du chat (`BeeperNetworkBadge`), sans infobulle.

Les notifications recouvrent temporairement les autres modes, dont les états
et opérations continuent. Le guard protège leurs champs sans désactiver puis
réactiver les vues, ce qui perdrait leurs sélections. Une notification seule
ne réclame pas de clavier exclusif. À sa fin, restaurer le mode encore actif,
pas un OSD déjà expiré.

Volume, luminosité, dictée et notifications ordinaires coexistent avec le chat
dans la barre. La dictée garde son widget commun pendant l'enregistrement et
la transcription, sans bandeau dans le chat ni changement de focus ou de brouillon.
Les autres panneaux centraux le remplacent ; ouvrir le chat les
ferme. Les arrivées MPRIS passives n'ouvrent pas un panneau : les applications
publient aussi leurs vocaux et vidéos comme lecteurs.

Quand le chat est ouvert, supprimer les bannières de messagerie sur tous les
écrans, même sans focus, tout en conservant les sons autorisés. Ouvrir le chat
retire une carte de messagerie déjà affichée sans interrompre son son. Ne pas
mettre ces arrivées en attente pour la fermeture. Supprimer les doublons natifs
Beeper tant que notre client est connecté.
Les conversations Low Priority ne notifient que pour mentions structurées ou
réponses admissibles, avec respect du mute/snooze.

Ne pas déranger expire toutes les arrivées, même critiques, et arrête seulement
les lecteurs de notification appartenant au shell. Musique, appels et micro
ne changent pas. Son état survit au rechargement QML, pas au redémarrage du
processus. Le feedback de la cloche est temporaire : un mode muet persistant
ne maintient pas le survol.

Chaque arrivée autorisée possède son lecteur de son, sans délai minimal ni file.
Respecter `suppress-sound` ; une mise à jour du même ID ne rejoue pas le son.
Suivre et libérer les lecteurs, y compris après un échec, permet de couper
ceux déjà actifs lors du passage en Ne pas déranger.

Le raccourci Échap du compositeur n'est consommé que si une carte est présente.
Son bail expire après un crash du shell. Dans le sous-mode Voxtype, fermer une
notification ne doit pas annuler la dictée ni quitter ce sous-mode.
Le clic droit de la cloche bascule uniquement le clavier intégré. Hyprland
enregistre l’identifiant du démarrage lors de la désactivation et le vérifie à
chaque chargement de sa configuration. Le clavier reste désactivé après un
rebuild ou une reconnexion. Un autre clic droit ou un redémarrage du PC le réactive.

## Intégrations système

### Workspaces

Chaque barre présente les workspaces affectés à son moniteur par les
règles Hyprland, avec sa sélection locale et l'occupation de ces workspaces.
Les boutons inactifs sont circulaires ; le bouton actif est une capsule dont
la largeur dépasse sa hauteur de `barSize(32)`, pour garder de l'espace autour
du Pac-Man. La hauteur commune est `barSize(28)`, proche du
diamètre extérieur des cadrans latéraux, sans agrandir les glyphes. La largeur
du groupe suit ces dimensions, sans modifier celle des panneaux centraux.
La marge du rose et des survols est `barOutlineInset()` comme celle des cercles
voisins. Une pastille inactive a toujours une largeur égale à sa hauteur.
La rangée des dix workspaces garde sa largeur naturelle ; le plafond de 340 px
des panneaux détaillés ne doit pas lui imposer des espacements négatifs.
La capsule spéciale épouse son texte avec une marge de `barSize(6)` de chaque
côté, sans changer sa typographie ni ajouter d'espace après le dernier bouton.
`workspace-policy.lua` adapte les règles aux sorties actives : le portable seul
utilise 1–10 ; avec une sortie externe et l'écran intégré, l'externe utilise
1–5 et l'intégré 6–10. Un écran externe seul conserve 1–5.
DP-2 est préféré s'il existe, sinon une autre sortie
externe est acceptée ; les noms eDP/LVDS/DSI identifient l'écran intégré.
Les événements de moniteur sont regroupés avant l'application des règles,
sans changer les modes vidéo ni lancer de processus de polling.

Au débranchement de l'externe, les dix bureaux rejoignent le portable sans
changer l'appartenance des fenêtres ni toucher aux workspaces spéciaux.
À la reconnexion, les bureaux 1–5 passent sur l'externe et l'intégré retrouve
6–10. Si seul l'écran externe reste actif, les fenêtres de 6–10 rejoignent
1–5 par paire, comme auparavant. Les raccourcis 6–0 et leurs variantes Shift
sont disponibles sur le portable seul et avec les deux écrans ; ils restent
inactifs sur un écran externe seul. La navigation précédente/suivante et
les boutons suivent la même répartition ; une relecture de configuration
inchangée ne déplace pas les fenêtres ni le focus.

Quickshell 0.3.1 peut traiter `workspacev2` sur l'ancien écran si l'événement
précède `focusedmon` : utiliser l'instantané `lastIpcObject.activeWorkspace.id`
rafraîchi par `WorkspaceMonitorSync`, pas le focus global ni directement
`monitor.activeWorkspace`. Regrouper les événements avec l'API native,
sans polling `hyprctl`. Un écran absent ne reprend pas le workspace d'un autre.

La référence de moniteur vient de Bar ; la rechercher dans chaque sélecteur
avait créé une boucle de binding. Largeur et rendu suivent le même identifiant
local, y compris pour les special workspaces. Les tests IPC utilisent des
sockets privés, sans déplacer les workspaces réels.

L'indication de bordure de la fenêtre Hyprland doit être restaurée au démarrage,
à la fermeture du dernier overlay et à la destruction de `ShellIntegration`,
afin qu'un redémarrage ne laisse pas la bordure inactive.

### Réseau, audio et luminosité

Wi-Fi et Bluetooth utilisent les modèles natifs Quickshell. Garder le scanner
Wi-Fi actif tant que le sélecteur est ouvert : le couper masque les réseaux
inconnus. La fin du spinner ne termine pas le scanner. Une roue de navigation
ne s'anime qu'après une action utilisateur, pas à chaque résultat de scan.

Le speed test est explicite ; fermeture et timeout arrêtent son groupe de
processus. Les générations rejettent toute sortie tardive. Transmettre un
secret Wi-Fi directement à l'API native, jamais dans des arguments shell.

Les coches audio suivent les périphériques effectifs, même lorsqu'une
préférence vient d'être écrite. PipeWire possède volume et mute ; WirePlumber
libère la préférence de la direction concernée lors d'un hotplug ou changement
de route. Désactiver la restauration des anciens défauts ne suffit pas à
libérer une préférence actuelle. Volume, mute et nouveaux flux ne constituent
pas un hotplug.

MPRIS préfère `playerctld`, qui suit le dernier lecteur actif. La pause/reprise
pendant la dictée appartient à Voxtype ; le contrôleur QML ne doit pas ajouter
une deuxième politique concurrente.

Chaque écran affiche sa propre luminosité. Une valeur externe inconnue ne
reprend jamais celle de la dalle interne. Les lectures initiales/topologiques
ne font ni écriture ni OSD. Les commandes DDC sont regroupées en préservant les
inversions et la saturation à chaque pas ; invalider les réponses et le bus
mémorisé quand les moniteurs changent. Les mesures internes ne remplacent pas
une consigne en attente. Voir le [helper luminosité](../../tools/quickshell/brightness/README.md).

### Batterie et télémétrie

Le branchement prime sur l'alerte de niveau : icône et pourcentage sont verts
branchés, rouges débranchés sous 20 % (40 % pour le téléphone), sinon dans l'accent normal. Chaque
appareil est indépendant, sans éclair ajouté. Un pourcentage inconnu n'est
pas une batterie vide.

`!UPower.onBattery` couvre une batterie pleine ou à charge limitée ; une
décharge explicite doit néanmoins retirer le vert si l'état global est en
retard. Le clavier Agar ne fournit pas son branchement par Bluetooth : son
identité USB précise et une télémétrie fraîche servent d'indice. Cela fonctionne
via un hub, mais pas sur un chargeur mural sans liaison USB au PC. Un niveau de
100 % ne prouve jamais un branchement.

Les Pixel Buds connectés rejoignent le bloc des batteries. Le cadran utilise
uniquement le pourcentage du périphérique fourni par BlueZ, sans le présenter
comme une mesure séparée de l'écouteur gauche, droit ou du boîtier. Un premier
rapport encore absent reste inconnu ; une déconnexion retire le cadran. Le
vert exige un état de charge explicite d'UPower, pas un niveau à 100 %.

Le téléphone utilise directement la batterie BlueZ, sans interpoler les paliers
de 20 % du Pixel. Son branchement à ce PC est reconnu par l'adresse Bluetooth
associée au constructeur et au numéro de série USB, indépendamment du port/hub
et de l'identifiant produit variable selon le mode USB. La télémétrie système
existante fournit cette présence : aucun collecteur supplémentaire. Une donnée
périmée reste inconnue. Le vert signifie « branché à ce PC », pas « charge en
cours », et ne détecte pas un chargeur mural. Branché en USB sans Bluetooth,
le cadran reste visible en vert avec un pourcentage inconnu ; sans les deux,
il disparaît. Le téléphone n'a pas d'action au clic.

Les collecteurs système/GPU sont partagés ; les tops de processus sont abonnés
seulement quand le panneau est réellement visible. Les générations évitent
de présenter un ancien top après réouverture. Un collecteur expiré, une carte
en veille et une vraie mesure à zéro sont trois états distincts.
Ne pas initialiser NVML avant d'avoir vérifié la veille PCI, car cela réveillerait
la NVIDIA. Les limites et unités appartiennent aux README
[système](../../tools/quickshell/system-stats/README.md) et
[GPU](../../tools/quickshell/gpu-monitor/README.md).

### Lanceurs

Le catalogue applications utilise `DesktopEntries`, sans scruter périodiquement
les fichiers desktop. Une activation d'instance existante doit aussi fonctionner
depuis un autre workspace normal ou spécial. Une recherche ne réserve pas
les lettres ordinaires aux commandes de navigation.

## Stockage

Cmd+R et le clic sur la capsule stockage ouvrent le même mode `storage` sur
l'écran concerné. Il reprend la largeur maximale, le morphing et la politique
clavier de la capsule centrale ; ne pas ajouter une fenêtre ni une animation
d'entrée autonome. Accent principal `Theme.sideDisk`, couleurs de parts issues
de la palette existante, six libellés et tailles lisibles sans dépendre des couleurs.

L'espace occupé/libre réel reste séparé du camembert des tailles mesurées.
Sur Btrfs, les blocs de fichiers partagés peuvent apparaître plusieurs fois :
le graphique indique « Répartition estimée » et utilise la somme des catégories,
jamais un redimensionnement silencieux pour correspondre au total du disque.
Une valeur absente affiche `—`, un zéro mesuré reste `0 Gio`, et une mesure
partielle indique une borne inférieure. Les six lignes restent présentes, même
quand VM vaut zéro. Applications et caches conservent deux sous-totaux.
Docker détaille images/couches (y compris les couches inscriptibles), volumes,
cache de build, conteneurs/journaux et autres données, sans sommer les tailles
logiques de Docker avec les blocs du disque. Les cinq plus gros éléments de
la catégorie personnelle sont les fichiers/dossiers de premier niveau de `~`,
ainsi que les sources NixOS et chezmoi : un parent et ses enfants ne figurent
pas séparément. Les chemins d'autres utilisateurs et les données cachées des
applications ne sont pas publiés. Le classement et les sous-totaux reprennent
la même mesure, sans scan supplémentaire.

Le contrôleur partagé prépare le rapport dès le démarrage du shell, même si
le panneau reste fermé, et conserve les mesures 30 minutes. Un rapport récent
évite de relancer l'analyse lors d'un redémarrage du shell ; le cache dans
`/run` disparaît au redémarrage du PC. R/le bouton actualise,
Q/Échap ferme. Aucun nettoyage n'est disponible. Le service système ne lit que
des métadonnées et publie un rapport atomique privé (0600, puis ACL de lecture
pour l'utilisateur du shell) ; aucun scan récurrent par écran
ni travail lourd dans le collecteur CPU/RAM. Une erreur conserve la dernière
mesure et sa date. Les fixtures QML désactivent les vrais services.

Le service fixe laisse le shell non privilégié : la règle Polkit n'autorise
que la session locale active de l'utilisateur prévu à demander son démarrage.
Fermer le panneau laisse finir l'analyse. Rapport, cache et contrat de mesures :
[collecteur stockage](../../tools/quickshell/system-stats/README.md#on-demand-storage-breakdown).

## Updates et authentification

Le build et l'installation sont deux décisions distinctes. Un résumé de
processus actualise l'affichage, mais ne confirme jamais l'installation.
Seul `installUpdate()`, déclenché explicitement, transmet `install\n`.
Ne pas injecter Enter dans la session réelle pour vérifier une présentation.

L'installation réutilise le résultat construit et prépare la génération de
démarrage avec `boot`, sans redémarrer les services de la session courante.
L'état de redémarrage requis persiste jusqu'à ce que `/run/current-system`
corresponde à la génération attendue. Le checker et les opérations partagent
un verrou ; build, installation et nettoyage ne se chevauchent pas.
Les empreintes du flake conditionnent la réutilisation d'un lock candidat.
Le [README des helpers](../../tools/quickshell/update/README.md) possède les
détails de cache, rollback et activation privilégiée.

Une fin sans état terminal est un échec, même avec code zéro. Les générations
isolent les sorties des tentatives précédentes. Les logs volumineux du
nettoyage restent dans `quickshell/top-bar/clean.log`, pas dans un flux de
lignes QML ; l'espace récupéré vient d'une mesure avant/après.

Le formulaire Polkit ne stocke jamais une réponse dans les arguments,
l'environnement, les fichiers ou les logs. L'effacer avant soumission et à
chaque changement de défi/demande. Échap masque et nettoie le formulaire sans
confirmer l'opération ni annuler implicitement la demande native.
Les tests utilisent des transports fictifs et aucun agent système réel.

## Calendrier et météo

Le calendrier manipule des dates civiles locales : ne pas les convertir
implicitement en UTC. Sa hauteur découle des semaines et des données, pas
d'une passe de layout à la largeur animée. Un code inconnu, des températures
incomplètes ou un jour hors couverture ne doivent pas inventer de météo.
Les données passées sont des modèles archivés, pas des observations mesurées.

La ville manuelle est temporaire. Une nouvelle ouverture redétecte la
localisation IP ; restauration après notification/Polkit ou déplacement du
panneau conserve la consultation. Séparer les caches automatique et manuel,
vider l'ancienne ville à la sélection et rejeter les réponses périmées.
Minuit suit le nouveau jour seulement tant que l'utilisateur n'a pas choisi
une autre date.

Un seul `WeatherData` sert tous les écrans ; pas de requête par case ou moniteur.
Un cache périmé devient indisponible même sans nouvelle réponse. La localisation
IP est une estimation, notamment avec VPN ou selon IPv4/IPv6, jamais une
position physique certifiée. Fournisseurs, couverture et protocole de cache :
[helper météo](../../tools/quickshell/weather/README.md).

## Limites d'utilisation

Les CLI officielles déjà authentifiées lisent les quotas et possèdent le
renouvellement de leur authentification. Exception pour les resets Claude :
`get_usage` ne transmet pas l'option `cedar_ember`. Après sa réponse, le helper
`tools/quickshell/usage/claude-usage.mjs` lit le jeton d'accès OAuth local et
effectue uniquement un GET sur l'URL fixe HTTPS
`/api/oauth/usage?cedar_ember=1&skip_spend=1`, avec la version de la CLI dans le
User-Agent. Il refuse les redirections, borne la lecture à cinq secondes et
ne renouvelle ni ne modifie les credentials. Aucun jeton ne passe dans les
arguments, les logs ou les données QML. Un échec conserve les quotas et laisse
le nombre de resets inconnu ; il ne déclenche pas de nouvelle tentative immédiate.
Une réponse valide est conservée cinq minutes dans un cache privé (0600), lié
à une empreinte du jeton, sans y écrire de credentials. Les redémarrages de la
barre réutilisent ce cache. Une réponse 429 impose une pause selon `Retry-After`
(quinze minutes par défaut, bornée entre une minute et une heure). Les données
expirées ne servent pas de solde actuel. Les erreurs de cache n'empêchent pas
une lecture réseau réussie d'être affichée.
Les protocoles restent expérimentaux et chaque champ doit être validé.
Une absence de valeur n'est pas zéro ; conserver une dernière lecture avec
son erreur plutôt que présenter un résultat frais inventé.

Claude reçoit des requêtes de contrôle sans prompt, sans sauvegarder de session,
et sans lancer de hooks ou de serveurs MCP. Ne pas ajouter `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` :
cela ferait relire le cache local plutôt que l'usage courant.
Codex utilise `account/rateLimits/read` via app-server ; seuls ses quotas
principaux sont affichés, pas les réserves expérimentales.
Gemini passe par Antigravity CLI : `agy -p /usage --output-format stream-json`
est une commande slash en lecture seule, sans tour de modèle ni conversation
sauvegardée, et sans écriture sur stdin. Seul l'enregistrement `command_result`
est lu ; les fenêtres sont identifiées par leur `id` (`gemini-5h`,
`gemini-weekly`), jamais par leur libellé. Le groupe « Claude and GPT models »
d'Antigravity n'est pas affiché, et une date de reset à l'époque Unix est un
marqueur d'absence, pas une date. Une sortie sans enregistrement (code 2 avec une
clé API) est une erreur, pas un quota plein.
Les crédits de réinitialisation ne sont jamais consommés ; pour Claude,
un statut de grants absent reste inconnu et renvoie à la page d'usage.
Le compteur de resets est conservé séparément dans `snapshot.resetCredits` :
un entier positif ou nul, et `null` si la source ne le fournit pas. Les grants
Claude expirés ou pas encore actifs sont exclus. Un badge lavande (`usageAccent`, couleur des logos) en bas à droite de Codex et du cadran Claude
affiche les nombres strictement positifs, sans masquer le début de l'anneau (12h–3h). Gemini n'a pas de solde de resets :
son snapshot n'a pas de `resetCredits`, ni badge ni ligne dans le libellé. Une lecture Claude en échec affiche
`?` et une infobulle explicite ; un zéro confirmé n'affiche rien. Ces badges opaques
restent dans les bornes de rendu du bloc, sans région de verre superposée,
et n'ajoutent aucune largeur ni décalage au compte à rebours.
Ils sont informatifs et ne déclenchent aucune réinitialisation.

Les quotas sont trois cadrans permanents : un quota principal Codex (la semaine
si elle existe), puis un cadran à double anneau pour Claude (tous modèles) et
un pour Gemini. Les fenêtres sont identifiées par les données du protocole et
non leur libellé traduit. Sur un double anneau, l'anneau extérieur est la
fenêtre de cinq heures (lavande, `usageAccent`) et l'anneau intérieur, plus
fin, la semaine (Pink, `usageWeekAccent`, utilisé par aucun autre widget de la barre) ; le logo passe à 13 unités pour
dégager l'anneau intérieur. Un anneau épuisé passe en rouge.
Les cadrans montrent le pourcentage restant. Une seule rangée présente
GPT/Codex, Claude puis Gemini, avec à droite de chaque logo
les comptes à rebours du reset automatique : jours arrondis au plus proche dès
24 heures, heures et minutes uniquement en dessous de 24 heures (`4h05`).
Tous les comptes à rebours utilisent la même taille de police (13 unités à l’échelle de la barre).
GPT affiche une ligne. Les doubles anneaux empilent deux lignes, cinq heures en haut et semaine en bas, chacune dans la couleur de son
anneau. Pas de réduction automatique. L'horloge partagée le recalcule chaque
minute. Sans date future de reset, la ligne concernée disparaît et l'autre reste centrée. Le compte à rebours
apparaît automatiquement dès que le fournisseur donne une échéance future. Chaque
cellule ajuste sa largeur au texte visible ; sans compte à rebours, elle ne réserve
que la largeur du cadran. Le fond du widget suit ces dimensions. Deux lignes
empilées dans la dernière cellule atteignent l'extrémité arrondie : cette cellule
garde alors une marge droite de 7 unités au lieu de 2, pour rester aussi loin de
la courbe que le premier cadran l'est de l'autre extrémité.
Le survol affiche uniquement le pourcentage restant, ou les deux pour un double
anneau (`5 h : 66%` puis `Semaine : 94%`). La date exacte du prochain
reset et les erreurs de lecture restent dans le libellé d'accessibilité. Une fenêtre
expirée reste inconnue jusqu'à confirmation du serveur. Aucun panneau central
`usage` n'est instancié. Ces jauges sont
consultables au survol uniquement : aucune action au clic et curseur normal.

Les pourcentages sont arrondis à l'inférieur : 100 % doit signifier réellement
atteint. Un contrôleur partagé lit au démarrage puis toutes les cinq minutes,
indépendamment du nombre d'écrans. Pendant les cinq premières minutes, une
source encore sans première réponse valide est retentée toutes les trente
secondes, sans relire la source déjà disponible. Une lecture en cours n'est
jamais doublée ; si elle dépasse cet intervalle, la relance attend sa sortie.
Le délai d'une minute entre rafraîchissements ordinaires ne bloque pas ces
tentatives initiales. Masquer ou réactiver le contrôleur ne prolonge pas cette
fenêtre de démarrage. Les processus vivent uniquement le temps
d'une lecture, avec timeout et arrêt forcé si nécessaire.
`desktop.nix` épingle les mêmes versions de CLI que le profil utilisateur.
Tant que Gemini n'est pas utilisé, Antigravity renvoie un reset glissant
(maintenant plus la fenêtre) : les comptes à rebours restent à `5h00` et `7 j`.
Les fixtures simulent les trois protocoles sans contacter les fournisseurs.

## Clavier et saisie

L'overlay HHKB est tenu par des événements Hyprland ordonnés et n'acquiert ni
focus clavier ni entrée souris. Les relâchements de touche/modificateur, reloads
et changements de sous-mode doivent le fermer. Tab doit être consommé pendant
l'overlay sans déclencher la dictée ; en dehors, il conserve son rôle normal.
Les labels suivent bindings et XKB, sans supposer les combinaisons Fn du firmware.

Lafayette utilise une touche morte à verrouillage ponctuel, distincte de
Compose sur Caps Lock et d'AltGr. Tester l'appui puis le relâchement réel, pas
seulement un symbole isolé. Le keymap est compilé depuis les sources épinglées
dans `home_manager/hyprland/lafayette.nix`, sans modifier firmware, XKB système
ou table Compose globale.
Pour revenir à l'ancien agencement, retirer `kb_file`, remettre
`kb_layout = "fr"`, `kb_variant = "us"`, conserver `compose:caps` et aligner
le diagramme. Les commandes de validation sont dans le README.

## Validation ciblée

Utiliser les commandes et environnements du [README](../README.md#build-preview-and-test).
Pour une animation, contrôler ouverture, interruption, arrivée et fermeture ;
une capture finale ne valide ni le trajet ni le relais de surface.
Vérifier aussi le deuxième écran, la stabilité de la réserve Hyprland et le
retour du focus/de la bordure.

Les suites Wayland couvrent le vrai rendu et les cycles multimédia, les fixtures
offscreen les états et interactions. Les tests de contrôleurs ne doivent ni
envoyer de messages, ni modifier les réseaux, ni installer/nettoyer le système.
Les détails déjà couverts par le code et ses assertions ne nécessitent pas
une nouvelle copie documentaire ; ajouter ici le motif d'un choix ou le piège
que cette vérification protège.

## Agenda Google dans le calendrier

`AgendaData` lance `quickshell-agenda` à l'ouverture du calendrier (au plus une
fois par minute) et toutes les dix minutes. Dans la grille, un jour qui a des
événements ou des tâches montre jusqu'à trois points de couleur sous la météo ;
seules les semaines concernées gagnent cette bande de 9 px. Les couleurs Google
sont ramenées à l'accent Catppuccin Macchiato de teinte la plus proche, les gris
à Subtext 0 ; les tâches utilisent le bleu. Sur une cellule pleine (aujourd'hui,
sélection), les points passent en Crust comme le reste du contenu.

Le détail d'un jour liste l'agenda au-dessus de la météo horaire, cinq lignes et
demie au plus avec défilement à la souris. Ordre : journées entières, événements
par heure (un événement commencé la veille d'abord), puis tâches. Aujourd'hui
ajoute les tâches en retard (en rouge) et celles sans date. Lecture seule : aucun
clic ne modifie Google. Un agenda non connecté se signale dans ce détail et en
pied de calendrier, sans masquer la météo.
