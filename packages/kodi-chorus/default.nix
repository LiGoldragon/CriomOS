{
  pkgs,
  lib ? pkgs.lib,
  supportedVersion ? (lib.importJSON ../../data/config/media-center/settings.json).chorusVersion,
}:
let
  kodi = pkgs.kodi-wayland;
  # Kodi still runs the original executable and uses its original user data.
  # KODI_HOME selects this read-only view of Kodi's packaged share directory.
  share = "share/kodi";
  chorus = "${share}/addons/webinterface.default";
  stylesheet = "${chorus}/themes/base/css/base.css";
in
pkgs.symlinkJoin {
  name = "kodi-chorus-${kodi.version}";
  inherit (kodi) version;
  paths = [ kodi ];
  nativeBuildInputs = [ pkgs.makeWrapper ];
  postBuild = ''
    if grep -Fq 'id="webinterface.default"' "$out/${chorus}/addon.xml" &&
       grep -Fq ${lib.escapeShellArg ''version="${supportedVersion}"''} "$out/${chorus}/addon.xml" &&
       grep -Fq 'href="themes/base/css/base.css"' "$out/${chorus}/index.html" &&
       test -f "$out/${stylesheet}"; then
      rm "$out/${stylesheet}"
      cat "${kodi}/${stylesheet}" ${./chorus-dark.css} > "$out/${stylesheet}"
      for program in kodi kodi-standalone; do
        rm "$out/bin/$program"
        makeWrapper "${kodi}/bin/$program" "$out/bin/$program" --set KODI_HOME "$out/${share}"
      done
    fi
  '';
}
