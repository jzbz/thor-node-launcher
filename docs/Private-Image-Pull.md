# Private image pull

Some THORNode releases carry security fixes that must not become public before the network
adopts them. Such a release is first published to a **private** registry project, and every
Active node gets its own pull token for it, encrypted to that node's on-chain key.
`make install` and `make update` open this node's token and use it to pull the image. The image
becomes public about two hours before its upgrade height (for a patch release: once more than
half of the Active nodes run it), and Standby nodes and fullnodes use that public image.

## For node operators

There is nothing to set up. Update node-launcher (`git pull`), then run `make update` as
usual. When a private release is in flight, it first asks whether to open this node's pull
token (`TC_NO_CONFIRM=1` answers yes).

- **Your node has a token** (it was Active when the tokens were issued):

  ```text
  => Looking for this node's pull token for the private 3.22.0 image
  => Applied the thornode-private-pull Secret for the private 3.22.0 image
  ```

  `make update` then deploys with that Secret as a pull secret of the thornode and bifrost
  pods, after any `imagePullSecrets` your values already set (once, if they list it).

- **Your validator has no token** (a Standby or new node), or its token has expired or was
  revoked:

  ```text
  => Looking for this node's pull token for the private 3.22.0 image
  pullkey open: no pull token is sealed to this node (thorpub1...)
  command terminated with exit code 3
  => No live pull token for this node in pull-tokens/mainnet/3.22.0: the public image path applies

  :: This node deploys without a pull token for the private 3.22.0 image.
  :: It will NOT run 3.22.0 at its upgrade height until the image is public and you
  :: run make update again after that announcement.
  ```

  If you were Active and see this, ask in the node operator channel: the `thorpub1...` shown is
  your node's public key, which should match `pub_key_set.secp256k1` of your node account.

- **The token could not be opened** (the pullkey pod did not start, the mnemonic Secret could
  not be read, or another error): if the node already has the `thornode-private-pull` Secret of
  this release from an earlier update, it keeps using it and the update goes on. Otherwise, when
  the version map has a private entry, it shows the same banner and asks before it goes on,
  since the node expected the release. With `TC_NO_CONFIRM=1` it stops instead; fix the
  cause and run it again, or set `PULL_TOKEN_OPTIONAL=1` to deploy without the token.

- **A private patch release** (it replaces an image the node runs at a height it has reached, or
  adds a private entry at such a height, at any place in the version map; entries still ahead are
  an upgrade, and an entry already deployed unchanged is fine): a node without a token cannot
  update until the release is public, since its running image would stop being pullable.
  `make update` refuses; run it after the announcement. A new private entry also refuses while
  the node has not reported the height it has reached, since it cannot be told from an upgrade
  then. For an unrelated urgent update in the meantime,
  `ALLOW_PATCH_GUARD_BYPASS=1 make update` deploys it while keeping the images the node runs at
  those heights and leaving new private entries out (it says so in red, and refuses when a
  `--set` in `EXTRA_ARGS` overrides the version map); run `make update` again once the release
  is public. A private entry without a height always refuses: a patch cannot be told from an
  upgrade then. So does a version map that cannot be rendered while a private release is in
  flight. A node still syncing below a patched height is not refused, since that entry is still
  ahead of it: without a token it stops at that height until the release is public, then
  `make update` lets it go on.

- **A cluster with only arm64 nodes**: the pullkey image is linux/amd64, so `make update` says
  the token cannot be opened there and stops (or asks). Run it with `PULL_TOKEN_OPTIONAL=1`, and
  again once the release is public.

**Every node runs `make update` again after the release is public**, token or not: validators
with a token too, because their deployment still points at the private image until then, and
that image stops being available once the release is adopted. Fullnodes skip the token step
and switch to the new image with that `make update` (before that, they show the banner, and
refuse a private patch release). Once the version map no longer uses the
private image, `make status` warns on a node that still runs it (THORNode or bifrost).

Nothing changes when no private release is in flight: node-launcher then has no
`pull-tokens/` directory, and after a successful update it removes a pull Secret left over
from the last private release.

### How the token is opened

- Run without `TC_NO_CONFIRM`, node-launcher first asks: until the operator agrees, this step
  neither reads the mnemonic nor looks the `thornode-mnemonic` Secret up (`make install` still
  checks that the Secret exists before, as it always has). Declining keeps a pull Secret this
  release already has, so the pods can still pull the image they run; without one, the update
  goes on as for a node without a token (the banner, the patch guard).
