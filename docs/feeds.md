# feeds

how the cells fit together.

## the front cell

the feeds app runs behind its front cell since 2026-11-01 (`cells/front.zig`):
it answers the directory page, the did document, and describeFeedGenerator for
every feed on the host, and calls the feed's own cell for getFeedSkeleton.
spongebob's responses through it match what spongebob gave alone, byte for
byte except the two listings, which now name every feed; the e2e test
checks that on one sqlite file.

## Porch

[![Porch architecture. The Worker verifies trusted.groups.waow.tech membership and shares one Granite filter. One feed:porch cell keeps separate snapshots and votes for each viewer.](porch.png)](porch.svg)

Cellar runs one `feed:porch` cell for all members. The shared `feed:front`
cell routes reads and votes to it. The Worker sends signed updates directly
to `feed:porch` at `/porch/ingest`.

Porch gives members of trusted.groups.waow.tech their own calm Following
feed. The listing is public. The Worker uses the group DID pinned in
porch/group.mjs, a read-only members grant and MAC-verified membership
records. It signs a roster of DIDs and public #atproto keys every five
minutes. Cellar replaces the roster and refuses reads and votes after 12
minutes without a refresh. Removal takes effect on refresh. This MVP
supports PLC identities with secp256k1 keys and a single roster page.

Cellar verifies the PDS service JWT against the matching member key,
checking issuer, audience, expiry and method including the AppView getFeed
route. A first authenticated read activates collection for that account.
The publisher is active while a member. New pages may be empty until the
next scheduled run and new posts. Only the signed Worker receives active
DIDs. The Worker shares one prompt and one decision per public post across
the union of active graphs, then filters each snapshot by that viewer's
follows before signing it. Future concurrent tastes should key decisions
by prompt version and URI. The current prompt is versioned with the code.

Every five minutes the Worker connects to stream.waow.tech with requireHello
and sends the DID filter before replay begins. It starts two hours back,
overlaps the last observed event by a minute and looks back at most a day.
It reads for 20 seconds or 300 events. This is best effort. A long outage or
slow replay can leave gaps. The graph refreshes hourly. A newer update or
delete supersedes a queued decision, even if inference is still in flight.

Granite sees text only. Exclude replies, quotes, self-labeled posts, empty
captions and text over 650 UTF-8 bytes. Only an exact keep passes. Tune
porch/prompt.json for future posts. The scheduled Worker signs a timestamp and up to 400
accepted post URIs with Ed25519. It sends them to /porch/ingest on Cellar.
There is no public Worker endpoint. Cellar verifies the signature against
the public key in cells/porch.zig, rejects stale or repeated updates and
serves the last good snapshot for up to 72 hours from each post. No read
request invokes inference. Pending text stays in D1 until decided or pruned.

### Show Less and Show More

The Porch generator record sets `acceptsInteractions` to true. From the post
menu in Porch, Bluesky sends a batch through the viewer’s PDS to
`app.bsky.feed.sendInteractions` on the feed host. Cellar requires a valid
member signature for that method and audience, plus the exact Porch feed URI.
For clients like Parfait that omit the feed URI, only items that echo
Porch’s feedContext are eligible. A conflicting URI rejects the batch. A token that reads the feed cannot submit feedback.

Only explicit `requestLess` and `requestMore` events for posts in the current
72-hour snapshot count. Views, likes, other events and tracking fields are
ignored. A vote replaces the previous choice under `feedback/v2/<viewer DID>/<post URI>` (the publisher keeps the original `feedback/v1/<post URI>` keys)
in the Porch cell’s private store, which follows Cellar’s normal backup policy.
There is no feedback export route. The Worker and Granite never receive votes.

**Show Less** removes that post on the next fetch, even after a snapshot
refresh. **Show More** saves a positive example and reverses a hide. The feed
stays chronological. These examples are for later prompt evaluation. They
do not automatically change the model, suppress an author or spend neurons.

### Limits

Per UTC day, stop at 300 dispatches or 500 reserved neurons, whichever comes
first. The first batch can use 12 calls at midnight, then each five-minute
slot releases a share of the rest. When traffic outpaces the allowance, the
newest candidates get priority. An atomic D1 write charges four neurons before each call. The budget
assumes Granite 4.0 H Micro pricing, a bounded prompt and three output tokens.
When Cloudflare reports usage, release the difference down to the next
millineuron. Unmetered or failed calls spend the whole reservation. Without
metering, at most 125 calls run per day. Pending posts age out of the queue
after 24 hours. This limits Porch only. Other applications share the account's
free allocation. Recheck pricing and the reservation before changing models.

### Operate

Run from the repo root with Node 22.13+, Bun and cf installed.

```sh
zig build test
# DB_ID is databaseId in porch/settings.mjs. Run cf resource commands
# at the repository root. Apply on setup or schema upgrades.
cf d1 query "$DB_ID" --sql "$(cat porch/schema.sql)"
cd porch
bun install --frozen-lockfile
# Once on setup or if access lapses, set CLOUDFLARE_ACCOUNT_ID and use
# cf login on macOS or CLOUDFLARE_API_TOKEN with D1 edit permission.
# Run node connect.mjs and open the printed loopback URL as group admin.
# The rotating grant stays in D1. Never print or export group_grant.
node --test test.mjs cell.test.mjs
node build.mjs
cf deploy --prebuilt --dry-run
cf deploy --prebuilt --no-provision
cd ..
cf d1 query "$DB_ID" --sql "SELECT * FROM health"
cf d1 query "$DB_ID" --sql "SELECT day,calls,milli FROM budget ORDER BY day DESC LIMIT 2"
cf d1 query "$DB_ID" --sql "SELECT decision,count(*) FROM posts GROUP BY decision"
```

Build uses the cf prebuilt layout for CLI 1.0.0-beta.31. PUSH_KEY is a
Cloudflare secret containing the base64 PKCS8 Ed25519 private key. Keep
preview URLs and workers.dev disabled. Rotate the matching public key on
Cellar with the secret. After both deployments verify health reports ok
and the authenticated skeleton returns posts. See deploy.md for Cellar's rollout. To pause
inference, remove the scheduled trigger. Existing posts will age out.
