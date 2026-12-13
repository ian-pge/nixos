//! Every key of the window, shown over the pages with ctrl-/ until ctrl-/
//! or Escape.

use gpui::{AnyElement, FontWeight, div, prelude::*, px};

use super::Viewer;
use crate::theme;

/// Keys under a title: each with what it does.
type Group = (&'static str, &'static [(&'static str, &'static str)]);

/// The keys by what they are for, in two columns.
const COLUMNS: [&[Group]; 2] = [
    &[
        (
            "Se déplacer",
            &[
                ("j k h l, flèches", "défiler"),
                ("ctrl-d ctrl-u, espace", "un écran plus bas, plus haut"),
                ("d u", "page suivante, précédente"),
                ("g g, G", "début, fin du document"),
                ("+ -, ctrl molette", "zoom"),
                ("=", "ajuster à la largeur"),
                ("/ puis n N", "chercher, résultat suivant, précédent"),
            ],
        ),
        (
            "Curseur de ligne",
            &[
                ("ctrl-j ctrl-k", "ligne suivante, précédente"),
                ("} {", "paragraphe suivant, précédent"),
                ("J K", "sélectionner des lignes"),
                ("clic", "curseur sur la ligne"),
            ],
        ),
        (
            "Commenter",
            &[
                ("Entrée", "commenter la ligne, ou les lignes sélectionnées"),
                (
                    "shift-Entrée",
                    "les commentaires de la ligne : j k, Entrée change, x supprime",
                ),
                ("Échap dans le champ", "mode normal, puis annuler"),
            ],
        ),
    ],
    &[
        (
            "Notes",
            &[
                ("alt-j alt-k, ] [", "note suivante, précédente"),
                ("clic sur une marque", "aller à sa note"),
                ("x, y", "supprimer, copier la note prise"),
                ("tab", "panneau des notes"),
                ("ctrl-h ctrl-l", "élargir, rétrécir le panneau"),
            ],
        ),
        (
            "Dessin",
            &[
                ("p", "prendre le stylo"),
                ("Entrée, p", "finir et commenter le dessin"),
                ("u, ctrl-z", "enlever le dernier trait"),
            ],
        ),
        (
            "Divers",
            &[
                ("e", "ouvrir l'erreur dans Zed"),
                ("f", "suivre la frappe ou non"),
                ("r", "relire les fichiers"),
                (
                    "Échap",
                    "revenir en arrière, effacer ce que l'agent surligne",
                ),
                ("ctrl-/", "ces raccourcis"),
            ],
        ),
    ],
];

/// How wide the keys and what they do are, in times the text size.
const KEYS_EMS: f32 = 10.0;
const ACTIONS_EMS: f32 = 15.0;
/// Room between the two columns, and around them, in times the text size.
const GAP_EMS: f32 = 2.0;

/// The text size of the keys over pages `width` pixels wide: that of the
/// pages' text `text`, or less for the two columns to fit.
pub(super) fn keys_text(text: f32, width: f32) -> f32 {
    let ems = 2.0 * (KEYS_EMS + ACTIONS_EMS) + 3.0 * GAP_EMS;
    text.min(width / ems).max(9.0)
}

impl Viewer {
    /// Every key, in a card over the middle of the pages.
    pub(super) fn render_keys(&self, text: f32) -> AnyElement {
        let column = |groups: &'static [Group]| {
            div()
                .flex()
                .flex_col()
                .gap(px(text * 0.9))
                .children(groups.iter().map(|(title, keys)| {
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(text * 0.25))
                        .child(
                            div()
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(theme::text())
                                .child(*title),
                        )
                        .children(keys.iter().map(|(keys, action)| {
                            div()
                                .flex()
                                .items_start()
                                .child(
                                    div()
                                        .flex_none()
                                        .w(px(text * KEYS_EMS))
                                        .text_color(theme::sapphire())
                                        .child(*keys),
                                )
                                .child(
                                    div()
                                        .w(px(text * ACTIONS_EMS))
                                        .whitespace_normal()
                                        .text_color(theme::subtext0())
                                        .child(*action),
                                )
                        }))
                }))
        };
        div()
            .absolute()
            .top_0()
            .left_0()
            .size_full()
            .flex()
            .items_center()
            .justify_center()
            .child(
                div()
                    .flex()
                    .gap(px(text * GAP_EMS))
                    .p(px(text * GAP_EMS * 0.75))
                    .bg(theme::base())
                    .border_1()
                    .border_color(theme::surface0())
                    .rounded(px(text * 0.6))
                    .shadow_lg()
                    .text_size(px(text))
                    .line_height(px(text * 1.4))
                    .children(COLUMNS.iter().map(|groups| column(groups))),
            )
            .into_any_element()
    }
}
