# The registry's next generation: a link farm with one link per kept build,
# named by its label. registry.py builds it with `nix build --file`. Each
# target is a `builtins.storePath`, so the generation refers to the target and
# keeps it.
{
  name,
  links,
  python,
  linkFarm,
}:
derivation {
  inherit name;
  system = builtins.currentSystem;
  builder = "${builtins.storePath python}/bin/python3";
  args = [
    "-I"
    "-B"
    (builtins.storePath linkFarm)
  ];
  __structuredAttrs = true;
  links = builtins.mapAttrs (_: builtins.storePath) (builtins.fromJSON links);
  allowSubstitutes = false;
  preferLocalBuild = true;
}
