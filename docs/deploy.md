# Deploy

[Cellar](https://tangled.org/zzstoatzz.io/cellar) runs the `feeds` tenant on
one Fly machine alongside other Zeldi apps. To ship cell changes, update
Cellar’s pin for this repository and deploy Cellar. The [rosy inference
Worker](#rosy) deploys separately.

cellar's zeldi runs with `--live`, so the cells hold the only jetstream
connection, and their stores sync to R2, so a new machine starts from them.

## before a deploy

1. `zig build test` passes at the commit.
2. every app on cellar builds against the same zeldi, and cellar's build stops
   when they disagree, so bumping zeldi here means bumping it in the others.
3. move the `feeds` pin in cellar's `pins.json` and deploy cellar as its readme
   says.
4. every feed answers:
   ```bash
   curl -s -o /dev/null -w "%{http_code}\n" \
     "https://feed.zzstoatzz.io/xrpc/app.bsky.feed.getFeedSkeleton?feed=at://did:plc:xbtmt2zjwlrfegqvch7fboei/app.bsky.feed.generator/n8"
   ```
   rolling back is moving the pin back and deploying again.

## secrets

public feeds need no account credentials. [rosy](feeds.md#rosy) verifies
signed requests locally. its private cell store also holds a rotating read-only
group grant and an inference bearer token. treat cell journals and their backups
as secrets. only the inference token is shared with the Worker. The TypeSafe key lives only on the Worker.

**public config, in this repository.** `zeldi.json` holds
the cells, their routes, and each cell's config: the hostname, the service did,
and the at-uris of the feeds. a feed published by any account joins by adding
its uri there; its record's `did` field names `did:web:feed.zzstoatzz.io`, and
nothing about the publishing account reaches the host.

**machine secrets, on cellar.** only values the host itself uses, like the
bucket token cellar's zeldi syncs cell stores to R2 with. account passwords
never go there.

**publishing credentials, per account, off the machine.** use an app password locally to publish or update an `app.bsky.feed.generator`
record or to authorize rosy setup and renewal.
each account gets its own app password, made for that purpose, so revoking one
touches one account. they live in the sops store
(`~/tangled.org/zzstoatzz.io/secrets/prod.yaml`) under that account's
`atproto.<account>` entry, with the handle's dots as dashes. zzstoatzz.io's is
`atproto.zzstoatzz-io.app-password`, named "zeldi publish". the
`atproto-app-password` skill makes or rotates one.

`publish.py` resolves the publishing account's PDS from its did and logs in
there, so the one-liner needs only the handle and the password from sops:

```bash
HANDLE=zzstoatzz.io PASSWORD="$(sops decrypt --extract '["atproto"]["zzstoatzz-io"]["app-password"]' ~/tangled.org/zzstoatzz.io/secrets/prod.yaml)" ./publish.py --publish
```

writing a value into the store with `sops set --value-stdin` takes JSON, so a
bare password has to be quoted first: `| jq -R . |` works, and `jq -Rj` does
not, because `-j` strips the quotes again and sops answers "Value for --set is
not valid JSON".

cells cannot read the environment: the only outside input a cell gets is its
own config and the origins its egress grants allow. a secret on the machine is
not reachable from cell code.

feeds that personalize by viewer verify the requester's service-auth jwt
against the signing key in that viewer's did document. those are public keys,
so that needs no secret either.

## rosy

### Deploy the inference Worker

Run the tests from the repository root. Deploy the Worker when the
[handler](../rosy/worker.mjs) or [prompt](../rosy/prompt.json) changes.
The `porch` feed record, `feed:porch` cell store, feedback context,
service routes and `porch-granite` Worker retain their original identifiers
to preserve saved feeds, votes, grants and existing clients.

The Worker sends only eligible public text and a fixed question to TypeSafe.
Set `TYPESAFE_API_KEY` as a Worker secret on first deploy or rotation using
`--secrets-file` with a protected file. The cell calls `/classify/jev` and
tracks input tokens in `jev-budget`, separate from the old Gemma ledger.
Deploy the Worker first. Old clients cannot charge Jev through `/classify`.
Roll back both the Worker and the Cellar pin together.

```sh
zig build test
cd rosy
bun install --frozen-lockfile
node --test test.mjs cell.test.mjs
node build.mjs
cf deploy --prebuilt --dry-run
cf deploy --prebuilt --no-provision
```

### Connect or renew Trusted

- **First setup** — Generate 32 random bytes as hex. Set `INFERENCE_TOKEN`
  on the Worker through a protected cf secrets file and supply the same
  value to the local setup command. Keep preview URLs disabled. A fresh
  install starts classifying after midnight UTC.
- **Renewal** — Leave `INFERENCE_TOKEN` unset. Renewal replaces only the
  read-only group grant and preserves the daily budget.

In either case, run `node connect.mjs` from `rosy/` with the publisher’s
app password in `PASSWORD`. Open the loopback URL as group admin. Keep the
request and private store out of logs. On key rotation, update the publisher
key in [rosy.zig](../cells/rosy.zig) or the group KEM key in
[trusted.zig](../cells/trusted.zig).

### Feed authentication

The client asks its PDS for `app.bsky.feed.getFeed`. The PDS routes the
request to the selected AppView, which forwards the signed token to rosy.
[rosy checks](../cells/owner.zig) the member’s signature, current roster
entry, token validity and these two claims for reads.

| Claim | Accepted value |
| --- | --- |
| `aud` | `did:web:feed.zzstoatzz.io` or `did:web:feed.zzstoatzz.io#bsky_fg` |
| `lxm` | `app.bsky.feed.getFeedSkeleton` |

A token addressed to an AppView fails even for a member. No AppView
allowlist is needed. Feedback and private review require their own methods.

### Troubleshoot

- **A member sees an invite-only error** — Confirm the active account, then
  check that the PDS signs for the generator and the AppView forwards the
  token. [ZDS 0.33.8](https://tangled.org/zat.dev/zds/issues/136) fixed this
  for custom feeds. Granular OAuth grants need both `app.bsky.feed.getFeed`
  and `app.bsky.feed.getFeedSkeleton` for the selected AppView. Compare the
  same account and feed across AppViews without logging bearer tokens.
- **Reads or votes unavailable** — Check the last successful membership
  refresh. rosy stops serving after 12 minutes without verification.
  The roster currently supports one page of 50 PLC accounts with
  secp256k1 signing keys.
- **Feed stopped advancing** — Check the Jetstream cursor and daily budget.
  Outages over an hour can leave gaps. rosy starts with 12,000 input tokens and
  gradually releases the rest of its shared 500,000-token daily budget.
  The call count is informational. The [limit notice](https://bsky.app/profile/alt.zzstoatzz.io/post/3n5u3esixc224)
  appears only when the remaining daily budget cannot cover another
  reservation. Earlier posts remain available. Limits reset at midnight UTC.
- **Unexpected usage** — The cell reserves 4,096 input tokens per call and releases
  unused capacity on metered responses. Failed or unmetered calls keep the
  full reservation. After a failed dispatch the cell waits a minute before
  retrying. Consecutive failures double the wait up to 15 minutes. Recheck [pricing](https://help.typesafe.ai/articles/5187202169-how-much-does-jev-cost)
  and reservation size when changing models or prompt limits.

The publisher can check `GET /porch/review` with a service JWT scoped to
`io.zzstoatzz.porch.review`. It returns health, budget, decisions for the
publisher’s follows and the publisher’s own votes keyed by hashed post URI.

### Compare a prompt privately

Before a manual replay, the publisher can POST to `/porch/reserveReplay`
with a separate service JWT scoped to `io.zzstoatzz.porch.reserveReplay`.
A 200 charges 24,000 tokens once against today's shared allowance. This
can pause live classification while the allowance catches up. A 409 means
no reservation. The endpoint never runs inference or returns post data.
Keep the replay within that charge and UTC day, counting timeouts at the
full 4,096 tokens. Keep labels local and submit only eligible public text.

Private review includes the prompt revision on each new decision. Older
rows retain a null revision. Compare by model and revision together.
