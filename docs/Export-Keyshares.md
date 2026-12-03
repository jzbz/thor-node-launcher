# Export Keyshares

`make export-keyshare` decrypts TSS keyshares of a validator for a keyshare recovery run by the THORChain team. Run it only when the team asks for it, and only for the vaults the team names. It exports only the vaults in `VAULT`, and only a retiring or inactive vault, the kind a recovery is for. It refuses an active vault or one being created: enough exports of an active vault would let whoever collects them rebuild its private key and spend its funds. The command looks up each vault on your thornode, before the prompt and again before each export, so thornode must be reachable from bifrost. XMR FROST keyshares are not exported.

With `AGE_RECIPIENT` set to the age key in the team's announcement, the command encrypts each keyshare with [age](https://github.com/FiloSottile/age) as it arrives and writes only the encrypted `.age` files. No plaintext is written anywhere. This works on Linux and macOS, and it is the only way on macOS, which has no tmpfs.

Without `AGE_RECIPIENT`, on Linux, the command writes the keyshares in plaintext, so only into a directory on a memory file system (tmpfs): `KEYSHARE_OUT`, by default `$XDG_RUNTIME_DIR` or `/dev/shm`. It refuses a directory on disk. You then encrypt them yourself with age, to the key in the team's announcement, and delete the plaintext.

## With AGE_RECIPIENT (Linux or macOS)

1. Install `age` (`apt install age` on Debian or Ubuntu, `brew install age` on macOS), and make sure the bifrost pod of the node is running.
2. Run the command with the vault pubkeys and the age key from the team's announcement, check the list it shows, and confirm:

   ```bash
   NAME=thornode NET=mainnet VAULT=<pubkey>,<pubkey> AGE_RECIPIENT=<key from the announcement> make export-keyshare
   ```

   A vault's `pub_key` or its `pub_key_eddsa` is enough: the command exports both keyshares of the vault.

3. Send the team the `.age` files in the directory the command prints (`keyshares-age-<name>-<time>-<id>/` in your home directory). `KEYSHARE_OUT` is not used here, and the command warns if it is set. If the command reported keyshares that were not exported, send its output too.

## Without AGE_RECIPIENT (Linux)

1. Install `age` (for example `apt install age`), and make sure the bifrost pod of the node is running.
2. Run the command with the vault pubkeys from the team's announcement, check the list it shows, and confirm:

   ```bash
   NAME=thornode NET=mainnet VAULT=<pubkey>,<pubkey> make export-keyshare
   ```

   A vault's `pub_key` or its `pub_key_eddsa` is enough: the command exports both keyshares of the vault.

   If the command refuses `KEYSHARE_OUT` because it is missing or not a tmpfs, set it to a tmpfs directory, or use `AGE_RECIPIENT` as above.

3. Encrypt each keyshare in the directory the command prints (`keyshares-<name>-<time>-<id>/` in `KEYSHARE_OUT`), to the age key in the team's announcement, into a new folder on disk (`mkdir` stops if it already exists: pick another name rather than mixing in older files):

   ```bash
   mkdir ~/keyshares-age && cd <directory> &&
     for f in *.json; do age -r <key from the announcement> -o ~/keyshares-age/"${f%.json}.age" "$f"; done
   cd ~
   ```

4. Check that `~/keyshares-age` has one `.age` file for each `.json` file, then delete the plaintext keyshares: `rm -r <directory>`.
5. Send the team the `.age` files. If the command reported keyshares that were not exported, send its output too.

## Details

Files are named `<vault>-<node>.age` (`<vault>-<node>.json` in plaintext): `<vault>` is the end of the key's public key (the vault `pub_key`, or `pub_key_eddsa` for an EdDSA keyshare) and `<node>` is the end of the node address. Each run writes one file for each keyshare of the `VAULT` vaults, into a new directory. Each keyshare is checked against a SHA-256 taken in the pod, so a keyshare that arrives incomplete is discarded and reported. A run you decline, interrupt before its exports are done (Ctrl-C, or a SIGTERM, SIGHUP, SIGQUIT or SIGPIPE), or in which no keyshare is exported, keeps nothing. Interrupted after that, it keeps the exported keyshares and says so. If a run is cut off any other way (SIGKILL, a crash), delete its `keyshares-age-<name>-*` directory in your home directory, or its `keyshares-<name>-*` directory in `KEYSHARE_OUT`.

How it works: inside the bifrost container, the command reads each `localstate-<pubkey>.json` keyshare. A file encrypted at rest (thornode 3.20.0 and later) is decrypted there, in memory, with the mnemonic from the node's mnemonic secret (`thornode-mnemonic` when installed with node-launcher) mounted in the container. The mnemonic never leaves the pod. The plaintext keyshare is the output of `kubectl exec`, through the Kubernetes API connection to your machine, and it is never shown in the terminal. With `AGE_RECIPIENT`, it goes from `kubectl exec` through `tee`, which also feeds the SHA-256 check, into `age`, joined by pipes, so it is never written to a file. Without it, it is written straight into the tmpfs directory, never to a file on disk. A tmpfs lives in memory, but the system can swap it out under memory pressure, so encrypt and delete the files right away.
