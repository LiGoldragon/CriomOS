{
  pkgs,
  authorization,
  bundle,
}:
let
  grant = builtins.fromJSON (builtins.readFile authorization);
in
pkgs.runCommand "codex-shared-side-lane-installer-${grant.bundle.version}"
  {
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.nix
      pkgs.openssl
    ];
  }
  ''
    test "${bundle}" = ${pkgs.lib.escapeShellArg grant.bundle.path}
    test "sha256-$(nix-store --dump "${bundle}" | openssl dgst -sha256 -binary | base64 -w0)" = ${pkgs.lib.escapeShellArg grant.bundle.narHash}
    test "$(sha256sum "${bundle}/plan.json" | cut -d' ' -f1)" = ${pkgs.lib.escapeShellArg grant.bundle.planSha256}

    mkdir -p "$out/bin" "$out/share"
    ln -s "${bundle}" "$out/share/bundle"
    cp ${authorization} "$out/share/authorization.json"
    cp ${./install.py} "$out/share/install.py"
    makeWrapper ${pkgs.python3}/bin/python3 "$out/bin/codex-shared-side-lane-install" \
      --add-flags "-I $out/share/install.py $out/share ${pkgs.systemd}/bin/systemctl"
  ''