- node-launcher starts a short-lived pod in the node's namespace running `pullkey`
  (`ci/images/pullkey`), a small Go program built from source in node-launcher CI and pinned by
  digest. It reads the mnemonic from the `thornode-mnemonic` Secret and passes it, with the
  release's `.enc` files, on the standard input of `kubectl exec ... /pullkey open`. The
  mnemonic is never an argument, a file or a log line, and the token is not written to the
  container log. The pod runs `/pullkey` itself on an amd64 node, with no service account token,
  no privileges, a read-only file system and, where the cluster enforces NetworkPolicy (not
  checked), no network: the `pullkey-deny-all` policy, applied when missing, replaced whole when
  changed (a rule added by hand goes too) and left in the namespace for the next run. Policies
  add up: another one that selects the pod can still allow it traffic. If reading or applying
  it fails, node-launcher shows kubectl's error, warns and goes on: the pod may then have network
  access. The pod is deleted right after.
- `pullkey` tries each file with the node's key; only a file sealed to this node decrypts. It
  only accepts a token for this release that has not expired. Since anyone can seal to a node's
  public key, node-launcher then asks GitLab for a registry token with each candidate for the
  release-pull project of the node's net, and applies the first one granted pull access. A
  candidate for another net's project is skipped without asking GitLab. A candidate GitLab could
  not check (no network, a 5xx, or a 403 that is not GitLab's own) is used unchecked only when
  that is true of all of them; next to one GitLab refused, node-launcher stops. A candidate
  GitLab denies (its own 403 DENIED: no registry access, or the project shuts the node out) is
  never used: the node keeps a pull Secret this release already has, and otherwise stops like a
  token that could not be opened. CI only lets `<net>/<release>/<node address>.enc` and `.id`
  regular files into `pull-tokens/` (the `.id` names the token sealed in the `.enc`, and is not a
  secret). node-launcher itself reads every regular `.enc` file of the release
  whatever its name, skips symlinks, and relies on the checks above, not on file names. It prints a
  `kubernetes.io/dockerconfigjson` Secret, which node-launcher applies (server-side, so the token
  is not copied into an annotation) as `thornode-private-pull`. That Secret lives in the node's
  namespace, next to the mnemonic itself.
- The Secret holds the token for the release-pull project's path only, so every other image keeps
  pulling anonymously. A token reads every image of that project, by tag or by digest. `mirror`
  leaves it no tag but this release's, and an image whose tag it removed stays pullable by digest
  until the registry's garbage collection deletes it.
- The pullkey build is reproducible. CI rebuilds it from source and checks that the image
  `PULLKEY_IMAGE` pins is exactly the image it builds: a single linux/amd64 image with one layer,
  a gzipped tar holding only that binary (`ci/images/pullkey/pullkey.sha256`), run as its
  entrypoint, and a config whose `rootfs.diff_ids` name that layer (a node reuses a filesystem
  it already holds under that id instead of unpacking the layer).

## For the THORChain team

`scripts/pull-tokens.sh` mirrors the release, creates, seals, lists and revokes the tokens,
and makes the release public. It needs `glab` (authenticated with Maintainer on the
release-pull project), `jq`, `curl`, `crane` and `go`. The plaintext tokens only exist inside
the script's process: they never reach a file, an argument or the terminal (the script switches
off `bash -x` tracing). On GitLab.com, registry tokens minted before a revocation or an expiry
stay valid for 15 minutes, and the registry takes them for 60 seconds more, so `mirror` waits
20 minutes (leaving room for clocks) after a token that could read the release-pull project
(another release's, or one of the tokens the one-time setup below refuses) was revoked or
expired, as far as GitLab lists it. GitLab deletes a token revoked through the API, so the
script keeps the time of each revocation it makes in `~/.local/state/node-launcher/`: when
GitLab answered, failed, or the run was stopped during the request. Run `mirror` on the machine
that revoked. For a token revoked elsewhere (the GitLab UI) that has not been expired for 20
minutes, and after the script refused tokens that are now gone, `mirror` asks, once per
revocation. It cannot see a token someone else deleted through the API, or those of a group it
cannot list (it warns): check those by hand.

`mirror` and `issue` lock the release-pull project while they run, from any checkout or
machine (its CI/CD variable `PULL_TOKENS_LOCK`): another `mirror` or `issue` on that project
stops and names the run that holds it. Two at once could leave one release's tokens able to
read the other release. `revoke` and `cleanup` never wait for the lock. A run that was killed
leaves it: `scripts/pull-tokens.sh unlock mainnet` removes it, once that run is gone. Only
checkouts with the lock take it: run `mirror` and `issue` from up-to-date checkouts only.

**One-time setup:**

- Create a private GitLab project per net that holds nothing else:
  `thorchain/thornode-release-pull` (mainnet) and `thorchain/thornode-release-pull-stagenet`,
  with the container registry, Repository and CI/CD enabled (the lock is a CI/CD variable, and
  the job token allowlist below is a CI/CD setting; no pipeline runs there) and no members
  besides the release maintainers. The
  script refuses projects that are not private or that have other deploy tokens or access
  tokens, or whose groups have deploy or access tokens that can read registries (it warns
  when it cannot list them), and lists the members before it goes on.
- On `thorchain/devops/node-launcher`, add a protected container tag rule for `pullkey-*`
  (push and delete: Maintainer), so no one else can publish a pullkey image. This is a hard
  precondition for the MR that pins `PULLKEY_IMAGE`, and a pinned `pullkey-*` tag is never moved
  or deleted: nodes pull the helper by that digest, and CI checks the pin against the tag.
- Add `thorchain/devops/node-launcher` to the CI/CD job token allowlist of each release-pull
  project, so the `check-image-digests` job can check the private version map entries (without
  it, the job warns that it did not check them).
- Use your own THORNode API as the second node source, for every command that reads nodes:
  `export THORNODE_API_CHECK=http://<our thornode>:1317`.

Per private release (`3.22.0` here):

1. **Mirror** the release image, by digest, into the release-pull project. This refuses while
   tokens of another release are still live, and removes every other tag from the project. A
   token of another release created meanwhile (an `issue` run at the same time) is revoked before
   the images are copied, and mirror then stops: run it again 20 minutes later.
   Mirroring another build of a release whose tokens are out asks first: nodes may already run
   the image it replaces, and must then `make update` to the new entry. Replace a build only
   with a rebuild of the same code: nodes report their version, not their build, so `publish`
   would count the nodes on the old build for the new one. A changed build gets a new version.
   A bifrost image (the optional last argument) must report the release's version too: its tag
   is `mainnet-3.22.0-bifrost`, and `check-image-digests` checks the version each image of the
   newest two entries reports against its tag. A bifrost of its own version (THORNode 3.15.0 ran
   with bifrost 3.15.3) does not fit this path yet:

   ```bash
   scripts/pull-tokens.sh mirror mainnet 3.22.0 registry.gitlab.com/thorchain/thornode-private:mainnet-3.22.0@sha256:...
   ```

   It prints the version map entry (`thornode-stack/mainnet.yaml`) to use until the public flip.

2. **Issue** one token per Active node. Standby nodes get none: they use the public image. The
   token expires 30 to 60 days out, well past the expected adoption. Both `THORNODE_API`
   (Liquify by default) and a second, independent API (our own node's) must serve this net's
   chain and list the same Active nodes and keys:

   ```bash
   scripts/pull-tokens.sh issue mainnet 3.22.0 2026-12-24
   ```

   It needs the project to hold this release's tags and no other, and checks that again once its
   tokens exist: otherwise (a `mirror` of another release ran meanwhile) it revokes them.
   Commit `pull-tokens/mainnet/3.22.0/` together with the version map entry. Running `issue` again
   only adds tokens for nodes without a live token and its file: each `.enc` has a `.id` next to
   it with the id of the token sealed in it, so the old file of a checkout that missed another
   one's re-issue does not count, and `issue` asks before it replaces that token. It lists the nodes that are no
   longer Active but still have a token, and asks before it revokes those tokens and removes their
   files, since a node that already runs the private image cannot pull it again after that. Only
   a person at a terminal can answer: `PULL_TOKENS_YES=1` does not, and without an answer the
   tokens stay. When live tokens have no file in
   this checkout (the wrong checkout, or an interrupted run), it asks before it replaces them,
   since nodes may already use them: run it where the release's files are, or pass `--replace`.
   A node that churns in while the release is private has no token. Until the public flip, run
   `issue` again after every churn (it creates tokens only for the nodes without one), with an
   expiry 30 to 60 days out from that day (the first run's date while it is still in that
   range), and commit the new files; that node then needs a `make update` from an up-to-date
   checkout. Otherwise it takes the release only after the flip, which at a
   coordinated upgrade means a `make update` inside the H-2h window.

3. **Revoke** a leaked or unneeded token at any time:
   `scripts/pull-tokens.sh revoke mainnet 3.22.0 thor1...` revokes it and removes the node's
   file. `revoke mainnet 3.22.0` and `revoke mainnet --all` remove all of them. Commit the
   removal, so nodes stop applying a dead token. `list mainnet 3.22.0` shows the live ones.

4. **Public flip**: publish the digests of the version map entry to the public repository, then
   switch the entry to the public references it prints. For a coordinated upgrade this is at
   H-2h (`--coordinated`): the script reads H from the version map and refuses in two cases:

   - more than 2 hours 5 minutes before H, by the block time it measures (the 5 minutes cover
     the gap between that average and the median block time an announced H-2h is worked out
     with);
   - a height the chain already passed.

   For a patch release (it replaces the image of a height the chain already passed) the script
   refuses until more than half of the Active nodes report the release on both APIs, which must
   be different hosts (`PULL_TOKENS_SINGLE_SOURCE` does not apply to a mainnet publish):

   ```bash
   # a coordinated upgrade, at H-2h
   scripts/pull-tokens.sh publish mainnet 3.22.0 sha256:<thornode digest> --coordinated
   # a patch release, once more than half of the Active nodes run it (no --coordinated)
   scripts/pull-tokens.sh publish mainnet 3.22.1 sha256:<thornode digest>
   ```

   Then announce that every node runs `make update`.

   If the H-2h flip is missed and the chain stops at H, both paths refuse: H is no longer ahead
   for `--coordinated`, and the versions nodes report cannot change while no blocks are made.
   Copy the version map's digests to the public repository by hand, check them, and switch the
   entry as `publish` would. When bifrost has its own image, copy it first, as `publish` does
   (the `-bifrost` commands below): a run that stops after the THORNode tag alone looks like a
   Bifrost-only patch to `publish`.

   ```bash
   src=registry.gitlab.com/thorchain/thornode-release-pull
   dst=registry.gitlab.com/thorchain/thornode
   d=sha256:<thornode digest>
   crane copy "$src:mainnet-3.22.0@$d" "$dst:mainnet-3.22.0"
   crane copy "$src:mainnet-3.22.0@$d" "$dst:mainnet-3.22.0-${d:7:12}"
   crane digest "$dst:mainnet-3.22.0" # must print $d
   ```

   A **Bifrost-only private patch** (only the entry's `bifrost` image changes) has no on-chain
   adoption signal: nodes report only their THORNode version, so the majority check of
   `publish` says nothing about Bifrost. When the release's THORNode image is already public and
   only bifrost changed, `publish` refuses and points here. A bifrost image swapped while the
   release is still private is not told apart: it goes public with the release, so do not swap
   one in a private release that is about to be published. A Bifrost-only patch goes public by
   the same manual copy, on Itz's call, with the release's bifrost tag and digest:

   ```bash
   b=sha256:<bifrost digest>
   crane copy "$src:mainnet-3.22.0-bifrost@$b" "$dst:mainnet-3.22.0-bifrost"
   crane copy "$src:mainnet-3.22.0-bifrost@$b" "$dst:mainnet-3.22.0-bifrost-${b:7:12}"
   crane digest "$dst:mainnet-3.22.0-bifrost" # must print $b
   ```

   A `publish --bifrost-only` mode is possible future work.

5. **After adoption**, once every node has updated since the flip: revoke the release's tokens,
   delete its tags from the release-pull project and remove `pull-tokens/mainnet/3.22.0/` (commit
   that). `cleanup` refuses while the version map still references the release-pull project:

   ```bash
   scripts/pull-tokens.sh cleanup mainnet 3.22.0
   ```

Notes:

- Ship this hook at least one node-launcher release before the first private release.
  `make update` pulls node-launcher first, but a checkout that does not get the pull (a fork, a
  pinned branch, a detached HEAD, local changes, `scripts/update.sh` run by hand) runs the hook
  it has.
- Keep one release directory per net in `pull-tokens/`: with more than one, node-launcher uses
  none.
- On a node without a token, keyring-init uses the newest public image of the version map: it
  runs on every pod restart, long before the upgrade height.
- A token holder can copy the image. Per-node tokens let us revoke a leaked one, but they cannot
  stop a node operator who runs the image from sharing it.

### Stagenet dry run

Before the first private mainnet release, run the whole flow on stagenet against
`thorchain/thornode-release-pull-stagenet`, in its own shell (the script checks that both APIs
serve stagenet):

1. Mirror a stagenet image under the version it reports as the release name (a `3.22.0` build
   as `3.22.0`): `check-image-digests` compares the two. Issue tokens to the stagenet Active
   nodes with `THORNODE_API` and `THORNODE_API_CHECK` set to stagenet APIs.
2. Point the stagenet version map at the mirrored image. On a node with a token, run
   `make update`: the Secret is applied, the thornode and bifrost pods (keyring-init included)
   pull from the private project, and `kubectl -n <namespace> describe secret thornode-private-pull`
   shows no token. Check that no `pullkey-*` pod is left behind.
3. On a validator without a token, run `make update`: it shows the banner, and keyring-init uses
   the newest public image.
4. Check that the project lists only this release's tags, that a token pulls them and cannot
   pull from any other project, and that the pods still pull the public images (older version
   map entries) anonymously. A deploy token reads every image of its project, the bifrost tag
   included: `mirror` removes every other tag, and an image it untagged stays pullable by digest
   until the registry's garbage collection deletes it.
5. Revoke one node's token and confirm its pull then fails. Then `publish --coordinated` within
   2 hours of the test height, and flip the version map to the public image. Before `make update`,
   `make status` warns on both nodes; after it, it does not. Then `cleanup`, and check that the
   Secret is gone after the next `make update`.
