# Session-local audio handoff

`bundle.nix` constructs a package for an explicitly supplied PipeWire,
Niri, incumbent Noctalia and candidate Noctalia. Nothing in the system's
default package set or service list selects it. The account's
`MicrophoneVolumeSetters` Datom is passed when applying the package; it is
not copied into CriomOS.

Run only in an authorized, attended, unlocked idle window, from the
operator's existing graphical session. `audio-handoff apply DATOM OLD_PID`
prepares the Pulse rule, replaces only the supplied incumbent shell through
Niri, and restarts only the Pulse bridge. `audio-handoff rollback NEW_PID`
restores the incumbent and removes only this package's runtime override,
restarting the bridge again. `audio-handoff pulse-on DATOM` re-applies
only the bridge rule after reboot; `pulse-off` removes it. If the candidate
did not start, verify that no shell is running before using `restore-shell`.

The override is absent after a machine restart. No Home, system generation
or boot selection changes. The companion persistent integration depends on
a Lojix/Horizon that carries the per-user list through its matching
projection. Pulse client names in the warning journal are client-reported;
native PipeWire and ALSA are not covered.
