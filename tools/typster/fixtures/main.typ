// Document d'essai de typster : du texte, des maths, une figure, un tableau
// et un chapitre inclus. Seules les polices fournies avec Typst servent, pour
// que le rendu soit le même partout.

#set document(title: "Carnet d'essai", author: "typster")
#set page(paper: "a4", margin: 2.2cm, numbering: "1")
#set text(font: "Libertinus Serif", size: 11pt, lang: "fr")
#set par(justify: true)
#set heading(numbering: "1.1")
#set math.equation(numbering: "(1)")
#show link: underline

#align(center)[
  #text(size: 20pt, weight: "bold")[Carnet d'essai]

  Un document pour éprouver l'aperçu en direct.
]

#outline()

= Introduction

Ce carnet sert à vérifier que l'aperçu suit la saisie sans attendre. Chaque
paragraphe est assez long pour se couper en plusieurs lignes, et les mots
longs, comme anticonstitutionnellement, se coupent en fin de ligne quand la
justification l'exige.

Le texte vient de plusieurs fichiers : celui-ci, et le chapitre inclus plus
bas. Un clic sur un mot avec la touche Ctrl ouvre l'éditeur à l'endroit exact
où il est écrit#footnote[Même dans une note de bas de page.].

== Une formule

L'énergie d'une particule au repos vaut $E = m c^2$, et l'aire d'un disque de
rayon $r$ vaut $pi r^2$. Une équation numérotée :

$ integral_0^infinity e^(-x^2) dif x = sqrt(pi) / 2 $ <gauss>

L'équation @gauss se démontre en passant en coordonnées polaires.

== Une liste

- Les pages qui ne changent pas gardent leur image.
- Seules les pages modifiées sont redessinées, en parallèle.
- Une erreur de syntaxe laisse le dernier rendu correct à l'écran.

+ Premier point numéroté.
+ Deuxième point, un peu plus long, pour voir comment la ligne se replie
  quand elle dépasse la largeur de la colonne.

= Figures et tableaux

#figure(
  rect(width: 70%, height: 4cm, fill: gradient.linear(rgb("#8839ef"), rgb("#04a5e5")), radius: 6pt)[
    #align(center + horizon, text(fill: white, size: 14pt)[Un dégradé])
  ],
  caption: [Un rectangle qui tient lieu d'image.],
) <degrade>

La @degrade montre un dégradé. Le tableau ci-dessous résume les temps visés.

#figure(
  table(
    columns: 3,
    align: (left, right, right),
    table.header[*Étape*][*Visé*][*Mesuré*],
    [Compilation], [< 50 ms], [à voir],
    [Rendu d'une page], [< 30 ms], [à voir],
    [Saisie à l'écran], [< 100 ms], [à voir],
  ),
  caption: [Les temps visés.],
)

Pour en savoir plus, voir #link("https://typst.app/docs")[la documentation de Typst].

#include "chapitres/suite.typ"
