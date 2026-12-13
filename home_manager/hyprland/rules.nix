{pwaAppIds}: let
  pwaClass = appId: "chrome-${appId}-Default";
  pwaWindowRule = workspace: appId: {
    match.class = "^(${pwaClass appId})$";
    workspace = "special:${workspace}";
  };

  utilityWindowRule = class: width: height: {
    match.class = "^(${class})$";
    float = true;
    center = true;
    size = [width height];
  };
in {
  window_rule = [
    {
      match.class = "^(Beeper)$";
      # Desktop supplies the Quickshell messenger's local API. Keep its window
      # out of the login workspace without disabling the background service.
      workspace = "special:Chat silent";
      no_initial_focus = true;
    }
    {
      # The Typst preview opens by itself next to Zed, when a Typst file is
      # opened there: the keyboard stays in Zed.
      match.class = "^(typster)$";
      no_initial_focus = true;
    }
    (pwaWindowRule "Chat" pwaAppIds.whatsapp)
    (pwaWindowRule "Chat" pwaAppIds.mattermost)
    (pwaWindowRule "Chat" pwaAppIds.mattermostAlternate)
    (pwaWindowRule "Chat" pwaAppIds.messenger)
    (pwaWindowRule "Chat" pwaAppIds.instagram)
    (pwaWindowRule "Chat" pwaAppIds.telegram)
    (pwaWindowRule "Music" pwaAppIds.spotify)
    (pwaWindowRule "LLM" pwaAppIds.chatgpt)
    (pwaWindowRule "LLM" pwaAppIds.gemini)
    (pwaWindowRule "LLM" pwaAppIds.claude)
    (pwaWindowRule "Notes" pwaAppIds.keep)
    (pwaWindowRule "Agenda" pwaAppIds.calendar)

    (utilityWindowRule "dev\\.me\\.calc" 400 500)
    (utilityWindowRule "dev\\.me\\.file" 1000 600)
    (utilityWindowRule "dev\\.me\\.audio" 1300 500)
    (utilityWindowRule "dev\\.me\\.wifi" 600 800)
    (utilityWindowRule "dev\\.me\\.bluetooth" 600 800)
  ];

  layer_rule = [
    {
      match.namespace = "launcher";
      dim_around = true;
    }
    {
      # The photo viewer owns a 90 ms opacity fade. Keep compositor animations
      # from adding movement or extending that transition.
      match.namespace = "quickshell-messenger-photo";
      no_anim = true;
    }
  ];
}
