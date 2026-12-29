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

Porch serves the same chronological selection to everyone. It uses the
public follows of zzstoatzz.io. Bluesky clients apply their own moderation.
The Worker sees public posts only and has no Bluesky credentials.

Every five minutes the Worker connects to stream.waow.tech with requireHello
and sends the DID filter before replay begins. It starts two hours back,
overlaps the last observed event by a minute and looks back at most a day.
It reads for 20 seconds or 300 events. This is best effort. A long outage or
slow replay can leave gaps. The graph refreshes hourly. A newer update or
delete supersedes a queued decision, even if inference is still in flight.

Granite sees text only. Exclude replies, quotes, self-labeled posts, empty
captions and text over 650 UTF-8 bytes. Only an exact keep passes. Tune
porch/prompt.json for future posts. The public /snapshot returns up to 400
accepted URIs and timestamps. The feed cell polls every two minutes and
serves its last valid snapshot for up to 72 hours from each post. No public
request invokes inference. Pending text stays in D1 until decided or pruned.

### Limits

Per UTC day, stop at 300 dispatches or 500 reserved neurons, whichever comes
first. An atomic D1 write charges four neurons before each call. The budget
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
cd porch
node --test test.mjs cell.test.mjs
node build.mjs
cf deploy --prebuilt --dry-run
# first setup only, use the returned database ID for DB_ID
cf d1 create --name porch-feed --primary-location-hint enam
cf d1 query "$DB_ID" --sql "$(cat schema.sql)"
cf deploy --prebuilt
cf d1 query "$DB_ID" --sql "SELECT day,calls,milli FROM budget ORDER BY day DESC LIMIT 2"
cf d1 query "$DB_ID" --sql "SELECT decision,count(*) FROM posts GROUP BY decision"
curl -fsS https://porch-feed.n8-3e9.workers.dev/snapshot
```

Build uses the cf prebuilt layout for CLI 1.0.0-beta.31. Check the snapshot
before moving the Cellar pin. See deploy.md for Cellar's rollout. To pause
inference, remove the scheduled trigger. Existing posts will age out.
