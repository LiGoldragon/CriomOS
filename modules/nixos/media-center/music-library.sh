# music-library MUSIC LIBRARY PORT
#
# Keeps LIBRARY, a directory of links and cue sheets that Kodi scans, in step
# with MUSIC, which holds one directory for each user and is only read. Kodi
# takes into its library only what names its own title, and a WebM file from a
# video site names none: it gets a cue sheet that says its title, from its
# file name, and its album, from its directory.
#
# Each such song has a directory of its own: when a directory gains a song,
# Kodi 21 can give the new one an old one's number and drop the old one.
music=$1 library=$2 port=$3

# Kodi listens on this machine once it is up, and says when it is done.
connect() {
  for _ in {1..120}; do
    if { exec 4<> "/dev/tcp/127.0.0.1/$port"; } 2> /dev/null; then return; fi
    sleep 1
  done
  echo "music library: Kodi does not answer" >&2
  exit 1
}

ask() { # METHOD PARAMETERS DONE
  local heard=''
  printf '{"jsonrpc":"2.0","id":1,"method":"%s","params":%s}' "$1" "$2" >&4
  until [[ $heard == *"\"$3\""* ]]; do
    IFS= read -r -t 600 -d '}' -u 4 heard
  done
}

renew() {
  local next=$library.next file relative directory name title album song
  rm -rf "$next"
  mkdir -p "$next"
  while IFS= read -r -d '' file; do
    relative=${file#"$music"/}
    directory=$(dirname "$relative")
    name=$(basename "$relative")
    case $name in
      *.webm)
        title=${name%.webm}
        # yt-dlp ends a name with the video's identifier.
        if [[ $title =~ ^(.+)\ \[[A-Za-z0-9_-]{11}\]$ ]]; then
          title=${BASH_REMATCH[1]}
        fi
        title=${title//\"/\'} # a cue sheet has no way to write the other
        case $directory in
          */*) album=$(basename "$directory") ;;
          *) album=$(basename "$library") ;;
        esac
        song="$next/$directory/$title"
        mkdir -p "$song"
        ln -sf "$file" "$song/$title.mka"
        printf '%s "%s"\n' PERFORMER "Various artists" TITLE "$album" > "$song/$title.cue"
        printf 'FILE "%s" WAVE\n  TRACK 01 AUDIO\n    TITLE "%s"\n    INDEX 01 00:00:00\n' \
          "$title.mka" "$title" >> "$song/$title.cue"
        touch -r "$file" "$song/$title.cue"
        ;;
      *)
        mkdir -p "$next/$directory"
        ln -s "$file" "$next/$directory/$name"
        ;;
    esac
  done < <(find "$music" -type f ! -name '.*' ! -name '*.part' ! -name '*.ytdl' -print0)
  rm -rf "$library"
  mv "$next" "$library"
  echo "music library: $(find "$library" -type l | wc -l) files"

  # What is new comes into Kodi's library, then what is gone leaves it.
  connect
  ask AudioLibrary.Scan "{\"directory\":\"$library/\",\"showdialogs\":false}" AudioLibrary.OnScanFinished
  ask AudioLibrary.Clean '{"showdialogs":false}' AudioLibrary.OnCleanFinished
  exec 4>&-
}

exec 3< <(exec inotifywait --quiet --monitor --recursive \
  --event close_write,moved_to,moved_from,delete "$music")
renew
while read -r -u 3 _; do
  # One renewal for everything that changes together.
  while read -r -t 5 -u 3 _; do :; done
  renew
done
