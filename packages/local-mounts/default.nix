{ pkgs, ... }:
pkgs.stdenv.mkDerivation {
  pname = "criomos-local-mount";
  version = "0.1.0";
  src = ./local-mount.c;
  dontUnpack = true;
  buildPhase = ''
    runHook preBuild
    $CC -std=gnu17 -Wall -Wextra -Werror "$src" -o local-mount
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    install -Dm755 local-mount "$out/bin/local-mount"
    runHook postInstall
  '';
}
