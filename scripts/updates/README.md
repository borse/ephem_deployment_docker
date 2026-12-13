# Setup updates

A `git pull` changes these scripts, not the server. Whatever a server set
up before has to do once to be as these scripts set one up today is one
file here, with a number:

```
001-encryption.sh
```

- The number of the newest file is the **setup version of these scripts**.
- The number of the last update a server applied is **its own**, in `.env`
  (`EPHEM_SETUP_VERSION`; no line means 0). A new server starts at the
  version of the scripts that set it up.
- `bash scripts/server-update.sh` (in the menu: `u`, then `s`) applies what
  lies between the two, lowest number first, and writes the number after
  each update that finished. The first screen of `bash manage.sh` says
  when there is something to apply.

## Adding one

1. Take the next number, three digits, no gap: `002-what-it-is.sh`.
2. Start the file with the three lines people are shown before it runs:

   ```bash
   #!/bin/bash
   # title: one line, what the update is
   # does:  what it changes on the server
   # stops: what is interrupted, and for how long
   ```

3. Write it so that it
   - runs with `bash` from the repo root, and asks nothing (no keyboard
     answers it);
   - is safe on a server that needs nothing of it, and safe to run twice:
     it looks first and changes only what is behind;
   - ends with 0 when the server is as it should be, and with anything
     else when it is not. The server then stays at the version before and
     the updates after it wait, so say plainly what stopped it.
4. Never change the number of an update that was pushed, and never put a
   new one below it: servers that applied it would not run yours.
5. Run `bash scripts/test-server-update.sh`, and add the entry to
   `UPDATING.md` with its steps: `git pull`, then `u`, `s`.

What `bash setup.sh` does for a new server, it must go on doing: an update
is for servers that exist, not a replacement for setup.
