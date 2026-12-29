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

Porch is a personal feed for zzstoatzz.io. Only the feed listing is public.
The cell verifies a short-lived PDS service JWT with the owner's pinned
#atproto signing key. It checks issuer, audience, expiry and method, including
the AppView getFeed proxy route. Key rotation requires updating owner.zig.
Anonymous requests and other identities receive 401. Clients moderate posts.
The Worker sees public posts only and has no Bluesky credentials.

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

Run from the repo root with Node 22.13+ and cf installed.

```sh
zig build test
# DB_ID is databaseId in porch/settings.mjs. Run cf resource commands
# at the repository root. Only initialize schema on first setup.
cf d1 query "$DB_ID" --sql "$(cat porch/schema.sql)"
cd porch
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
