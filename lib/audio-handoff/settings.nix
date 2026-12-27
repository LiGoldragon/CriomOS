{
  version = "0.1.3";
  readingBudget = 4096;
  pulseUnit = "pipewire-pulse.service";
  dropInName = "60-criomos-audio-handoff.conf";
  runtimeDirectory = "criomos-audio-handoff";
  exitWait = "5s";
  spawnWait = "1s";
  processPoll = "0.02";
  spawnProbeDirectory = "criomos-audio-spawn.XXXXXXXX";
  spawnProbeMarker = "ready";
  spawnUnavailable = "Niri did not run the spawn check. Unlock the session before replacing Noctalia.";
  logLevel = "2";
}
