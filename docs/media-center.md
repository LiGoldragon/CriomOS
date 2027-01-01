# Add a video or song

On the media center machine, use your own account. Give the file a name you
want to see on screen. For a clip that belongs in Videos:

```sh
media-center-add Videos "$HOME/Downloads/Field recording.mkv"
```

Use Movies for a film, Music for a song, and Shows for an episode. The
optional third argument sets the name and folders in the library:

```sh
media-center-add Shows "$HOME/Downloads/episode.mkv" 'Observatory/Season 01/Observatory S01E02.mkv'
```

The command leaves your original alone. It puts a closed submission in the
[Inbox](/home/media-center/Inbox/). The receiver takes it into the
[Library](/home/media-center/Library/). If the name is taken, look for a
number after it. You may also copy a single finished file directly into
the Inbox folder of its kind. Finish downloads elsewhere first. Use the
command for nested folders or when two people may choose the same name.

You can read the result; only an administrator can remove it. If it does not
appear, keep your original and ask the administrator to check the library
service and its retained receipt before submitting again.

## From a browser

On the house network, open the media center's address on port 8080 in
your browser. Use the Kodi login from the authorized GoPass entry
`goldragon.criome/media-center` (user `kodi`). Ask the administrator for
access if you do not have it. Do not put the password in a URL. Chorus
follows the browser's light or dark preference. Choose the media center
as the player to play on the screen.

## Offline recovery for the administrator

With Kodi stopped, the database owner can use the private directory named
after the video database with a `.before-` suffix and a unique identifier.
Each successful edit retains the preceding database there, under its original
name. Identify the backup preceding the first edit, verify SQLite integrity,
and restore it as the profile owner by copying it to a new file beside the
database and renaming that copy over the database. Restore matching source
settings and system generation before starting. Keep the originals and the
backup. Never edit or restore a database open by Kodi.
