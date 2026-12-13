= Un chapitre inclus

Ce chapitre vient d'un autre fichier. Les notes posées sur ce texte restent
attachées au bon fichier, et la touche « montre-moi ici » de Zed fonctionne
aussi depuis ce fichier.

== Du texte pour remplir

#for i in range(1, 15) [
  Paragraphe numéro #i. Le renard brun rapide saute par-dessus le chien
  paresseux, puis repart vers la forêt où il retrouve ses semblables. Les
  arbres sont hauts, la lumière passe entre les feuilles, et le sol est
  couvert de mousse.

]

== Du code

```rust
fn main() {
    println!("Bonjour depuis typster");
}
```

Le dernier paragraphe du document. Il doit rester sur la page même quand un
autre paragraphe s'ajoute au-dessus, ou passer à la page suivante sans que
l'aperçu ne saute.
