# Feeds

## Spongebob

[Spongebob](https://bsky.app/profile/zzstoatzz.io/feed/n8) collects public posts
written in aLtErNaTiNg CaSe.

## rosy

[rosy](https://bsky.app/profile/zzstoatzz.io/feed/porch) gives members of
[Trusted](https://groups.waow.tech/g/trusted.groups.waow.tech) a quieter
Following feed by filtering out arguments and meta-discourse with a
[shared Jev 1.16 question](../rosy/prompt.json).

[![How rosy builds a separate feed for each member on Cellar](rosy.png)](rosy.svg)

Open rosy with the account you joined Trusted with. On your first visit,
give it a minute to load your follows, then refresh. Posts appear newest first.

Feed reads work through both Blacksky and Bluesky. Any AppView can forward
a [feed-scoped request](deploy.md#feed-authentication). rosy still uses
Bluesky’s public AppView to refresh follows and author labels.

**Show Less** hides that post for you on the next refresh. **Show More**
undoes a hide and marks the post as a positive example. Your choices stay
private. They don’t retrain Jev, mute authors or change anyone else’s feed.

[Deployment and troubleshooting](deploy.md#rosy)
