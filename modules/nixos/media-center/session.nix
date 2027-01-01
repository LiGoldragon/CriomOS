{
  inputs,
  kodi,
  lib,
  pkgs,
  settings,
  place,
  chromaWarmthSchedule,
  warmScreenDefaults,
}:
let
  inherit (warmScreenDefaults)
    dayLight
    warmLight
    warming
    cooling
    ;
  common = "{ ${toString dayLight} ${toString warmLight} ${toString warming} ${toString cooling} }";
  reader = "{ «${place.path}» ${common} None }";
  warmCage = pkgs.cage.overrideAttrs (previous: {
    patches = (previous.patches or [ ]) ++ [ ./cage-apply-gamma.patch ];
  });
  chroma = inputs.chroma-kiosk.packages.${pkgs.stdenv.hostPlatform.system}.default;
  palette = "{ ${lib.concatStringsSep " " (lib.replicate 16 "#000000")} }";
  chromaConfig = pkgs.writeText "media-center-chroma.datom" ''
    {
      { [] { ${palette} ${palette} } None None None None Manual.Dark }
      ${chromaWarmthSchedule}
      Manual.Brightest
    }
  '';
  warmth = pkgs.writeShellApplication {
    name = "media-center-warmth";
    runtimeInputs = [
      chroma
      pkgs.wl-gammarelay-rs
      pkgs.glib
      pkgs.dbus
    ];
    text = ''
      export CHROMA_CONFIG=${lib.escapeShellArg (toString chromaConfig)}
      export CHROMA_WARM_SCREEN=${lib.escapeShellArg reader}
      children=()
      cleanup() {
        if (( ''${#children[@]} )); then
          kill "''${children[@]}" 2>/dev/null || true
          wait "''${children[@]}" || true
        fi
      }
      trap cleanup EXIT
      trap 'exit' HUP INT TERM
      # Keep the private bus in the same supervision as its clients. A
      # terminal hangup must not leave it holding the kiosk's login open.
      coproc { exec dbus-daemon --session --nofork --print-address=1; }
      children+=("$COPROC_PID")
      read -r DBUS_SESSION_BUS_ADDRESS <&"''${COPROC[0]}"
      export DBUS_SESSION_BUS_ADDRESS
      wl-gammarelay-rs &
      children+=("$!")
      gdbus wait --session --timeout ${toString settings.warmth.relayReadySeconds} rs.wl-gammarelay
      chroma-daemon &
      children+=("$!")
      # Cage's exit disconnects the relay. The warmth process and its
      # private bus belong to that same session, not the next login.
      wait -n "''${children[@]}"
    '';
  };
  warmKodi = pkgs.writeShellApplication {
    name = "media-center-session";
    text = ''
      # Cage has set WAYLAND_DISPLAY. The sidecar owns a private session bus,
      # without delaying Kodi or changing Kodi's environment.
      ${lib.getExe warmth} &
      exec ${lib.getExe' kodi "kodi-standalone"}
    '';
  };
in
"${lib.getExe warmCage} -m last -- ${lib.getExe warmKodi}"
