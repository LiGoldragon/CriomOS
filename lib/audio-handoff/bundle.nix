{ pkgs, pipewire, niri, incumbent, candidate, settings ? import ./settings.nix }:
let
  codec = pkgs.rustPlatform.buildRustPackage {
    pname = "microphone-volume-rule";
    version = "0.1.1";
    src = pkgs.lib.cleanSource ./.;
    cargoLock = {
      lockFile = ./Cargo.lock;
      allowBuiltinFetchGit = true;
    };
  };
  override = pkgs.writeText settings.dropInName ''
    [Service]
    Environment=PIPEWIRE_CONFIG_DIR=%t/${settings.runtimeDirectory}/pipewire
    Environment=PIPEWIRE_DEBUG=${settings.logLevel}
  '';
  args = builtins.toJSON {
    inherit (settings) pulseUnit dropInName runtimeDirectory exitWait readingBudget;
    inherit (settings) spawnWait processPoll spawnProbeDirectory spawnProbeMarker spawnUnavailable;
    inherit override;
    base = "${pipewire}/share/pipewire/pipewire-pulse.conf";
    niri = "${niri}/bin/niri";
    touch = "${pkgs.coreutils}/bin/touch";
    old = "${incumbent}";
    new = "${candidate}";
  };
  configured = pkgs.writeText "audio-handoff-inputs.json" args;
in pkgs.writeShellApplication {
  name = "audio-handoff";
  derivationArgs = { inherit (settings) version; };
  runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.systemd codec ];
  text = ''
    export AUDIO_HANDOFF_INPUTS=${configured}
    ${builtins.readFile ./handoff.sh}
  '';
}
