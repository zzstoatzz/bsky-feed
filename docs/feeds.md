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

[![Porch architecture. One Zig cell on Cellar checks trusted group membership, resolves keys through Microcosm, and builds private pages. Only post text goes to Gemma.](porch.png)](porch.svg)

One Zeldi cell, `feed:porch`, owns the feed on Cellar. The shared
`feed:front` cell routes Bluesky and Parfait reads and feedback. Requests
check local state and never trigger external lookups or inference.

### Who can read

Every five minutes Porch uses its own read-only OAuth grant for
`trusted.groups.waow.tech`. The group DID and its public KEM key are pinned
in [trusted.zig](../cells/trusted.zig). The cell uses zat to get a Spaces
credential, list candidate members and verify a fresh record MAC for each
DID. It spreads the work across alarms. It replaces the roster only after
all checks succeed. Removal takes effect then. Reads and votes fail closed
if verification is over 12 minutes old. The implementation supports one
page of 50 PLC accounts with secp256k1 signing keys.

[Microcosm Slingshot](https://slingshot.microcosm.blue/) resolves each
member’s signing key. Porch checks the returned DID, caches the key for
one hour and backs off after failures. The egress grant sets a User-Agent
with the app name, @zzstoatzz.io and the repository URL. The group host
and the member’s PDS are separate trust boundaries. Porch checks the
issuer, method, audience, expiration and signature of the service JWT.

### What each member sees

The first authenticated read activates a member’s graph. The publisher
is active while a member. An alarm starts the graph immediately. If the
first page is empty, refresh after a minute. Porch refreshes
`app.bsky.graph.getFollows` hourly via the public Bluesky AppView, one page
per alarm. This supplies outgoing follows and author labels. Constellation
indexes backlinks in the opposite direction. Only a completed refresh
replaces the previous graph. Labeled authors are excluded.

Once a member’s first nonempty graph is ready, Porch rewinds the shared
Jetstream subscription by 15 minutes. Existing members get this once on
rollout. Simultaneous activations share one replay. Hourly refreshes and
reopening the feed do not trigger it. A saved cursor further behind still
takes precedence, within the normal one-hour recovery limit.

For 30 minutes, up to two dispatches per newly activated member give
priority to pending posts from their follows in that 15-minute window.
These use the existing budget and pacing. Previously classified posts
reuse their decisions. Replay is best effort and guarantees no minimum
number of keeps.

Zeldi holds one post subscription to stream.waow.tech. The cell filters
against the union of active graphs, retaining the latest event per URI.
It checkpoints the stream cursor and overlaps replay by ten seconds,
bounded to an hour. Longer outages can leave gaps. Deletes supersede
older creates. Replies, quotes, self-labeled posts, empty text and text
over 650 bytes are excluded before inference.

The Zig cell reserves budget and dispatches eligible text to a bearer-
protected Worker that runs Gemma with [one prompt](../porch/prompt.json).
The Worker has no scheduler or database. It returns a decision and usage.
The cell clears classified text, shares the decision across graphs, then
builds up to 400 kept URIs per viewer for the past 72 hours, newest first.
Each page is restricted to that member’s follows. Only explicit keeps pass.
State follows Cellar’s existing Zeldi storage and backup policy.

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
Only the publisher can review their own votes through the private review route. The inference Worker and Gemma never receive votes.

**Show Less** removes that post on the next fetch, even after a snapshot
refresh. **Show More** saves a positive example and reverses a hide. The feed
stays chronological. These examples are for later prompt evaluation. They
do not automatically change the model, suppress an author or spend neurons.

### Limits

Per UTC day, Porch stops at 300 dispatches or 1,000 neurons, whichever
comes first. The first 12 calls and 60 neurons are available at midnight.
Five-minute slots release the rest. Pending posts expire after 24 hours.
Newer candidates have priority outside the initial backfill allowance.

The cell commits 20 neurons before each dispatch. This covers the bounded
1,500 bytes of message content plus template overhead and three output
tokens at [Gemma 4 26B A4B rates](https://developers.cloudflare.com/workers-ai/platform/pricing/).
Thinking is disabled. Metered responses release unused capacity, rounded
up to the next millineuron of usage. Failed or unmetered requests keep the
full reservation, allowing at most 50 calls without metering. Recheck the
reservation when changing models, prices or prompt limits. Other applications
share the account’s free allocation.

When 300 calls have been dispatched or less than one full reservation
remains for the UTC day, the first page starts with a [public status
post](https://bsky.app/profile/alt.zzstoatzz.io/post/3n5u2tf3w522u).
This is the only exception to the follows filter. Porch reuses the same
URI, excludes it from classification and leaves the rest of the page
available. A pacing delay never triggers it. The next UTC day clears it
even before the first classification. The client must be able to display
that post. The status account needs no access to Porch.

### Operate

Run from the repository root. Cellar builds the Zig cells. Deploy the
Worker separately only when the inference handler or prompt changes.
The original Worker name `porch-granite` remains the stable endpoint for Gemma.

```sh
zig build test
cd porch
bun install --frozen-lockfile
node --test test.mjs cell.test.mjs
node build.mjs
cf deploy --prebuilt --dry-run
cf deploy --prebuilt --no-provision
```

The Worker requires a random 32-byte hex `INFERENCE_TOKEN` secret. Set it
on first deployment with a protected cf secrets file. Keep preview URLs
disabled. For first setup only, supply that same token in the environment
to `node connect.mjs`. A fresh setup waits for the next UTC budget day.

To renew the group grant, run `node connect.mjs` with the publisher’s
app password supplied as `PASSWORD` per [deploy.md](deploy.md). Open the
loopback URL as group admin. The publisher’s PDS signs a short-lived
service token whose method includes the SHA-256 digest of the provisioning
body. The cell checks the pinned publisher key. A reconnect replaces only
the group grant and cannot reset spending. Keep the provisioning key and
group KEM key pins up to date on rotation. Never log the request, cell
secrets, or private store. Only the local setup needs Node.

The publisher can inspect current health, budget and finalized decisions
for their own follows at `GET /porch/review` with a dedicated service JWT
for `io.zzstoatzz.porch.review`. A feed read token cannot use it. The
endpoint includes the publisher’s own votes keyed by SHA-256 of each post URI.
It excludes post bodies, credentials and other viewers’ votes and graphs.
See [deploy.md](deploy.md) for Cellar rollout.
